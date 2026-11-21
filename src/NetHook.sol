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

    // ------------------------------------------------------------------ errors / events
    error NotPoolManager();
    error HookNotImplemented();
    error UnsupportedFee(uint24 fee);
    error NotRegistered(int24 tick);

    event WindowClosed(PoolId indexed id, uint32 windowId, int40 meanQ8, uint256 lvrIncrementX128);
    event RangeRegistered(PoolId indexed id, bytes32 indexed positionKey, int24 tickLower, int24 tickUpper);
    event RangeDeregistered(PoolId indexed id, bytes32 indexed positionKey, int24 tickLower, int24 tickUpper);

    // ------------------------------------------------------------------ parameters (spec §2.1)
    uint32 public constant WINDOW_LOW_FEE = 600; // fee <= 5bp
    uint32 public constant WINDOW_HIGH_FEE = 3600; // 5bp < fee <= 30bp
    int24 public constant MIN_WIDTH = 200; // ≈ ±1%: narrower positions are not registered
    uint256 public constant RATE_N_LOW = 144; // EWMA 1/144 per window at W = 600 (≈ 1 day)
    uint256 public constant RATE_N_HIGH = 24; // 1/24 per window at W = 3600
    /// @dev hookData flag: register this position with the meter.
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
        uint256 lvrOutsideX128;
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
    mapping(PoolId => mapping(bytes32 => bool)) public registered;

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
        p.afterRemoveLiquidity = true; // deregistration (phase 2: + ReturnDelta for the exit fee)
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
            _maybeRegister(sender, key, params);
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
        if (registered[id][pk] && poolManager.getPositionLiquidity(id, pk) == 0) {
            delete registered[id][pk];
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
            o.lvrOutsideX128 = g.lvrGlobalX128 - o.lvrOutsideX128;
            o.secondsOutside = g.secondsGlobal - o.secondsOutside;
        }
    }

    // ================================================================== registration (spec §2.7)

    function _maybeRegister(address sender, PoolKey calldata key, ModifyLiquidityParams calldata params) internal {
        if (params.liquidityDelta <= 0) return;
        if (params.tickUpper - params.tickLower < MIN_WIDTH) return;
        PoolId id = key.toId();
        bytes32 pk = Position.calculatePositionKey(sender, params.tickLower, params.tickUpper, params.salt);
        if (registered[id][pk]) return;
        if (poolManager.getPositionLiquidity(id, pk) < minRegisterLiquidity) return;
        registered[id][pk] = true;
        _registerTick(id, params.tickLower, key.tickSpacing);
        _registerTick(id, params.tickUpper, key.tickSpacing);
        emit RangeRegistered(id, pk, params.tickLower, params.tickUpper);
    }

    function _registerTick(PoolId id, int24 t, int24 tickSpacing) internal {
        TickOut storage o = ticks[id][t];
        if (o.refs == 0) {
            regBitmap[id].flipTick(t, tickSpacing);
            // v4 convention: outside = global if the tick is at or below the current (mean) tick.
            if (t <= LvrMath.floorTick(meter[id].lastMeanQ8)) {
                Growth memory g = growth[id];
                o.lvrOutsideX128 = g.lvrGlobalX128;
                o.secondsOutside = g.secondsGlobal;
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
                lvrInsideX128 = g.lvrGlobalX128 - a.lvrOutsideX128 - b.lvrOutsideX128;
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
