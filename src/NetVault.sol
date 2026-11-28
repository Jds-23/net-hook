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
import {NetMath} from "./libraries/NetMath.sol";
import {Idx, VaultIdx} from "./libraries/VaultIdx.sol";
import {NetAccountant} from "./NetAccountant.sol";

/// @title NetVault (phase 3: per-LP accounts)
/// @notice A curated vault holding one v4 range on a Net pool. LPs hold non-transferable shares. Each LP
///         has its own benchmark, HODL cap and high-water mark (spec §2.5: "per LP account, never per
///         position"), so a curator cannot harvest a fee on one range while losing on the next.
/// @dev The vault's position is registered with the hook meter-only (hookData `0x01`): the hook keeps
///      no account and takes no exit fee for it. The vault books the curator side through per-share
///      indices (fees, realised LVR, L·seconds inside, rebalance cost) updated at every vault action. The
///      per-LP accounts, the exit fee rule and the preview views live in `accountant` (NetAccountant,
///      created by this constructor, #32); the vault calls it on deposit and withdraw, then moves the
///      tokens and emits the events.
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
    error RebalWindowBad();
    error RebalWindowCapHit(uint256 used, uint256 cap);
    error RebalTooSoon(uint256 nextTs);

    event Deposited(address indexed lp, uint256 amount0, uint256 amount1, uint256 shares, uint128 lF);
    event Withdrawn(address indexed lp, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalanced(int24 tickLower, int24 tickUpper, uint256 cost);
    event ExitFee(address indexed lp, uint256 fee0, uint256 fee1, int256 excess, int256 hodlPnl);

    uint8 internal constant DEPOSIT = 0;
    uint8 internal constant WITHDRAW = 1;
    uint8 internal constant REBALANCE = 2;
    uint8 internal constant EMERGENCY = 3;
    bytes internal constant REGISTER = hex"01"; // meter-only registration
    uint16 internal constant CAP_LIMIT = 1_000; // MAX_REBAL_COST_BPS, MAX_DRIFT_BPS, MAX_REBAL_WINDOW_BPS ≤ 10%

    IPoolManager public immutable poolManager;
    NetHook public immutable hook;
    address public immutable curator;
    uint16 public immutable perfBps;
    /// @notice Max rebalance swap cost at P̂, in bps of the vault's value at P̂ before the swap (#23).
    uint16 public immutable MAX_REBAL_COST_BPS;
    /// @notice Max |p/P̂ − 1| (live pool price vs P̂), in bps, for `deposit`, `withdraw` and `rebalance` (#24).
    uint16 public immutable MAX_DRIFT_BPS;
    /// @notice Length of the fixed window over which rebalance costs add up, in seconds.
    uint32 public immutable REBAL_WINDOW;
    /// @notice Max Σ ⌈cost·1e4 / V⌉ of the rebalances in one window, in bps (each term at its own V).
    uint16 public immutable MAX_REBAL_WINDOW_BPS;
    /// @notice Min seconds between two rebalances.
    uint32 public immutable MIN_REBAL_INTERVAL;
    PoolId public immutable id;
    Currency internal immutable c0;
    Currency internal immutable c1;
    uint24 internal immutable fee;
    int24 internal immutable tickSpacing;

    int24 public tickLower;
    int24 public tickUpper;
    uint256 public idle0; // tokens held by the vault outside the position (collected fees, leftovers)
    uint256 public idle1;

    Idx public idx;
    uint256 public lvrInsideSnapX128; // hook lvrGrowthInside of the current range at the last sync
    uint64 public secondsInsideSnap;
    // Rebalance guards; same slot as `secondsInsideSnap`.
    uint64 public lastRebalTs;
    uint64 public windowStart;
    uint64 public windowCostBps; // Σ bps booked in the window starting at `windowStart`

    /// @notice Per-LP accounts and exit fee (CREATE from this vault at nonce 1).
    NetAccountant public immutable accountant;

    constructor(
        IPoolManager _poolManager,
        NetHook _hook,
        PoolKey memory key_,
        address _curator,
        uint16 _perfBps,
        int24 _tickLower,
        int24 _tickUpper,
        uint16 _maxRebalCostBps,
        uint16 _maxDriftBps,
        uint32 _rebalWindow,
        uint16 _maxRebalWindowBps,
        uint32 _minRebalInterval
    ) ERC20("Net vault share", "NETV", 18) {
        if (key_.currency0.isAddressZero()) revert NativeUnsupported();
        if (_perfBps > _hook.MAX_PERF_BPS()) revert NetHook.PerfTooHigh(_perfBps);
        // A cap above 10% of the vault per rebalance would not stop a curator draining principal.
        if (_maxRebalCostBps > CAP_LIMIT) revert RebalCapTooHigh(_maxRebalCostBps);
        // Shares are priced at P̂ while liquidity moves at the live price; past 10% the guard would let a
        // depositor take a material cut of the other LPs' value. `_checkDrift` also relies on cap < 300%.
        if (_maxDriftBps > CAP_LIMIT) revert DriftCapTooHigh();
        // The window cap is at least one rebalance's cap (a single legal rebalance always fits) and at most
        // CAP_LIMIT; a zero window would reset on every rebalance and cap nothing.
        if (_rebalWindow == 0 || _maxRebalWindowBps > CAP_LIMIT || _maxRebalWindowBps < _maxRebalCostBps) {
            revert RebalWindowBad();
        }
        poolManager = _poolManager;
        hook = _hook;
        curator = _curator;
        perfBps = _perfBps;
        MAX_REBAL_COST_BPS = _maxRebalCostBps;
        MAX_DRIFT_BPS = _maxDriftBps;
        REBAL_WINDOW = _rebalWindow;
        MAX_REBAL_WINDOW_BPS = _maxRebalWindowBps;
        MIN_REBAL_INTERVAL = _minRebalInterval;
        id = key_.toId();
        c0 = key_.currency0;
        c1 = key_.currency1;
        fee = key_.fee;
        tickSpacing = key_.tickSpacing;
        tickLower = _tickLower;
        tickUpper = _tickUpper;
        accountant = new NetAccountant(_poolManager, _hook, id, _perfBps);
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
    ///         MAX_REBAL_COST_BPS of the vault's value at P̂ before the swap, if the window's summed cost
    ///         would pass MAX_REBAL_WINDOW_BPS, within MIN_REBAL_INTERVAL of the last rebalance, or on drift.
    function rebalance(int24 lo, int24 hi, SwapParams calldata swap) external returns (uint256 cost) {
        if (msg.sender != curator) revert NotCurator();
        uint256 next = uint256(lastRebalTs) + MIN_REBAL_INTERVAL;
        if (lastRebalTs != 0 && block.timestamp < next) revert RebalTooSoon(next);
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
        unchecked {
            VaultIdx.accrue(x, fv, lvrIn - lvrInsideSnapX128, secIn - secondsInsideSnap, l, totalSupply);
        }
        idx = x;
        lvrInsideSnapX128 = lvrIn;
        secondsInsideSnap = secIn;
    }

    function _snapRange() internal {
        (lvrInsideSnapX128, secondsInsideSnap) = hook.lvrGrowthInside(id, tickLower, tickUpper);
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

    /// @dev Book the deposit in the LP's account (opened or merged by the accountant), at the shares before
    ///      this mint, and emit it with the LP's new ℓ_f.
    function _book(address lp, uint256 x0, uint256 y0, uint160 s, uint256 shares) internal {
        uint128 lF = accountant.onDeposit(lp, x0, y0, s, balanceOf[lp] - shares);
        emit Deposited(lp, x0, y0, shares, lF);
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
        uint160 h = _sHat();
        _checkDrift(h); // no range placed (or swap valued) at a P̂ the live price has left
        uint256 v = _vaultValue(h); // before the swap, fees just collected by `_sync` included
        uint128 l = liquidity();
        if (l > 0) {
            (BalanceDelta d,) = _modify(-int256(uint256(l)));
            _takeToIdle(d);
        }
        if (sp.amountSpecified != 0) cost = _swap(sp);
        // Cost is rounded up (paid up, received down) and v down, so the check rounds against the curator.
        if (cost * 10_000 > v * MAX_REBAL_COST_BPS) revert RebalCostTooHigh(cost, v);
        _meterCost(cost, v);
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

    /// @dev Add ⌈cost·1e4 / v⌉ (rounded up, against the curator) to the window's sum, opening a new window
    ///      once REBAL_WINDOW has passed since `windowStart`; revert above MAX_REBAL_WINDOW_BPS. Stamps the
    ///      rebalance time for the cooldown. v > 0 whenever cost > 0 (the per-call check reverts otherwise).
    function _meterCost(uint256 cost, uint256 v) internal {
        uint256 used = windowCostBps;
        if (block.timestamp >= uint256(windowStart) + REBAL_WINDOW) {
            used = 0;
            windowStart = uint64(block.timestamp);
        }
        if (cost > 0) used += FullMath.mulDivRoundingUp(cost, 10_000, v);
        if (used > MAX_REBAL_WINDOW_BPS) revert RebalWindowCapHit(used, MAX_REBAL_WINDOW_BPS);
        windowCostBps = uint64(used);
        lastRebalTs = uint64(block.timestamp);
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
    ///      (excess and H emitted are the charged ones). The fee is token1 value, split at P̂ either way. The
    ///      accountant books it before the redemption, at the supply, liquidity and indices of this sync.
    function _withdraw(address lp, uint256 shares, address to, bool emergency)
        internal
        returns (uint256 out0, uint256 out1)
    {
        uint256 shBefore = balanceOf[lp];
        if (shares == 0 || shares > shBefore) revert InsufficientShares();
        uint160 s = _sHat();
        NetAccountant.Prices memory px = NetAccountant.Prices(s, _vaultValue(s), 0, 0);
        if (emergency) {
            (px.sLive,,,) = poolManager.getSlot0(id);
            px.vLive = _vaultValue(px.sLive);
        } else {
            _checkDrift(s);
        }
        (uint256 fee_, int256 excess, int256 h) = accountant.onWithdraw(lp, shares, shBefore, px);

        (out0, out1) = _redeem(shares);
        _burn(lp, shares);
        (uint256 f0, uint256 f1) = NetMath.splitFee(fee_, out0, out1, s);
        _send(f0, f1, curator);
        out0 -= f0;
        out1 -= f1;
        _send(out0, out1, to);
        emit ExitFee(lp, f0, f1, excess, h);
        emit Withdrawn(lp, shares, out0, out1);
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

    function totalValue() external view returns (uint256) {
        return _vaultValue(_sHat());
    }
}
