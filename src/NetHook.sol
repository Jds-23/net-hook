// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickBitmap} from "v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {LvrMath} from "./libraries/LvrMath.sol";
import {NetMath} from "./libraries/NetMath.sol";

/// @title NetHook: the public LVR meter
/// @notice Records a manipulation-resistant price path that v4 pools do not keep, and turns it into
///         per-range realised LVR (`lvrGrowthInside`), the same way v4 turns fees into `feeGrowthInside`,
///         plus the full-range benchmark index Φ_G. Design: docs/net-v2-spec.md §2.2–2.4, §2.7.
///         The hook is a meter only: it keeps per-pool and per-tick state, never per-LP accounts, never
///         charges a fee and cannot move LP funds (no return-delta permission). The performance fee,
///         hurdle, HODL cap and short-hold rule (§2.5–2.6) are booked per LP by `NetVault` from these views.
/// @dev Estimator "A": on the first touch of each block, add (price in force) × (elapsed seconds) to a
///      per-window accumulator. At each window close, book 1.5·(Δ window mean ln P)²·√P/4 per unit
///      liquidity. Never reads live slot0 for accounting except as the block-start price on first touch.
contract NetHook is IHooks {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TickBitmap for mapping(int16 => uint256);

    // ------------------------------------------------------------------ errors / events
    error NotPoolManager();
    error HookNotImplemented();
    error UnsupportedFee(uint24 fee);
    error NotRegistered(int24 tick);
    error NotAdmin();
    /// @dev Constructor time parameters out of range: need 0 < windowLow <= windowHigh <= 2^16 - 1, minHoldFloor > 0.
    error BadTimeParams();
    /// @dev Not raised by the hook; shared with NetVault, which caps PERF at `MAX_PERF_BPS`.
    error PerfTooHigh(uint16 perfBps);

    event WindowClosed(PoolId indexed id, uint32 windowId, int40 meanQ8, uint256 lvrIncrementX128);
    event RangeRegistered(PoolId indexed id, bytes32 indexed positionKey, int24 tickLower, int24 tickUpper);
    event RangeDeregistered(PoolId indexed id, bytes32 indexed positionKey, int24 tickLower, int24 tickUpper);
    event FeeWindowSet(uint24 indexed fee, uint16 window);

    // ------------------------------------------------------------------ parameters (spec §2.1)
    // Time parameters are set by the constructor (prod: 600 / 3600 / 3600); a demo deployment can use
    // shorter ones. W is stored in `Meter.window` (uint16), so both windows must fit in 16 bits.
    uint32 public immutable WINDOW_LOW_FEE; // fee <= 5bp
    uint32 public immutable WINDOW_HIGH_FEE; // 5bp < fee <= 30bp
    int24 public constant MIN_WIDTH = 200; // ≈ ±1%: narrower positions are not registered
    // EWMA weights count windows, so the horizon is n·W and scales with W (≈ 1 day at prod W).
    uint256 public constant RATE_N_LOW = 144; // EWMA 1/144 per window when W <= WINDOW_LOW_FEE (144·W)
    uint256 public constant RATE_N_HIGH = 24; // 1/24 per window otherwise (24·W)
    uint32 public immutable MIN_HOLD_FLOOR; // MIN_HOLD = max(MIN_HOLD_FLOOR, 2·W), spec §2.1
    uint16 public constant MAX_PERF_BPS = 3000; // spec §2.1: PERF capped at 30% (enforced by NetVault)
    uint256 public constant H_DUST_DIV = 1_000_000; // H_DUST = deposited value / 1e6 (used by NetVault)
    uint8 public constant MAX_RANGES_PER_CURATOR = 4; // spec §2.1: live registered ranges per registrant
    /// @dev hookData flag: register this position with the meter. `0x01 ++ abi.encode(registrant)` counts
    ///      the range against `registrant` (a curator) instead of the position owner; trailing bytes (the
    ///      old phase-2 perfBps word) are ignored.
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

    mapping(PoolId => Meter) public meter;
    mapping(PoolId => Bench) public bench;
    mapping(PoolId => Close) public closeState;
    mapping(PoolId => Growth) public growth;
    mapping(PoolId => mapping(int16 => uint256)) internal regBitmap;
    mapping(PoolId => mapping(int24 => TickOut)) public ticks;
    /// @dev Registrant of a registered position (the curator from hookData, else the position owner).
    mapping(PoolId => mapping(bytes32 => address)) public registrant;
    mapping(PoolId => mapping(address => uint8)) public rangesOf;
    mapping(uint24 => uint16) public feeWindow;

    address public immutable admin;

    constructor(
        IPoolManager _poolManager,
        uint128 _minRegisterLiquidity,
        uint32 windowLow,
        uint32 windowHigh,
        uint32 minHoldFloor,
        address _admin
    ) {
        if (windowLow == 0 || windowLow > windowHigh || windowHigh > type(uint16).max || minHoldFloor == 0) {
            revert BadTimeParams();
        }
        poolManager = _poolManager;
        minRegisterLiquidity = _minRegisterLiquidity;
        WINDOW_LOW_FEE = windowLow;
        WINDOW_HIGH_FEE = windowHigh;
        MIN_HOLD_FLOOR = minHoldFloor;
        admin = _admin;
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    // for demo only
    /// @notice Sets the window W (seconds) used by pools of fee tier `fee` initialized from now on; 0 clears
    ///         the tier back to the default fee ranges. Pools already initialized keep their W.
    function setFeeWindow(uint24 fee, uint16 window) external {
        if (msg.sender != admin) revert NotAdmin();
        if (fee > LPFeeLibrary.MAX_LP_FEE) revert UnsupportedFee(fee);
        feeWindow[fee] = window;
        emit FeeWindowSet(fee, window);
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory p) {
        p.afterInitialize = true; // seed the meter, pick W from the fee tier

        p.beforeAddLiquidity = true; // first touch
        p.beforeRemoveLiquidity = true; // first touch
        p.beforeSwap = true; // first touch = block-start price

        p.afterAddLiquidity = true; // registration
        p.afterRemoveLiquidity = true; // deregistration
        // No return-delta permission: the hook never takes or adds tokens.
    }

    // ================================================================== callbacks

    function afterInitialize(address, PoolKey calldata key, uint160, int24 tick)
        external
        onlyPoolManager
        returns (bytes4)
    {
        uint24 fee = key.fee;
        if (LPFeeLibrary.isDynamicFee(fee)) revert UnsupportedFee(fee);
        uint32 w = feeWindow[fee];
        if (w == 0) {
            if (fee <= 500) w = WINDOW_LOW_FEE;
            else if (fee <= 3000) w = WINDOW_HIGH_FEE;
            else revert UnsupportedFee(fee);
        }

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

    function beforeRemoveLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4)
    {
        _touch(key);
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata hookData
    ) external onlyPoolManager returns (bytes4, BalanceDelta) {
        if (hookData.length > 0 && hookData[0] == REGISTER) {
            address who = sender;
            if (hookData.length >= 33) {
                address r = abi.decode(hookData[1:33], (address));
                if (r != address(0)) who = r;
            }
            _maybeRegister(
                key.toId(),
                Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt),
                key,
                params,
                who
            );
        }
        return (IHooks.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function afterRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, BalanceDelta) {
        PoolId id = key.toId();
        bytes32 pk = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        address r = registrant[id][pk];
        if (r != address(0) && poolManager.getPositionLiquidity(id, pk) == 0) {
            delete registrant[id][pk];
            rangesOf[id][r] -= 1;
            _deregisterTick(id, params.tickLower, key.tickSpacing);
            _deregisterTick(id, params.tickUpper, key.tickSpacing);
            emit RangeDeregistered(id, pk, params.tickLower, params.tickUpper);
        }
        return (IHooks.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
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
    ///      Called from `_close`.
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
    function _nextRate(uint96 rate, int40 prevQ8, int40 newQ8, uint32 W) internal view returns (uint96) {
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

    /// @dev Register a fresh position that meets the guards; otherwise do nothing (no revert).
    function _maybeRegister(
        PoolId id,
        bytes32 pk,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        address who
    ) internal {
        if (params.liquidityDelta <= 0) return;
        if (params.tickUpper - params.tickLower < MIN_WIDTH) return;
        if (registrant[id][pk] != address(0)) return;
        if (rangesOf[id][who] >= MAX_RANGES_PER_CURATOR) return;
        if (poolManager.getPositionLiquidity(id, pk) < minRegisterLiquidity) return;
        registrant[id][pk] = who;
        rangesOf[id][who] += 1;
        _registerTick(id, params.tickLower, key.tickSpacing);
        _registerTick(id, params.tickUpper, key.tickSpacing);
        emit RangeRegistered(id, pk, params.tickLower, params.tickUpper);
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

    /// @notice Φ_G including fees not yet accrued, valued at the current P̂ (what `_accrueFees` would add).
    ///         Benchmark index: Φ_G + Λ_G is the full-range fee part, Λ_G (`growth.lvrGlobalX128`) the LVR.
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

    function minHold(uint256 W) public view returns (uint256) {
        return 2 * W > MIN_HOLD_FLOOR ? 2 * W : MIN_HOLD_FLOOR;
    }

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
