// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickBitmap} from "v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta, BalanceDeltaLibrary, toBalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {LvrMath} from "./libraries/LvrMath.sol";
import {NetMath} from "./libraries/NetMath.sol";

/// @title NetHook (phase 1: the LVR meter)
/// @notice Records a manipulation-resistant price path that v4 pools do not keep, and turns it into
///         per-range realised LVR (`lvrGrowthInside`), the same way v4 turns fees into `feeGrowthInside`.
///         Design: fixes/net-v2-spec.md. Phase 1 covers §2.2 (meter state), §2.3 (`_touch`, `_close`),
///         §2.4 (inside values) and §2.7 (registration). The exit fee, benchmark index Φ_G, exit stub and
///         short-hold rule (§2.4–2.6) are phase 2.
/// @dev Estimator "A": on the first touch of each block, add (price in force) × (elapsed seconds) to a
///      per-window accumulator. At each window close, book 1.5·(Δ window mean ln P)²·√P/4 per unit
///      liquidity. Never reads live slot0 for accounting except as the block-start price on first touch.
contract NetHook is IHooks {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TickBitmap for mapping(int16 => uint256);
    using CurrencyLibrary for Currency;

    // ------------------------------------------------------------------ errors / events
    error NotPoolManager();
    error HookNotImplemented();
    error UnsupportedFee(uint24 fee);
    error NotRegistered(int24 tick);
    error PerfTooHigh(uint16 perfBps);

    event WindowClosed(PoolId indexed id, uint32 windowId, int40 meanQ8, uint256 lvrIncrementX128);
    event RangeRegistered(PoolId indexed id, bytes32 indexed positionKey, int24 tickLower, int24 tickUpper);
    event RangeDeregistered(PoolId indexed id, bytes32 indexed positionKey, int24 tickLower, int24 tickUpper);
    event AccountOpened(PoolId indexed id, bytes32 indexed positionKey, address indexed curator, uint16 perfBps);
    /// @notice Emitted on every exit of a Net account (also when the fee is 0), so the position can be
    ///         replayed off-chain: the fee leaves via the afterRemoveLiquidity return delta, outside the
    ///         pool's ModifyLiquidity amounts.
    /// @param owner The modifyLiquidity sender (position owner in the PoolManager).
    /// @param fee0 Fee paid to the curator in token0 (ERC6909 claims).
    /// @param fee1 Fee paid to the curator in token1 (ERC6909 claims).
    /// @param benchmark0 Full-range benchmark fees (feeF), token1-valued, at the pre-exit liquidity.
    /// @param benchmark1 Full-range benchmark LVR (lvrF), token1-valued, at the pre-exit liquidity.
    /// @param excess Curator net minus max(benchmark net, 0) (the hurdle), token1.
    /// @param hodlPnl Position value plus fees minus the HODL value of deposits, token1.
    event ExitFeeCharged(
        PoolId indexed poolId,
        address indexed owner,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt,
        uint256 fee0,
        uint256 fee1,
        uint256 benchmark0,
        uint256 benchmark1,
        int256 excess,
        int256 hodlPnl
    );
    event Deposit(PoolId indexed id, bytes32 indexed positionKey, uint256 amount0, uint256 amount1, uint128 lF);

    // ------------------------------------------------------------------ parameters (spec §2.1)
    uint32 public constant WINDOW_LOW_FEE = 600; // fee <= 5bp
    uint32 public constant WINDOW_HIGH_FEE = 3600; // 5bp < fee <= 30bp
    int24 public constant MIN_WIDTH = 200; // ≈ ±1%: narrower positions are not registered
    uint256 public constant RATE_N_LOW = 144; // EWMA 1/144 per window at W = 600 (≈ 1 day)
    uint256 public constant RATE_N_HIGH = 24; // 1/24 per window at W = 3600
    uint32 public constant MIN_HOLD_FLOOR = 3600; // MIN_HOLD = max(3600s, 2·W), spec §2.1
    uint16 public constant MAX_PERF_BPS = 3000; // spec §2.1: PERF capped at 30%
    uint256 public constant H_DUST_DIV = 1_000_000; // H_DUST = deposited value / 1e6
    uint8 public constant MAX_RANGES_PER_CURATOR = 4; // spec §2.1: live registered ranges per registrant
    /// @dev hookData flag: register this position with the meter. `0x01 ++ abi.encode(curator, perfBps)`
    ///      also opens a fee account for a fresh position (phase 2: one account per v4 position).
    bytes1 public constant REGISTER = 0x01;

    IPoolManager public immutable poolManager;
    /// @notice minimum liquidity for a registered range (anti-griefing, spec §2.7)
    uint128 public immutable minRegisterLiquidity;

    // ------------------------------------------------------------------ state (spec §2.2)
    /// @dev Hot slot: read + written once per block on first touch (240 bits).
    struct Meter {
        uint40 lastBlock; // first-touch guard
        uint32 lastTs; // timestamp of the last first touch
        int24 lastTick; // block-start tick of the last touched block (exit price; never live slot0)
        uint32 windowId; // lastTs / window
        int56 cum; // Σ tick·seconds over [windowId·W, lastTs)
        int40 lastMeanQ8; // last CLOSED window's mean tick, 1/256 tick
        uint16 window; // W in seconds, set at initialize from the fee tier
    }

    /// @dev Written once per window.
    struct Close {
        uint160 lastMeanSqrtPX96; // sqrtAtMeanUp(lastMeanQ8): rounded-up unit-of-account price
        uint96 rateX32; // EWMA of 1.5·Δmean²/W, ticks² per second, X32
    }

    /// @dev Like v4 Tick.Info, but only for registered ticks.
    struct TickOut {
        uint256 lvrOutsideX128; // stored + 1 (mod 2^256): the slot stays nonzero, so a mean crossing never
        // pays a zero → nonzero SSTORE; registration (the registrant) pays it instead
        uint64 secondsOutside;
        uint32 refs; // number of registered ranges using this tick (like liquidityGross)
    }

    struct Growth {
        uint256 lvrGlobalX128; // wraps mod 2^256 like feeGrowthGlobal
        uint64 secondsGlobal; // Σ closed window lengths
    }

    /// @dev Full-range benchmark index (spec §2.5). phiGX128 is two's complement: only differences are used.
    struct Bench {
        uint256 phiGX128; // Σ (ΔFG0·P̂ + ΔFG1 − ΔΛ_G), token1 per unit full-range L, X128
        uint256 fg0LastX128; // feeGrowthGlobal0 at the last benchmark accrual
        uint256 fg1LastX128;
    }

    /// @dev Per-account fee state (spec §2.2 Account). Phase 2: one account per v4 position key.
    ///      Accruals are crystallised whenever the position's liquidity changes, so the snapshots always
    ///      refer to the current liquidity. Fees and LVR are kept apart because the short-hold rule
    ///      replaces the realised LVR part (§2.6). All amounts are raw token1 (unit of account P̂).
    struct Account {
        address curator; // fee recipient; zero = no account
        uint16 perfBps;
        uint32 entryTs; // first deposit
        int24 tickLower; // the position's range (packs into the curator slot)
        int24 tickUpper;
        uint128 lF; // benchmark full-range liquidity ℓ_f
        uint64 secondsInsideSnap; // at entry (short-hold rule)
        uint256 fee0InsideSnapX128; // v4 feeGrowthInside at the last checkpoint
        uint256 fee1InsideSnapX128;
        uint256 lvrInsideSnapX128; // lvrGrowthInside at the last checkpoint
        uint256 phiFeeSnapX128; // Φ_G + Λ_G (the benchmark's fee part) at the last checkpoint
        uint256 lvrGlobalSnapX128; // Λ_G at the last checkpoint
        uint256 accFeeC; // curator fees crystallised at checkpoints, valued at P̂, rounded down
        uint256 accLvrC; // curator realised LVR crystallised at checkpoints, rounded up
        uint256 accFeeF; // benchmark fees, rounded up
        uint256 accLvrF; // benchmark LVR, rounded up
        uint256 hwmCarry; // ≥ 0; negative excess carried forward
        uint256 x0Dep; // deposited principal, for the HODL cap
        uint256 y0Dep;
    }

    mapping(PoolId => Meter) public meter;
    mapping(PoolId => Bench) public bench;
    mapping(PoolId => Close) public closeState;
    mapping(PoolId => Growth) public growth;
    mapping(PoolId => mapping(int16 => uint256)) internal regBitmap;
    mapping(PoolId => mapping(int24 => TickOut)) public ticks;
    /// @dev Registrant of a registered position (the curator from hookData, else the position owner).
    mapping(PoolId => mapping(bytes32 => address)) public registrant;
    mapping(PoolId => mapping(address => uint8)) public rangesOf;
    mapping(PoolId => mapping(bytes32 => Account)) internal accounts;

    constructor(IPoolManager _poolManager, uint128 _minRegisterLiquidity) {
        poolManager = _poolManager;
        minRegisterLiquidity = _minRegisterLiquidity;
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory p) {
        p.afterInitialize = true; // seed the meter, pick W from the fee tier
        p.beforeAddLiquidity = true; // first touch
        p.afterAddLiquidity = true; // registration
        p.beforeRemoveLiquidity = true; // first touch
        p.afterRemoveLiquidity = true; // exit fee + deregistration
        p.afterRemoveLiquidityReturnDelta = true; // the fee is taken from the withdrawn amounts
        p.beforeSwap = true; // first touch = block-start price
    }

    // ================================================================== callbacks

    function afterInitialize(address, PoolKey calldata key, uint160, int24 tick)
        external
        onlyPoolManager
        returns (bytes4)
    {
        uint24 fee = key.fee;
        if (LPFeeLibrary.isDynamicFee(fee)) revert UnsupportedFee(fee);
        uint32 w;
        if (fee <= 500) w = WINDOW_LOW_FEE;
        else if (fee <= 3000) w = WINDOW_HIGH_FEE;
        else revert UnsupportedFee(fee);

        PoolId id = key.toId();
        uint32 ts = uint32(block.timestamp);
        uint32 wid = ts / w;
        // The initial price is treated as in force since the start of the current window, so the first
        // window mean is not dragged toward tick 0 by the seconds before the pool existed.
        meter[id] = Meter({
            lastBlock: uint40(block.number),
            lastTs: ts,
            lastTick: tick,
            windowId: wid,
            cum: int56(tick) * int56(uint56(ts - wid * w)),
            lastMeanQ8: int40(tick) * 256,
            window: uint16(w)
        });
        closeState[id] = Close({lastMeanSqrtPX96: LvrMath.sqrtAtMeanUp(int40(tick) * 256), rateX32: 0});
        return IHooks.afterInitialize.selector;
    }

    function beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _touch(key);
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function beforeAddLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4)
    {
        _touch(key);
        return IHooks.beforeAddLiquidity.selector;
    }

    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) external onlyPoolManager returns (bytes4) {
        _touch(key);
        if (params.liquidityDelta < 0) {
            // Crystallise while the range's ticks still exist: removing a position's last liquidity can
            // clear them, and feeGrowthInside read after that is meaningless.
            PoolId id = key.toId();
            bytes32 pk = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
            Account storage a = accounts[id][pk];
            if (a.curator != address(0)) {
                uint256 phiG = _accrueFees(id, closeState[id].lastMeanSqrtPX96).phiGX128;
                _checkpoint(a, _now(id, a.tickLower, a.tickUpper, phiG), poolManager.getPositionLiquidity(id, pk));
            }
        }
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued,
        bytes calldata hookData
    ) external onlyPoolManager returns (bytes4, BalanceDelta) {
        PoolId id = key.toId();
        bytes32 pk = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        if (hookData.length > 0 && hookData[0] == REGISTER) _register(id, pk, key, params, sender, hookData);
        if (accounts[id][pk].curator != address(0) && params.liquidityDelta > 0) {
            _deposit(id, pk, params, delta, feesAccrued);
        }
        return (IHooks.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, BalanceDelta hookDelta) {
        PoolId id = key.toId();
        bytes32 pk = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        if (accounts[id][pk].curator != address(0) && params.liquidityDelta < 0) {
            hookDelta = _exit(id, pk, key, sender, params, delta);
        }
        address r = registrant[id][pk];
        if (r != address(0) && poolManager.getPositionLiquidity(id, pk) == 0) {
            delete registrant[id][pk];
            rangesOf[id][r] -= 1;
            delete accounts[id][pk]; // the exit fee above already crystallised it
            _deregisterTick(id, params.tickLower, key.tickSpacing);
            _deregisterTick(id, params.tickUpper, key.tickSpacing);
            emit RangeDeregistered(id, pk, params.tickLower, params.tickUpper);
        }
        return (IHooks.afterRemoveLiquidity.selector, hookDelta);
    }

    // ================================================================== meter

    /// @dev spec §2.3. Called first in beforeSwap / beforeAddLiquidity / beforeRemoveLiquidity.
    function _touch(PoolKey calldata key) internal {
        PoolId id = key.toId();
        Meter memory m = meter[id];
        if (m.lastBlock == uint40(block.number)) return;

        // Block-start price: no swap has run in this block yet (every swap calls beforeSwap first).
        (, int24 tick,,) = poolManager.getSlot0(id);
        uint32 ts = uint32(block.timestamp);
        uint32 W = uint32(m.window);
        uint32 w = ts / W;

        // The price in force over [lastTs, ts) is `tick`: the last touched block ended at this price
        // and nothing traded since.
        if (w == m.windowId) {
            m.cum += int56(tick) * int56(uint56(ts - m.lastTs));
        } else {
            uint32 end = (m.windowId + 1) * W;
            int56 cum = m.cum + int56(tick) * int56(uint56(end - m.lastTs));
            int40 meanQ8 = int40(LvrMath.floorDiv(int256(cum) * 256, int256(uint256(W))));
            _close(id, key.tickSpacing, m.windowId, m.lastMeanQ8, meanQ8, W);
            uint32 skipped = w - m.windowId - 1; // whole windows with no touch: mean = tick exactly
            if (skipped > 0) {
                int40 tickQ8 = int40(tick) * 256;
                _close(id, key.tickSpacing, m.windowId + 1, meanQ8, tickQ8, W);
                // Later skipped windows have Δmean = 0: no LVR, only seconds in the current region.
                if (skipped > 1) growth[id].secondsGlobal += uint64(skipped - 1) * W;
                meanQ8 = tickQ8;
            }
            m.lastMeanQ8 = meanQ8;
            m.windowId = w;
            m.cum = int56(tick) * int56(uint56(ts - w * W));
        }
        m.lastTs = ts;
        m.lastTick = tick;
        m.lastBlock = uint40(block.number);
        meter[id] = m;
    }

    /// @dev Book one window: LVR increment attributed to the range holding the previous mean, then cross
    ///      registered ticks between the two means (like Pool.swap crossing ticks after accruing fees).
    function _close(PoolId id, int24 tickSpacing, uint32 windowId, int40 prevQ8, int40 newQ8, uint32 W) internal {
        Close memory c = closeState[id];
        uint160 sNew = LvrMath.sqrtAtMeanUp(newQ8);
        uint256 inc = LvrMath.windowIncrement(prevQ8, newQ8, c.lastMeanSqrtPX96, sNew);

        Growth storage g = growth[id];
        unchecked {
            g.lvrGlobalX128 += inc;
        }
        g.secondsGlobal += W;

        _crossRegistered(id, tickSpacing, LvrMath.floorTick(prevQ8), LvrMath.floorTick(newQ8));

        // Φ_G: fees since the last accrual are valued at the price in force before this close.
        Bench storage b = _accrueFees(id, c.lastMeanSqrtPX96);
        unchecked {
            b.phiGX128 -= inc;
        }

        c.rateX32 = _nextRate(c.rateX32, prevQ8, newQ8, W);
        c.lastMeanSqrtPX96 = sNew;
        closeState[id] = c;

        emit WindowClosed(id, windowId, newQ8, inc);
    }

    /// @dev Add fees earned per unit full-range liquidity since the last accrual to Φ_G, valued at `s`.
    ///      Called from `_close` and at every LP checkpoint.
    function _accrueFees(PoolId id, uint160 s) internal returns (Bench storage b) {
        b = bench[id];
        (uint256 fg0, uint256 fg1) = poolManager.getFeeGrowthGlobals(id);
        uint256 d0;
        uint256 d1;
        unchecked {
            d0 = fg0 - b.fg0LastX128;
            d1 = fg1 - b.fg1LastX128;
        }
        if (d0 == 0 && d1 == 0) return b;
        unchecked {
            b.phiGX128 += NetMath.phiFeeIncrement(d0, d1, s);
        }
        b.fg0LastX128 = fg0;
        b.fg1LastX128 = fg1;
    }

    /// @dev EWMA of 1.5·dm/(2^16·W), ticks² per second in X32. dm < 2^58, so x < 2^75.
    function _nextRate(uint96 rate, int40 prevQ8, int40 newQ8, uint32 W) internal pure returns (uint96) {
        int256 d = int256(newQ8) - int256(prevQ8);
        uint256 x = (uint256(d * d) * 3 * (1 << 32)) / (2 * uint256(W) * (1 << 16));
        uint256 n = W <= WINDOW_LOW_FEE ? RATE_N_LOW : RATE_N_HIGH;
        uint256 r = uint256(rate);
        r = r - r / n + x / n;
        return r > type(uint96).max ? type(uint96).max : uint96(r);
    }

    /// @dev Flip outside values of registered ticks crossed when the mean moves tPrev -> tNew.
    ///      Moving up crosses ticks t with tPrev < t <= tNew; moving down crosses tNew < t <= tPrev.
    function _crossRegistered(PoolId id, int24 tickSpacing, int24 tPrev, int24 tNew) internal {
        if (tNew == tPrev) return;
        mapping(int16 => uint256) storage bm = regBitmap[id];
        Growth memory g = growth[id];
        if (tNew > tPrev) {
            int24 cur = tPrev;
            while (true) {
                (int24 next, bool init) = bm.nextInitializedTickWithinOneWord(cur, tickSpacing, false);
                if (next > tNew) break;
                if (init) _cross(id, next, g);
                cur = next;
                if (cur >= TickMath.MAX_TICK) break;
            }
        } else {
            int24 cur = tPrev;
            while (true) {
                (int24 next, bool init) = bm.nextInitializedTickWithinOneWord(cur, tickSpacing, true);
                if (next <= tNew) break;
                if (init) _cross(id, next, g);
                cur = next - 1;
                if (cur <= TickMath.MIN_TICK) break;
            }
        }
    }

    function _cross(PoolId id, int24 t, Growth memory g) internal {
        TickOut storage o = ticks[id][t];
        unchecked {
            o.lvrOutsideX128 = g.lvrGlobalX128 + 2 - o.lvrOutsideX128; // (g − (stored − 1)) + 1
            o.secondsOutside = g.secondsGlobal - o.secondsOutside;
        }
    }

    // ================================================================== registration (spec §2.7)

    /// @dev hookData `0x01` registers the range with the meter; `0x01 ++ abi.encode(curator, perfBps)` also
    ///      opens a fee account for a fresh position. The registrant (curator, else owner) is capped.
    function _register(
        PoolId id,
        bytes32 pk,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        address sender,
        bytes calldata hookData
    ) internal {
        address curator;
        uint16 perfBps;
        if (hookData.length >= 65) {
            (curator, perfBps) = abi.decode(hookData[1:], (address, uint16));
            if (perfBps > MAX_PERF_BPS) revert PerfTooHigh(perfBps);
        }
        bool fresh = _maybeRegister(id, pk, key, params, curator != address(0) ? curator : sender);
        // Accounts open only on a fresh position: earlier liquidity has no entry snapshot.
        if (
            fresh && curator != address(0)
                && poolManager.getPositionLiquidity(id, pk) == uint128(uint256(params.liquidityDelta))
        ) {
            Account storage a = accounts[id][pk];
            a.curator = curator;
            a.perfBps = perfBps;
            a.entryTs = uint32(block.timestamp);
            a.tickLower = params.tickLower;
            a.tickUpper = params.tickUpper;
            (, a.secondsInsideSnap) = lvrGrowthInside(id, params.tickLower, params.tickUpper);
            emit AccountOpened(id, pk, curator, perfBps);
        }
    }

    /// @return fresh true if the position was registered by this call
    function _maybeRegister(
        PoolId id,
        bytes32 pk,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        address who
    ) internal returns (bool fresh) {
        if (params.liquidityDelta <= 0) return false;
        if (params.tickUpper - params.tickLower < MIN_WIDTH) return false;
        if (registrant[id][pk] != address(0)) return false;
        if (rangesOf[id][who] >= MAX_RANGES_PER_CURATOR) return false;
        if (poolManager.getPositionLiquidity(id, pk) < minRegisterLiquidity) return false;
        registrant[id][pk] = who;
        rangesOf[id][who] += 1;
        _registerTick(id, params.tickLower, key.tickSpacing);
        _registerTick(id, params.tickUpper, key.tickSpacing);
        emit RangeRegistered(id, pk, params.tickLower, params.tickUpper);
        return true;
    }

    // ================================================================== accounts (spec §2.5)

    /// @dev Accruals of one account since its last checkpoint, at liquidity `l` (curator) and ℓ_f.
    struct Seg {
        uint256 feeC;
        uint256 lvrC;
        uint256 feeF;
        uint256 lvrF;
    }

    /// @dev Current growth values for an account's range and the benchmark.
    struct Now {
        uint256 fee0InX128;
        uint256 fee1InX128;
        uint256 lvrInX128;
        uint64 secondsIn;
        uint256 phiFeeX128; // Φ_G + Λ_G
        uint256 lvrGlobalX128;
        uint160 s; // √P̂
    }

    function _now(PoolId id, int24 lo, int24 hi, uint256 phiG) internal view returns (Now memory n) {
        (n.fee0InX128, n.fee1InX128) = poolManager.getFeeGrowthInside(id, lo, hi);
        (n.lvrInX128, n.secondsIn) = lvrGrowthInside(id, lo, hi);
        n.lvrGlobalX128 = growth[id].lvrGlobalX128;
        unchecked {
            n.phiFeeX128 = phiG + n.lvrGlobalX128;
        }
        n.s = closeState[id].lastMeanSqrtPX96;
    }

    function _seg(Account storage a, Now memory n, uint128 l) internal view returns (Seg memory g) {
        unchecked {
            g.feeC = FullMath.mulDiv(l, n.fee1InX128 - a.fee1InsideSnapX128, FixedPoint128.Q128)
                + NetMath.value0(
                    FullMath.mulDiv(l, n.fee0InX128 - a.fee0InsideSnapX128, FixedPoint128.Q128), n.s, false
                );
            g.lvrC = FullMath.mulDivRoundingUp(l, n.lvrInX128 - a.lvrInsideSnapX128, FixedPoint128.Q128);
            g.feeF = FullMath.mulDivRoundingUp(a.lF, n.phiFeeX128 - a.phiFeeSnapX128, FixedPoint128.Q128);
            g.lvrF = FullMath.mulDivRoundingUp(a.lF, n.lvrGlobalX128 - a.lvrGlobalSnapX128, FixedPoint128.Q128);
        }
    }

    /// @dev Crystallise the segment at liquidity `l` and move every snapshot to `n`.
    function _checkpoint(Account storage a, Now memory n, uint128 l) internal {
        Seg memory g = _seg(a, n, l);
        a.accFeeC += g.feeC;
        a.accLvrC += g.lvrC;
        a.accFeeF += g.feeF;
        a.accLvrF += g.lvrF;
        a.fee0InsideSnapX128 = n.fee0InX128;
        a.fee1InsideSnapX128 = n.fee1InX128;
        a.lvrInsideSnapX128 = n.lvrInX128;
        a.phiFeeSnapX128 = n.phiFeeX128;
        a.lvrGlobalSnapX128 = n.lvrGlobalX128;
    }

    /// @dev Deposit: checkpoint at the old liquidity, then add principal and resize ℓ_f by V/(2√P̂).
    function _deposit(
        PoolId id,
        bytes32 pk,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta,
        BalanceDelta feesAccrued
    ) internal {
        Account storage a = accounts[id][pk];
        uint160 s = closeState[id].lastMeanSqrtPX96;
        uint256 phiG = _accrueFees(id, s).phiGX128;
        Now memory n = _now(id, params.tickLower, params.tickUpper, phiG);
        uint128 lAfter = poolManager.getPositionLiquidity(id, pk);
        _checkpoint(a, n, lAfter - uint128(uint256(params.liquidityDelta)));

        // callerDelta = principal (negative: paid in) + fees collected (positive).
        uint256 x0 = uint256(-int256(delta.amount0() - feesAccrued.amount0()));
        uint256 y0 = uint256(-int256(delta.amount1() - feesAccrued.amount1()));
        a.x0Dep += x0;
        a.y0Dep += y0;
        uint256 v = NetMath.value0(x0, s, true) + y0;
        a.lF += NetMath.fullRangeLiquidity(v, s);
        emit Deposit(id, pk, x0, y0, a.lF);
    }

    /// @dev Φ_G including fees not yet accrued, valued at the current P̂ (what `_accrueFees` would add).
    function phiGNow(PoolId id) public view returns (uint256 phiG) {
        Bench memory b = bench[id];
        (uint256 fg0, uint256 fg1) = poolManager.getFeeGrowthGlobals(id);
        unchecked {
            phiG = b.phiGX128
                + NetMath.phiFeeIncrement(fg0 - b.fg0LastX128, fg1 - b.fg1LastX128, closeState[id].lastMeanSqrtPX96);
        }
    }

    function registered(PoolId id, bytes32 pk) external view returns (bool) {
        return registrant[id][pk] != address(0);
    }

    function getMeter(PoolId id) external view returns (Meter memory) {
        return meter[id];
    }

    function getAccount(PoolId id, bytes32 pk) external view returns (Account memory) {
        return accounts[id][pk];
    }

    function minHold(uint256 W) public pure returns (uint256) {
        return 2 * W > MIN_HOLD_FLOOR ? 2 * W : MIN_HOLD_FLOOR;
    }

    /// @dev Exit-time view of the meter for one range.
    struct Exit {
        uint256 W;
        uint256 tau; // seconds since the current window started
        uint256 hold; // seconds since entry
        bool inRange; // lo ≤ mean tick < hi
    }

    function _exitState(PoolId id, Account storage a) internal view returns (Exit memory e, Meter memory m) {
        m = meter[id];
        e.W = m.window;
        e.tau = m.lastTs - uint256(m.windowId) * e.W;
        e.hold = m.lastTs - uint256(a.entryTs);
        int24 cur = LvrMath.floorTick(m.lastMeanQ8);
        e.inRange = a.tickLower <= cur && cur < a.tickUpper;
    }

    function _totalsNow(PoolId id, Account storage a, uint128 l) internal view returns (Seg memory) {
        return _totals(id, a, l, _now(id, a.tickLower, a.tickUpper, phiGNow(id)));
    }

    /// @dev Growth values as of the account's last checkpoint (so its open segment is empty), with the
    ///      current inside seconds. Used after a removal, when v4 may have cleared the range's ticks.
    function _nowAtCheckpoint(PoolId id, Account storage a) internal view returns (Now memory n) {
        n.fee0InX128 = a.fee0InsideSnapX128;
        n.fee1InX128 = a.fee1InsideSnapX128;
        n.lvrInX128 = a.lvrInsideSnapX128;
        n.phiFeeX128 = a.phiFeeSnapX128;
        n.lvrGlobalX128 = a.lvrGlobalSnapX128;
        (, n.secondsIn) = lvrGrowthInside(id, a.tickLower, a.tickUpper);
        n.s = closeState[id].lastMeanSqrtPX96;
    }

    /// @notice Totals since entry (token1) as they would be booked if the position exited at the meter's
    ///         last touch: fees, and LVR = realised + exit stub, or the expected LVR for a short hold.
    function _totals(PoolId id, Account storage a, uint128 l, Now memory n) internal view returns (Seg memory t) {
        Seg memory g = _seg(a, n, l);
        t.feeC = a.accFeeC + g.feeC;
        t.feeF = a.accFeeF + g.feeF;
        (Exit memory e, Meter memory m) = _exitState(id, a);
        uint96 rate = closeState[id].rateX32;
        if (e.hold < minHold(e.W)) {
            // spec §2.6: book the expected LVR. Curator seconds = closed-window seconds inside since entry
            // plus the open span if in range, capped at the hold (deviation: the spec's closed-window
            // seconds alone book 0 for a JIT inside one window).
            uint256 secsC;
            unchecked {
                secsC = uint64(n.secondsIn - a.secondsInsideSnap);
            }
            if (e.inRange) secsC += e.tau + e.W / 2;
            if (secsC > e.hold) secsC = e.hold;
            t.lvrC = FullMath.mulDivRoundingUp(l, NetMath.expectedPerL(rate, secsC, n.s), FixedPoint128.Q128);
            t.lvrF = FullMath.mulDivRoundingUp(a.lF, NetMath.expectedPerL(rate, e.hold, n.s), FixedPoint128.Q128);
        } else {
            uint256 stub = NetMath.stubPerL(m.lastTick, m.lastMeanQ8, e.tau, e.W, rate, n.s);
            t.lvrC = a.accLvrC + g.lvrC + (e.inRange ? FullMath.mulDivRoundingUp(l, stub, FixedPoint128.Q128) : 0);
            t.lvrF = a.accLvrF + g.lvrF + FullMath.mulDivRoundingUp(a.lF, stub, FixedPoint128.Q128);
        }
    }

    /// @notice Curator and benchmark net results (fees − LVR, token1) if the position exited now. Uses the
    ///         meter's last touch; an exit touches the meter first.
    function pendingTotals(PoolId id, bytes32 pk)
        external
        view
        returns (uint256 feeC, uint256 lvrC, uint256 feeF, uint256 lvrF)
    {
        Seg memory t = _totalsNow(id, accounts[id][pk], poolManager.getPositionLiquidity(id, pk));
        return (t.feeC, t.lvrC, t.feeF, t.lvrF);
    }

    function pendingNet(PoolId id, bytes32 pk) external view returns (int256 netC, int256 netF) {
        Seg memory t = _totalsNow(id, accounts[id][pk], poolManager.getPositionLiquidity(id, pk));
        netC = int256(t.feeC) - int256(t.lvrC);
        netF = int256(t.feeF) - int256(t.lvrF);
    }

    // ================================================================== exit fee (spec §2.5)

    /// @dev Withdraw `-params.liquidityDelta` of the account's liquidity (already crystallised in beforeRemoveLiquidity): charge PERF on min(φ·E', φ·H), take it
    ///      from the withdrawn amounts as ERC6909 claims for the curator, then scale the account by (1 − φ).
    function _exit(
        PoolId id,
        bytes32 pk,
        PoolKey calldata key,
        address sender,
        ModifyLiquidityParams calldata params,
        BalanceDelta delta
    ) internal returns (BalanceDelta hookDelta) {
        Account storage a = accounts[id][pk];
        uint128 lAfter = poolManager.getPositionLiquidity(id, pk);
        uint128 lBefore = lAfter + uint128(uint256(-params.liquidityDelta));
        uint160 s = closeState[id].lastMeanSqrtPX96;
        Perf memory f = _perfFee(id, a, lBefore, lBefore - lAfter, s);
        (uint256 t0, uint256 t1) = _split(f.fee, delta, s);
        _pay(key, a.curator, t0, t1);
        emit ExitFeeCharged(
            id, sender, params.tickLower, params.tickUpper, params.salt, t0, t1, f.feeF, f.lvrF, f.excess, f.h
        );
        if (lAfter > 0) _scale(a, lAfter, lBefore);
        hookDelta = toBalanceDelta(int128(int256(t0)), int128(int256(t1)));
    }

    /// @dev Pay the curator in ERC6909 claims. Minting debits the hook; the returned hook delta credits it.
    function _pay(PoolKey calldata key, address curator, uint256 t0, uint256 t1) internal {
        if (t0 > 0) poolManager.mint(curator, key.currency0.toId(), t0);
        if (t1 > 0) poolManager.mint(curator, key.currency1.toId(), t1);
    }

    /// @dev Exit fee inputs and result, as emitted in ExitFeeCharged.
    struct Perf {
        uint256 fee;
        int256 excess;
        int256 h;
        uint256 feeF;
        uint256 lvrF;
    }

    function _perfFee(PoolId id, Account storage a, uint128 lBefore, uint128 lRem, uint160 s)
        internal
        view
        returns (Perf memory f)
    {
        // beforeRemoveLiquidity checkpointed at lBefore; book from those snapshots.
        Seg memory t = _totals(id, a, lBefore, _nowAtCheckpoint(id, a));
        (f.feeF, f.lvrF) = (t.feeF, t.lvrF);
        int256 netF = int256(t.feeF) - int256(t.lvrF);
        f.excess = int256(t.feeC) - int256(t.lvrC) - (netF > 0 ? netF : int256(0)); // hurdle
        uint256 dep = NetMath.value0(a.x0Dep, s, true) + a.y0Dep;
        f.h = int256(NetMath.positionValue(lBefore, a.tickLower, a.tickUpper, s) + t.feeC) - int256(dep);
        f.fee = NetMath.perfFee(f.excess, f.h, a.hwmCarry, a.perfBps, lRem, lBefore, dep / H_DUST_DIV);
    }

    /// @dev Split a token1-valued fee pro rata over the withdrawn amounts, rounded down, capped at them.
    function _split(uint256 fee, BalanceDelta delta, uint160 s) internal pure returns (uint256, uint256) {
        uint256 w0 = delta.amount0() > 0 ? uint256(int256(delta.amount0())) : 0;
        uint256 w1 = delta.amount1() > 0 ? uint256(int256(delta.amount1())) : 0;
        return NetMath.splitFee(fee, w0, w1, s);
    }

    /// @dev Keep fraction lAfter/lBefore of every crystallised amount. Rounding is LP-favouring: curator
    ///      fees down; LVR, benchmark fees, ℓ_f and deposits up.
    function _scale(Account storage a, uint128 lAfter, uint128 lBefore) internal {
        a.accFeeC = FullMath.mulDiv(a.accFeeC, lAfter, lBefore);
        a.accLvrC = FullMath.mulDivRoundingUp(a.accLvrC, lAfter, lBefore);
        a.accFeeF = FullMath.mulDivRoundingUp(a.accFeeF, lAfter, lBefore);
        a.accLvrF = FullMath.mulDivRoundingUp(a.accLvrF, lAfter, lBefore);
        a.hwmCarry = FullMath.mulDivRoundingUp(a.hwmCarry, lAfter, lBefore);
        a.x0Dep = FullMath.mulDivRoundingUp(a.x0Dep, lAfter, lBefore);
        a.y0Dep = FullMath.mulDivRoundingUp(a.y0Dep, lAfter, lBefore);
        a.lF = uint128(FullMath.mulDivRoundingUp(a.lF, lAfter, lBefore));
    }

    function _registerTick(PoolId id, int24 t, int24 tickSpacing) internal {
        TickOut storage o = ticks[id][t];
        if (o.refs == 0) {
            regBitmap[id].flipTick(t, tickSpacing);
            // v4 convention: outside = global if the tick is at or below the current (mean) tick.
            uint256 lvrOut;
            if (t <= LvrMath.floorTick(meter[id].lastMeanQ8)) {
                Growth memory g = growth[id];
                lvrOut = g.lvrGlobalX128;
                o.secondsOutside = g.secondsGlobal;
            }
            unchecked {
                o.lvrOutsideX128 = lvrOut + 1;
            }
        }
        o.refs += 1;
    }

    function _deregisterTick(PoolId id, int24 t, int24 tickSpacing) internal {
        TickOut storage o = ticks[id][t];
        o.refs -= 1;
        if (o.refs == 0) {
            regBitmap[id].flipTick(t, tickSpacing);
            delete ticks[id][t];
        }
    }

    // ================================================================== views

    /// @notice Realised LVR per unit liquidity (X128, token1) and seconds attributed to [lo, hi), as of
    ///         the last closed window. Both ticks must be registered. Wraps like feeGrowthInside.
    function lvrGrowthInside(PoolId id, int24 lo, int24 hi)
        public
        view
        returns (uint256 lvrInsideX128, uint64 secondsInside)
    {
        TickOut memory a = ticks[id][lo];
        TickOut memory b = ticks[id][hi];
        if (a.refs == 0) revert NotRegistered(lo);
        if (b.refs == 0) revert NotRegistered(hi);
        int24 cur = LvrMath.floorTick(meter[id].lastMeanQ8);
        Growth memory g = growth[id];
        unchecked {
            if (cur < lo) {
                lvrInsideX128 = a.lvrOutsideX128 - b.lvrOutsideX128;
                secondsInside = a.secondsOutside - b.secondsOutside;
            } else if (cur >= hi) {
                lvrInsideX128 = b.lvrOutsideX128 - a.lvrOutsideX128;
                secondsInside = b.secondsOutside - a.secondsOutside;
            } else {
                lvrInsideX128 = g.lvrGlobalX128 - a.lvrOutsideX128 - b.lvrOutsideX128 + 2; // remove both biases
                secondsInside = g.secondsGlobal - a.secondsOutside - b.secondsOutside;
            }
        }
    }

    /// @notice Current mean tick (floor of the last closed window mean).
    function meanTick(PoolId id) external view returns (int24) {
        return LvrMath.floorTick(meter[id].lastMeanQ8);
    }

    // ================================================================== unused callbacks

    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, int128)
    {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }
}
