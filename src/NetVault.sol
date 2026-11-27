// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

import {NetHook} from "./NetHook.sol";
import {LvrMath} from "./libraries/LvrMath.sol";
import {NetMath} from "./libraries/NetMath.sol";

/// @title NetVault (phase 3: per-LP accounts)
/// @notice A curated vault holding one v4 range on a Net pool. LPs hold non-transferable shares. Each LP
///         has its own benchmark, HODL cap and high-water mark (spec §2.5: "per LP account, never per
///         position"), so a curator cannot harvest a fee on one range while losing on the next.
/// @dev The vault's position is registered with the hook meter-only (hookData `0x01`): the hook keeps
///      no account and takes no exit fee for it. The vault books the curator side through per-share
///      indices (fees, realised LVR, L·seconds inside, rebalance cost) updated at every vault action, and
///      the benchmark side per LP with the hook's Φ_G, exactly as the hook does for a single position.
contract NetVault is ERC20, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using SafeTransferLib for ERC20;

    error NotPoolManager();
    error NotCurator();
    error NonTransferable();
    error NativeUnsupported();
    error NotRegistered();
    error ZeroLiquidity();
    error ZeroShares();
    error Slippage();
    error InsufficientShares();
    error RebalCapTooHigh(uint16 bps);
    error RebalCostTooHigh(uint256 cost, uint256 value);
    error DriftCapTooHigh();
    error Drift();

    event Deposited(address indexed lp, uint256 amount0, uint256 amount1, uint256 shares, uint128 lF);
    event Withdrawn(address indexed lp, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalanced(int24 tickLower, int24 tickUpper, uint256 cost);
    event ExitFee(address indexed lp, uint256 fee0, uint256 fee1, int256 excess, int256 hodlPnl);

    uint8 internal constant DEPOSIT = 0;
    uint8 internal constant WITHDRAW = 1;
    uint8 internal constant REBALANCE = 2;
    uint8 internal constant EMERGENCY = 3;
    bytes internal constant REGISTER = hex"01"; // meter-only registration
    uint256 internal constant Q64 = 1 << 64;
    uint256 internal constant H_DUST_DIV = 1_000_000; // as the hook: H_DUST = deposited value / 1e6
    uint16 internal constant CAP_LIMIT = 1_000; // MAX_REBAL_COST_BPS, MAX_DRIFT_BPS ≤ 10% (see constructor)

    IPoolManager public immutable poolManager;
    NetHook public immutable hook;
    address public immutable curator;
    uint16 public immutable perfBps;
    /// @notice Max rebalance swap cost at P̂, in bps of the vault's value at P̂ before the swap (#23).
    uint16 public immutable MAX_REBAL_COST_BPS;
    /// @notice Max |p/P̂ − 1| (live pool price vs P̂), in bps, for `deposit` and `withdraw` (#24).
    uint16 public immutable MAX_DRIFT_BPS;
    PoolId public immutable id;
    Currency internal immutable c0;
    Currency internal immutable c1;
    uint24 internal immutable fee;
    int24 internal immutable tickSpacing;

    int24 public tickLower;
    int24 public tickUpper;
    uint256 public idle0; // tokens held by the vault outside the position (collected fees, leftovers)
    uint256 public idle1;

    /// @dev Curator-side growth per share. All but lsec are token1 X128 and wrap like feeGrowth.
    struct Idx {
        uint256 fee; // fees collected, valued at P̂ when collected, rounded down
        uint256 lvr; // realised LVR on the vault's range, rounded up
        uint256 lsec; // L·seconds inside the range, X64 (short-hold rule), rounded up
        uint256 cost; // rebalance swap cost at P̂, rounded up
    }

    Idx public idx;
    uint256 public lvrInsideSnapX128; // hook lvrGrowthInside of the current range at the last sync
    uint64 public secondsInsideSnap;

    /// @dev Per-LP account (spec §2.2 Account), crystallised at every change of the LP's shares.
    struct Lp {
        uint32 entryTs; // first deposit; 0 = no account
        uint128 lF; // benchmark full-range liquidity ℓ_f
        uint256 snapFee; // idx at the last checkpoint
        uint256 snapLvr;
        uint256 snapLsec;
        uint256 snapCost;
        uint256 phiFeeSnapX128; // Φ_G + Λ_G at the last checkpoint
        uint256 lvrGlobalSnapX128; // Λ_G at the last checkpoint
        uint256 accFeeC;
        uint256 accLvrC;
        uint256 accLsecC; // L·seconds, not X64
        uint256 accCostC;
        uint256 accFeeF;
        uint256 accLvrF;
        uint256 hwmCarry; // benchmark hurdle crystallised at top-ups, subtracted from excess (`_merge`)
        uint256 x0Dep;
        uint256 y0Dep;
    }

    mapping(address => Lp) internal lps;

    constructor(
        IPoolManager _poolManager,
        NetHook _hook,
        PoolKey memory key_,
        address _curator,
        uint16 _perfBps,
        int24 _tickLower,
        int24 _tickUpper,
        uint16 _maxRebalCostBps,
        uint16 _maxDriftBps
    ) ERC20("Net vault share", "NETV", 18) {
        if (key_.currency0.isAddressZero()) revert NativeUnsupported();
        if (_perfBps > _hook.MAX_PERF_BPS()) revert NetHook.PerfTooHigh(_perfBps);
        // A cap above 10% of the vault per rebalance would not stop a curator draining principal.
        if (_maxRebalCostBps > CAP_LIMIT) revert RebalCapTooHigh(_maxRebalCostBps);
        // Shares are priced at P̂ while liquidity moves at the live price; past 10% the guard would let a
        // depositor take a material cut of the other LPs' value. `_checkDrift` also relies on cap < 300%.
        if (_maxDriftBps > CAP_LIMIT) revert DriftCapTooHigh();
        poolManager = _poolManager;
        hook = _hook;
        curator = _curator;
        perfBps = _perfBps;
        MAX_REBAL_COST_BPS = _maxRebalCostBps;
        MAX_DRIFT_BPS = _maxDriftBps;
        id = key_.toId();
        c0 = key_.currency0;
        c1 = key_.currency1;
        fee = key_.fee;
        tickSpacing = key_.tickSpacing;
        tickLower = _tickLower;
        tickUpper = _tickUpper;
    }

    // ================================================================== shares are not transferable

    function transfer(address, uint256) public pure override returns (bool) {
        revert NonTransferable();
    }

    function transferFrom(address, address, uint256) public pure override returns (bool) {
        revert NonTransferable();
    }

    // ================================================================== entry points

    /// @notice Deposit up to the given amounts at the current range (pulled from the caller).
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares) external returns (uint256 shares) {
        shares = abi.decode(
            poolManager.unlock(abi.encode(DEPOSIT, abi.encode(msg.sender, amount0Max, amount1Max, minShares))),
            (uint256)
        );
    }

    /// @notice Redeem `shares` for the caller's pro-rata part of the position and idle balances.
    ///         Reverts with `Drift` if the live price is more than MAX_DRIFT_BPS away from P̂.
    function withdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        return _exitVia(WITHDRAW, shares, to);
    }

    /// @notice `withdraw` without the drift check, so LPs cannot be locked in by a stale P̂ or a stuck
    ///         pool. The tokens out are the same pro-rata share; the exit fee is the larger of the fees
    ///         priced at P̂ and at the live price (worse of the two for the LP), so it cannot be used
    ///         to dodge the fee.
    function emergencyWithdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        return _exitVia(EMERGENCY, shares, to);
    }

    function _exitVia(uint8 action, uint256 shares, address to) internal returns (uint256, uint256) {
        return
            abi.decode(poolManager.unlock(abi.encode(action, abi.encode(msg.sender, shares, to))), (uint256, uint256));
    }

    /// @notice Curator: move the vault to [lo, hi), optionally swapping idle tokens through the pool on the
    ///         way. The swap's cost at P̂ (value paid − value received, if positive) is charged to the
    ///         curator side of every LP (spec §2.5); ℓ_f is not resized. Reverts if that cost is above
    ///         MAX_REBAL_COST_BPS of the vault's value at P̂ before the swap.
    function rebalance(int24 lo, int24 hi, SwapParams calldata swap) external returns (uint256 cost) {
        if (msg.sender != curator) revert NotCurator();
        cost = abi.decode(poolManager.unlock(abi.encode(REBALANCE, abi.encode(lo, hi, swap))), (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (uint8 action, bytes memory args) = abi.decode(data, (uint8, bytes));
        _sync();
        if (action == DEPOSIT) {
            (address lp, uint256 a0, uint256 a1, uint256 minShares) =
                abi.decode(args, (address, uint256, uint256, uint256));
            return abi.encode(_deposit(lp, a0, a1, minShares));
        }
        if (action == REBALANCE) {
            (int24 lo, int24 hi, SwapParams memory sp) = abi.decode(args, (int24, int24, SwapParams));
            return abi.encode(_rebalance(lo, hi, sp));
        }
        (address lp_, uint256 shares, address to) = abi.decode(args, (address, uint256, address));
        (uint256 o0, uint256 o1) = _withdraw(lp_, shares, to, action == EMERGENCY);
        return abi.encode(o0, o1);
    }

    // ================================================================== pool plumbing

    function _key() internal view returns (PoolKey memory) {
        return PoolKey(c0, c1, fee, tickSpacing, IHooks(address(hook)));
    }

    function positionKey() public view returns (bytes32) {
        return Position.calculatePositionKey(address(this), tickLower, tickUpper, 0);
    }

    function liquidity() public view returns (uint128) {
        return poolManager.getPositionLiquidity(id, positionKey());
    }

    function _modify(int256 delta) internal returns (BalanceDelta callerDelta, BalanceDelta fees) {
        (callerDelta, fees) = poolManager.modifyLiquidity(
            _key(),
            ModifyLiquidityParams({tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: delta, salt: 0}),
            REGISTER
        );
    }

    function _takeToIdle(BalanceDelta d) internal {
        if (d.amount0() > 0) {
            uint256 a = uint256(int256(d.amount0()));
            poolManager.take(c0, address(this), a);
            idle0 += a;
        }
        if (d.amount1() > 0) {
            uint256 a = uint256(int256(d.amount1()));
            poolManager.take(c1, address(this), a);
            idle1 += a;
        }
    }

    function _pay(Currency c, address from, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.sync(c);
        if (from == address(this)) ERC20(Currency.unwrap(c)).safeTransfer(address(poolManager), amount);
        else ERC20(Currency.unwrap(c)).safeTransferFrom(from, address(poolManager), amount);
        poolManager.settle();
    }

    function _sHat() internal view returns (uint160 s) {
        (s,) = hook.closeState(id);
    }

    /// @dev Revert with `Drift` unless |p/p̂ − 1| ≤ MAX_DRIFT_BPS, with p the live price (√p = s) and p̂ = P̂
    ///      (√p̂ = h). From the sqrt prices: |p/p̂ − 1| = |s² − h²|/h² = |s − h|·(s + h)/h², so the check is
    ///          ⌈|s − h|·(s + h)/h⌉ · 10_000 ≤ MAX_DRIFT_BPS · h
    ///      The division rounds up, so the check rounds toward reverting. |s − h| > h means p/p̂ > 4, far past
    ///      any cap (≤ 10%); it reverts early, which also bounds the mulDiv.
    function _checkDrift(uint160 h) internal view returns (uint160 s) {
        (s,,,) = poolManager.getSlot0(id);
        uint256 d = s > h ? s - h : h - s;
        if (d > h || FullMath.mulDivRoundingUp(d, uint256(s) + h, h) * 10_000 > uint256(MAX_DRIFT_BPS) * h) {
            revert Drift();
        }
    }

    /// @dev Token1 value of the whole vault at √P̂.
    function _vaultValue(uint160 s) internal view returns (uint256) {
        return NetMath.positionValue(liquidity(), tickLower, tickUpper, s) + NetMath.value0(idle0, s, false) + idle1;
    }

    // ================================================================== indices

    /// @dev Add one sync's curator-side growth to `x`: `feeValue` collected (token1 at P̂) and the range's
    ///      inside values moving from the stored snapshots to (lvrIn, secIn), at liquidity `l`.
    function _accrue(Idx memory x, uint256 feeValue, uint256 lvrIn, uint64 secIn, uint128 l, uint256 supply)
        internal
        view
    {
        if (supply == 0) return;
        unchecked {
            x.fee += FullMath.mulDiv(feeValue, FixedPoint128.Q128, supply);
            uint256 lvr = FullMath.mulDivRoundingUp(l, lvrIn - lvrInsideSnapX128, FixedPoint128.Q128);
            x.lvr += FullMath.mulDivRoundingUp(lvr, FixedPoint128.Q128, supply);
            uint256 ls = uint256(l) * uint64(secIn - secondsInsideSnap);
            x.lsec += FullMath.mulDivRoundingUp(ls, Q64, supply);
        }
    }

    /// @dev Touch the meter, collect the position's fees into idle (zero-delta poke) and book the
    ///      curator-side growth since the last sync into the indices.
    function _sync() internal {
        uint128 l = liquidity();
        if (l == 0) return;
        (BalanceDelta d,) = _modify(0);
        _takeToIdle(d);
        uint256 fv = NetMath.value0(uint256(int256(d.amount0())), _sHat(), false) + uint256(int256(d.amount1()));
        (uint256 lvrIn, uint64 secIn) = hook.lvrGrowthInside(id, tickLower, tickUpper);
        Idx memory x = idx;
        _accrue(x, fv, lvrIn, secIn, l, totalSupply);
        idx = x;
        lvrInsideSnapX128 = lvrIn;
        secondsInsideSnap = secIn;
    }

    function _snapRange() internal {
        (lvrInsideSnapX128, secondsInsideSnap) = hook.lvrGrowthInside(id, tickLower, tickUpper);
    }

    /// @dev The indices as a sync now would leave them (fees from v4's feeGrowthInside).
    function _idxNow() internal view returns (Idx memory x, uint256 fv) {
        x = idx;
        uint128 l = liquidity();
        if (l == 0) return (x, 0);
        (, uint256 f0Last, uint256 f1Last) = poolManager.getPositionInfo(id, positionKey());
        (uint256 f0, uint256 f1) = poolManager.getFeeGrowthInside(id, tickLower, tickUpper);
        unchecked {
            fv = NetMath.value0(FullMath.mulDiv(f0 - f0Last, l, FixedPoint128.Q128), _sHat(), false)
                + FullMath.mulDiv(f1 - f1Last, l, FixedPoint128.Q128);
        }
        (uint256 lvrIn, uint64 secIn) = hook.lvrGrowthInside(id, tickLower, tickUpper);
        _accrue(x, fv, lvrIn, secIn, l, totalSupply);
    }

    // ================================================================== LP accounts (spec §2.5)

    /// @dev Benchmark index values now: Φ_G + Λ_G (fee part) and Λ_G.
    struct Bench {
        uint256 phiFee;
        uint256 lvrGlobal;
    }

    function _bench() internal view returns (Bench memory b) {
        (b.lvrGlobal,) = hook.growth(id);
        unchecked {
            b.phiFee = hook.phiGNow(id) + b.lvrGlobal;
        }
    }

    /// @dev Crystallise the LP's accruals at `sh` shares and move its snapshots to (x, b).
    function _checkpoint(Lp memory p, Idx memory x, Bench memory b, uint256 sh) internal pure {
        unchecked {
            p.accFeeC += FullMath.mulDiv(sh, x.fee - p.snapFee, FixedPoint128.Q128);
            p.accLvrC += FullMath.mulDivRoundingUp(sh, x.lvr - p.snapLvr, FixedPoint128.Q128);
            p.accLsecC += FullMath.mulDivRoundingUp(sh, x.lsec - p.snapLsec, Q64);
            p.accCostC += FullMath.mulDivRoundingUp(sh, x.cost - p.snapCost, FixedPoint128.Q128);
            p.accFeeF += FullMath.mulDivRoundingUp(p.lF, b.phiFee - p.phiFeeSnapX128, FixedPoint128.Q128);
            p.accLvrF += FullMath.mulDivRoundingUp(p.lF, b.lvrGlobal - p.lvrGlobalSnapX128, FixedPoint128.Q128);
        }
        p.snapFee = x.fee;
        p.snapLvr = x.lvr;
        p.snapLsec = x.lsec;
        p.snapCost = x.cost;
        p.phiFeeSnapX128 = b.phiFee;
        p.lvrGlobalSnapX128 = b.lvrGlobal;
    }

    /// @dev Exit-time meter state.
    struct Exit {
        uint256 W;
        uint256 tau; // seconds since the current window started
        uint256 hold; // seconds since entry
        bool inRange; // vault holds liquidity and lo ≤ mean tick < hi
        int24 lastTick;
        int40 lastMeanQ8;
        uint96 rate;
        uint160 s;
    }

    function _exitState(Lp memory p) internal view returns (Exit memory e) {
        NetHook.Meter memory m = hook.getMeter(id);
        (e.s, e.rate) = hook.closeState(id);
        e.W = m.window;
        e.tau = m.lastTs - uint256(m.windowId) * e.W;
        e.hold = m.lastTs - uint256(p.entryTs);
        e.lastTick = m.lastTick;
        e.lastMeanQ8 = m.lastMeanQ8;
        int24 cur = LvrMath.floorTick(m.lastMeanQ8);
        e.inRange = liquidity() > 0 && tickLower <= cur && cur < tickUpper;
    }

    struct Totals {
        uint256 feeC;
        uint256 lvrC; // realised + stub, or expected (short hold)
        uint256 costC;
        uint256 feeF;
        uint256 lvrF;
    }

    /// @notice Totals since entry (token1) as booked if the LP (already checkpointed) exited `sh` of its
    ///         shares now, at the meter's last touch. Same rules as the phase-2 hook's per-position
    ///         totals (spec §2.4–2.6), per LP:
    ///         the LP's part of the range is lEff = L·sh/supply.
    function _totals(Lp memory p, uint256 sh) internal view returns (Totals memory t) {
        Exit memory e = _exitState(p);
        uint256 lEff = totalSupply == 0 ? 0 : FullMath.mulDiv(liquidity(), sh, totalSupply);
        t.feeC = p.accFeeC;
        t.costC = p.accCostC;
        t.feeF = p.accFeeF;
        if (e.hold < hook.minHold(e.W)) {
            uint256 ls = p.accLsecC;
            if (e.inRange) ls += lEff * (e.tau + e.W / 2);
            if (ls > lEff * e.hold) ls = lEff * e.hold;
            t.lvrC = FullMath.mulDivRoundingUp(ls, NetMath.expectedPerL(e.rate, 1, e.s), FixedPoint128.Q128);
            t.lvrF = FullMath.mulDivRoundingUp(p.lF, NetMath.expectedPerL(e.rate, e.hold, e.s), FixedPoint128.Q128);
        } else {
            uint256 stub = NetMath.stubPerL(e.lastTick, e.lastMeanQ8, e.tau, e.W, e.rate, e.s);
            t.lvrC = p.accLvrC + (e.inRange ? FullMath.mulDivRoundingUp(lEff, stub, FixedPoint128.Q128) : 0);
            t.lvrF = p.accLvrF + FullMath.mulDivRoundingUp(p.lF, stub, FixedPoint128.Q128);
        }
    }

    function getLp(address lp) external view returns (Lp memory) {
        return lps[lp];
    }

    /// @notice Curator-side and benchmark totals for `lp` if it exited now (see `_totals`).
    function pendingTotals(address lp) public view returns (Totals memory t) {
        Lp memory p = lps[lp];
        if (p.entryTs == 0) return t;
        uint256 sh = balanceOf[lp];
        (Idx memory x,) = _idxNow();
        _checkpoint(p, x, _bench(), sh);
        t = _totals(p, sh);
    }

    /// @notice net_c = fees − LVR − rebalance cost, net_f = benchmark fees − LVR (token1).
    function pendingNet(address lp) external view returns (int256 netC, int256 netF) {
        Totals memory t = pendingTotals(lp);
        netC = int256(t.feeC) - int256(t.lvrC) - int256(t.costC);
        netF = int256(t.feeF) - int256(t.lvrF);
    }

    // ================================================================== exit fee (spec §2.5)

    /// @dev PERF · min(φ·E', φ·H) for redeeming `shares` of the LP's `sh` (already checkpointed), with
    ///      `vaultValue` the whole vault at P̂ including fees just collected. Token1, rounded down.
    function _perfFee(Lp memory p, uint256 shares, uint256 sh, uint256 vaultValue, uint160 s)
        internal
        view
        returns (uint256 fee, int256 excess, int256 h)
    {
        Totals memory t = _totals(p, sh);
        int256 netF = int256(t.feeF) - int256(t.lvrF);
        excess = int256(t.feeC) - int256(t.lvrC) - int256(t.costC) - (netF > 0 ? netF : int256(0)); // hurdle
        uint256 dep = NetMath.value0(p.x0Dep, s, true) + p.y0Dep;
        h = int256(FullMath.mulDiv(vaultValue, sh, totalSupply)) - int256(dep); // P&L vs HODL, per LP
        fee = NetMath.perfFee(excess, h, p.hwmCarry, perfBps, uint128(shares), uint128(sh), dep / H_DUST_DIV);
    }

    /// @notice (fee, excess, H) that redeeming `shares` of `lp` would book now (token1 at P̂), before the
    ///         split over the withdrawn tokens. Uses the meter's last touch, as the exit does.
    function previewExitFee(address lp, uint256 shares) external view returns (uint256 fee, int256 excess, int256 h) {
        Lp memory p = lps[lp];
        uint256 sh = balanceOf[lp];
        if (p.entryTs == 0 || shares == 0 || shares > sh) return (0, 0, 0);
        (Idx memory x, uint256 fv) = _idxNow();
        _checkpoint(p, x, _bench(), sh);
        uint160 s = _sHat();
        return _perfFee(p, shares, sh, _vaultValue(s) + fv, s);
    }

    // ================================================================== deposit / withdraw

    function _deposit(address lp, uint256 a0Max, uint256 a1Max, uint256 minShares) internal returns (uint256 shares) {
        uint160 s = _sHat();
        _checkDrift(s);
        uint256 vBefore = _vaultValue(s);
        (uint256 x0, uint256 y0) = _addLiquidity(lp, a0Max, a1Max);
        uint256 v = NetMath.value0(x0, s, false) + y0;
        shares = totalSupply == 0 ? v : FullMath.mulDiv(v, totalSupply, vBefore);
        if (shares == 0) revert ZeroShares();
        if (shares < minShares) revert Slippage();
        _mint(lp, shares);
        _book(lp, x0, y0, s, shares);
    }

    /// @dev Deposit side of the account: open it, or merge a top-up into it (`_merge`); then add principal
    ///      and grow ℓ_f by V/(2√P̂). No fee is charged at deposit.
    function _book(address lp, uint256 x0, uint256 y0, uint160 s, uint256 shares) internal {
        Lp memory p = lps[lp];
        if (p.entryTs == 0) {
            p.entryTs = uint32(block.timestamp);
            _checkpoint(p, idx, _bench(), 0); // snapshots only
        } else {
            _merge(p, balanceOf[lp] - shares);
        }
        p.x0Dep += x0;
        p.y0Dep += y0;
        uint128 dl = NetMath.fullRangeLiquidity(NetMath.value0(x0, s, true) + y0, s);
        p.lF += dl;
        lps[lp] = p;
        emit Deposited(lp, x0, y0, shares, p.lF);
    }

    /// @dev Top-up merge (#22, spec §2.5 "Top-up"), on the account at its old shares `shOld`, before the new
    ///      lot's principal and ℓ_f are added. Keeps E' = excess − hwmCarry additive across the merge:
    ///          E'(exit) = E'(merge) + excess of the merged account after the merge
    ///      so a top-up neither forgives nor deepens an existing deficit (a loss must be earned back by the
    ///      merged account before any fee) and the new lot's P&L never nets against the old lot's hurdle.
    ///      - Curator side (fees, LVR, L·s, cost) is linear in shares: crystallising at the old shares and
    ///        moving the snapshots to the current indices IS the share-weighted average of the entry
    ///        snapshots, snap = Σ sᵢ·snapᵢ / Σ sᵢ, without the blend's rounding. Kept cumulative.
    ///      - Benchmark side enters E' through the hurdle max(net_f, 0), which is not linear. Crystallise it:
    ///            hwmCarry += max(accFeeF − accLvrF, 0);   accFeeF = accLvrF = 0
    ///        Exact (no new rounding): accFeeF and accLvrF are both rounded up when booked.
    ///      - Inside the minimum hold the short-hold rule books the benchmark's expected LVR over the whole
    ///        hold, so the benchmark stays one segment there (plain cumulative add).
    ///      - entryTs (first deposit), principal and ℓ_f add up as before; the carry is absolute: the new lot
    ///        brings none and the old carry is not diluted by the new shares.
    function _merge(Lp memory p, uint256 shOld) internal view {
        _checkpoint(p, idx, _bench(), shOld);
        NetHook.Meter memory m = hook.getMeter(id);
        if (m.lastTs - uint256(p.entryTs) < hook.minHold(m.window)) return;
        if (p.accFeeF > p.accLvrF) p.hwmCarry += p.accFeeF - p.accLvrF;
        p.accFeeF = 0;
        p.accLvrF = 0;
    }

    /// @dev Add the most liquidity the amounts allow at the live price, paid by `from`; return the principal.
    function _addLiquidity(address from, uint256 a0Max, uint256 a1Max) internal returns (uint256 x0, uint256 y0) {
        bool wasLive = liquidity() > 0;
        (uint160 sqrtP,,,) = poolManager.getSlot0(id);
        uint128 l = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), a0Max, a1Max
        );
        if (l == 0) revert ZeroLiquidity();
        (BalanceDelta d, BalanceDelta f) = _modify(int256(uint256(l)));
        if (!hook.registered(id, positionKey())) revert NotRegistered();
        if (!wasLive) _snapRange();
        // Principal paid in = −(callerDelta − fees). Fees are 0 here (just poked); any are kept as idle.
        x0 = uint256(-int256(d.amount0() - f.amount0()));
        y0 = uint256(-int256(d.amount1() - f.amount1()));
        if (from == address(this)) {
            idle0 -= x0;
            idle1 -= y0;
        }
        _pay(c0, from, x0);
        _pay(c1, from, y0);
        _takeToIdle(f);
    }

    function _rebalance(int24 lo, int24 hi, SwapParams memory sp) internal returns (uint256 cost) {
        uint256 v = _vaultValue(_sHat()); // before the swap, fees just collected by `_sync` included
        uint128 l = liquidity();
        if (l > 0) {
            (BalanceDelta d,) = _modify(-int256(uint256(l)));
            _takeToIdle(d);
        }
        if (sp.amountSpecified != 0) cost = _swap(sp);
        // Cost is rounded up (paid up, received down) and v down, so the check rounds against the curator.
        if (cost * 10_000 > v * MAX_REBAL_COST_BPS) revert RebalCostTooHigh(cost, v);
        tickLower = lo;
        tickUpper = hi;
        if (idle0 > 0 || idle1 > 0) _addLiquidity(address(this), idle0, idle1);
        if (cost > 0) {
            unchecked {
                idx.cost += FullMath.mulDivRoundingUp(cost, FixedPoint128.Q128, totalSupply);
            }
        }
        emit Rebalanced(lo, hi, cost);
    }

    /// @dev Swap idle tokens through the pool; return the cost at P̂ (0 if the swap gained at P̂).
    function _swap(SwapParams memory sp) internal returns (uint256 cost) {
        BalanceDelta d = poolManager.swap(_key(), sp, "");
        uint160 s = _sHat();
        uint256 paid;
        uint256 recv;
        if (d.amount0() < 0) {
            uint256 a = uint256(-int256(d.amount0()));
            idle0 -= a;
            _pay(c0, address(this), a);
            paid = NetMath.value0(a, s, true);
        }
        if (d.amount1() < 0) {
            uint256 a = uint256(-int256(d.amount1()));
            idle1 -= a;
            _pay(c1, address(this), a);
            paid += a;
        }
        if (d.amount0() > 0) recv = NetMath.value0(uint256(int256(d.amount0())), s, false);
        if (d.amount1() > 0) recv += uint256(int256(d.amount1()));
        _takeToIdle(d);
        if (paid > recv) cost = paid - recv;
    }

    /// @dev `emergency` skips the drift check and charges the larger of the fees at P̂ and at the live price
    ///      (excess and H emitted are the charged ones). The fee is token1 value, split at P̂ either way.
    function _withdraw(address lp, uint256 shares, address to, bool emergency)
        internal
        returns (uint256 out0, uint256 out1)
    {
        uint256 shBefore = balanceOf[lp];
        if (shares == 0 || shares > shBefore) revert InsufficientShares();
        Lp memory p = lps[lp];
        _checkpoint(p, idx, _bench(), shBefore);
        uint160 s = _sHat();
        (uint256 fee, int256 excess, int256 h) = _exitFee(p, shares, shBefore, s, emergency);

        (out0, out1) = _redeem(shares);
        _burn(lp, shares);
        if (shares == shBefore) {
            delete lps[lp];
        } else {
            _scale(p, shBefore - shares, shBefore);
            lps[lp] = p;
        }
        (uint256 f0, uint256 f1) = NetMath.splitFee(fee, out0, out1, s);
        _send(f0, f1, curator);
        out0 -= f0;
        out1 -= f1;
        _send(out0, out1, to);
        emit ExitFee(lp, f0, f1, excess, h);
        emit Withdrawn(lp, shares, out0, out1);
    }

    function _exitFee(Lp memory p, uint256 shares, uint256 sh, uint160 s, bool emergency)
        internal
        view
        returns (uint256 fee, int256 excess, int256 h)
    {
        if (!emergency) _checkDrift(s);
        (fee, excess, h) = _perfFee(p, shares, sh, _vaultValue(s), s);
        if (emergency) {
            (uint160 sLive,,,) = poolManager.getSlot0(id);
            (uint256 fL, int256 eL, int256 hL) = _perfFee(p, shares, sh, _vaultValue(sLive), sLive);
            if (fL > fee) (fee, excess, h) = (fL, eL, hL);
        }
    }

    function _send(uint256 a0, uint256 a1, address to) internal {
        if (a0 > 0) ERC20(Currency.unwrap(c0)).safeTransfer(to, a0);
        if (a1 > 0) ERC20(Currency.unwrap(c1)).safeTransfer(to, a1);
    }

    /// @dev Pull `shares`/supply of the position and of idle into the vault; return the amounts.
    function _redeem(uint256 shares) internal returns (uint256 out0, uint256 out1) {
        uint256 supply = totalSupply;
        uint128 lRem = uint128(FullMath.mulDiv(liquidity(), shares, supply));
        out0 = FullMath.mulDiv(idle0, shares, supply);
        out1 = FullMath.mulDiv(idle1, shares, supply);
        if (lRem > 0) {
            (BalanceDelta d,) = _modify(-int256(uint256(lRem)));
            _takeToIdle(d);
            out0 += uint256(int256(d.amount0()));
            out1 += uint256(int256(d.amount1()));
        }
        idle0 -= out0;
        idle1 -= out1;
    }

    /// @dev Partial exit (#22, spec §2.5 "HWM carry across partial withdrawals"): keep fraction `keep`/`all`
    ///      of every crystallised amount. The account is never reset, so the remaining shares keep their
    ///      high-water-mark state: their part of the deficit (negative E') stays in the scaled accruals and
    ///          hwmCarry' = ⌈hwmCarry · keep / all⌉
    ///      and a later exit of the rest pays (within rounding) keep/all of what one exit of the whole
    ///      account would. Rounding favours the LP: curator fees down; LVR, cost, benchmark, principal and
    ///      the carry up.
    function _scale(Lp memory p, uint256 keep, uint256 all) internal pure {
        p.accFeeC = FullMath.mulDiv(p.accFeeC, keep, all);
        p.accLvrC = FullMath.mulDivRoundingUp(p.accLvrC, keep, all);
        p.accLsecC = FullMath.mulDivRoundingUp(p.accLsecC, keep, all);
        p.accCostC = FullMath.mulDivRoundingUp(p.accCostC, keep, all);
        p.accFeeF = FullMath.mulDivRoundingUp(p.accFeeF, keep, all);
        p.accLvrF = FullMath.mulDivRoundingUp(p.accLvrF, keep, all);
        p.hwmCarry = FullMath.mulDivRoundingUp(p.hwmCarry, keep, all);
        p.x0Dep = FullMath.mulDivRoundingUp(p.x0Dep, keep, all);
        p.y0Dep = FullMath.mulDivRoundingUp(p.y0Dep, keep, all);
        p.lF = uint128(FullMath.mulDivRoundingUp(p.lF, keep, all));
    }

    function totalValue() external view returns (uint256) {
        return _vaultValue(_sHat());
    }
}
