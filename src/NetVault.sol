// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

import {NetHook} from "./NetHook.sol";
import {NetAccountant} from "./NetAccountant.sol";
import {INetAccountant} from "./interfaces/INetAccountant.sol";
import {INetVault, INetVaultCore} from "./interfaces/INetVault.sol";
import {VaultIdx, VaultIndices} from "./libraries/VaultIdx.sol";
import {VaultMath, VaultHoldings, TokenAmounts} from "./vault/VaultMath.sol";
import {Token1, GrowthX128, SqrtPriceX96, Shares} from "./types/Units.sol";
import {ExitQuote, Valuation} from "./accounting/ExitFee.sol";

contract NetVault is ERC20, INetVaultCore {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using SafeTransferLib for ERC20;

    enum Action {
        Deposit,
        Withdraw,
        EmergencyWithdraw,
        Rebalance
    }

    struct DepositArgs {
        address lp;
        uint256 amount0Max;
        uint256 amount1Max;
        uint256 minShares;
    }

    struct ExitArgs {
        address lp;
        uint256 shares;
        address to;
    }

    struct RebalanceArgs {
        int24 newTickLower;
        int24 newTickUpper;
        SwapParams swapParams;
    }

    bytes internal constant METER_ONLY_REGISTRATION = hex"01";
    uint16 internal constant MAX_CAP_BPS = 1_000;

    /// @inheritdoc INetVaultCore
    IPoolManager public immutable poolManager;
    /// @inheritdoc INetVaultCore
    NetHook public immutable hook;
    /// @inheritdoc INetVaultCore
    INetAccountant public immutable accountant;
    /// @inheritdoc INetVaultCore
    address public immutable curator;
    /// @inheritdoc INetVaultCore
    uint16 public immutable perfBps;
    /// @inheritdoc INetVaultCore
    uint16 public immutable maxRebalanceCostBps;
    /// @inheritdoc INetVaultCore
    uint16 public immutable maxDriftBps;
    /// @inheritdoc INetVaultCore
    PoolId public immutable poolId;

    Currency internal immutable currency0;
    Currency internal immutable currency1;
    uint24 internal immutable lpFee;
    int24 internal immutable tickSpacing;

    /// @inheritdoc INetVaultCore
    int24 public tickLower;
    /// @inheritdoc INetVaultCore
    int24 public tickUpper;
    /// @inheritdoc INetVaultCore
    uint256 public idleToken0;
    /// @inheritdoc INetVaultCore
    uint256 public idleToken1;
    /// @inheritdoc INetVaultCore
    VaultIndices public indices;
    /// @inheritdoc INetVaultCore
    GrowthX128 public lvrInsideSnapshot;
    /// @inheritdoc INetVaultCore
    uint64 public secondsInsideSnapshot;

    constructor(
        IPoolManager poolManager_,
        NetHook hook_,
        PoolKey memory poolKey_,
        address curator_,
        uint16 perfBps_,
        int24 tickLower_,
        int24 tickUpper_,
        uint16 maxRebalanceCostBps_,
        uint16 maxDriftBps_
    ) ERC20("Net vault share", "NETV", 18) {
        if (poolKey_.currency0.isAddressZero()) revert INetVault.NativeUnsupported();
        if (perfBps_ > hook_.MAX_PERF_BPS()) revert NetHook.PerfTooHigh(perfBps_);
        if (maxRebalanceCostBps_ > MAX_CAP_BPS) revert INetVault.RebalanceCostCapTooHigh(maxRebalanceCostBps_);
        if (maxDriftBps_ > MAX_CAP_BPS) revert INetVault.DriftCapTooHigh(maxDriftBps_);
        poolManager = poolManager_;
        hook = hook_;
        curator = curator_;
        perfBps = perfBps_;
        maxRebalanceCostBps = maxRebalanceCostBps_;
        maxDriftBps = maxDriftBps_;
        poolId = poolKey_.toId();
        currency0 = poolKey_.currency0;
        currency1 = poolKey_.currency1;
        lpFee = poolKey_.fee;
        tickSpacing = poolKey_.tickSpacing;
        tickLower = tickLower_;
        tickUpper = tickUpper_;
        accountant = new NetAccountant(poolManager_, hook_, poolId, perfBps_);
    }

    /// @notice Always reverts with `NonTransferable`.
    function transfer(address, uint256) public pure override returns (bool) {
        revert INetVault.NonTransferable();
    }

    /// @notice Always reverts with `NonTransferable`.
    function transferFrom(address, address, uint256) public pure override returns (bool) {
        revert INetVault.NonTransferable();
    }

    /// @inheritdoc INetVaultCore
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares) external returns (uint256 shares) {
        DepositArgs memory args = DepositArgs(msg.sender, amount0Max, amount1Max, minShares);
        shares = abi.decode(poolManager.unlock(abi.encode(Action.Deposit, args)), (uint256));
    }

    /// @inheritdoc INetVaultCore
    function withdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        ExitArgs memory args = ExitArgs(msg.sender, shares, to);
        (amount0, amount1) = abi.decode(poolManager.unlock(abi.encode(Action.Withdraw, args)), (uint256, uint256));
    }

    /// @inheritdoc INetVaultCore
    function emergencyWithdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        ExitArgs memory args = ExitArgs(msg.sender, shares, to);
        (amount0, amount1) =
            abi.decode(poolManager.unlock(abi.encode(Action.EmergencyWithdraw, args)), (uint256, uint256));
    }

    /// @inheritdoc INetVaultCore
    function rebalance(int24 newTickLower, int24 newTickUpper, SwapParams calldata swapParams)
        external
        returns (uint256 cost)
    {
        if (msg.sender != curator) revert INetVault.NotCurator();
        RebalanceArgs memory args = RebalanceArgs(newTickLower, newTickUpper, swapParams);
        cost = abi.decode(poolManager.unlock(abi.encode(Action.Rebalance, args)), (uint256));
    }

    /// @notice Pool manager only: sync the indices, then run the action encoded by the entry point.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert INetVault.NotPoolManager();
        Action action = abi.decode(data[:32], (Action));
        bytes calldata args = data[32:];
        _syncIndices();
        if (action == Action.Deposit) return abi.encode(_deposit(abi.decode(args, (DepositArgs))));
        if (action == Action.Withdraw) return abi.encode(_withdraw(abi.decode(args, (ExitArgs))));
        if (action == Action.EmergencyWithdraw) return abi.encode(_emergencyWithdraw(abi.decode(args, (ExitArgs))));
        return abi.encode(_rebalance(abi.decode(args, (RebalanceArgs))));
    }

    /// @inheritdoc INetVaultCore
    function positionKey() public view returns (bytes32) {
        return Position.calculatePositionKey(address(this), tickLower, tickUpper, 0);
    }

    /// @inheritdoc INetVaultCore
    function liquidity() public view returns (uint128) {
        return poolManager.getPositionLiquidity(poolId, positionKey());
    }

    /// @inheritdoc INetVaultCore
    function totalValueAtHat() external view returns (Token1) {
        return VaultMath.vaultValueDown(_holdings(), _sqrtPriceHat());
    }

    function _deposit(DepositArgs memory args) internal returns (uint256) {
        SqrtPriceX96 sqrtPriceHat = _sqrtPriceHat();
        VaultMath.requireWithinDrift(_sqrtPriceLive(), sqrtPriceHat, maxDriftBps);
        Token1 vaultValueBefore = VaultMath.vaultValueDown(_holdings(), sqrtPriceHat);
        TokenAmounts memory paidIn = _addLiquidity(args.lp, TokenAmounts(args.amount0Max, args.amount1Max));
        Token1 depositValue = VaultMath.amountsValueDown(paidIn, sqrtPriceHat);
        Shares minted = VaultMath.sharesForDepositDown(depositValue, vaultValueBefore, Shares.wrap(totalSupply));
        _requireMintable(minted, args.minShares);
        _mint(args.lp, minted.raw());
        _bookDeposit(args.lp, paidIn, sqrtPriceHat, minted);
        return minted.raw();
    }

    function _withdraw(ExitArgs memory args) internal returns (TokenAmounts memory) {
        Shares sharesBefore = _requireRedeemable(args.lp, args.shares);
        SqrtPriceX96 sqrtPriceHat = _sqrtPriceHat();
        Valuation memory atHat = _valuationAt(sqrtPriceHat);
        VaultMath.requireWithinDrift(_sqrtPriceLive(), sqrtPriceHat, maxDriftBps);
        ExitQuote memory charged = accountant.onWithdraw(args.lp, Shares.wrap(args.shares), sharesBefore, atHat);
        return _settleExit(args, sqrtPriceHat, charged);
    }

    function _emergencyWithdraw(ExitArgs memory args) internal returns (TokenAmounts memory) {
        Shares sharesBefore = _requireRedeemable(args.lp, args.shares);
        SqrtPriceX96 sqrtPriceHat = _sqrtPriceHat();
        Valuation memory atHat = _valuationAt(sqrtPriceHat);
        Valuation memory atLive = _valuationAt(_sqrtPriceLive());
        ExitQuote memory charged =
            accountant.onEmergencyWithdraw(args.lp, Shares.wrap(args.shares), sharesBefore, atHat, atLive);
        return _settleExit(args, sqrtPriceHat, charged);
    }

    function _rebalance(RebalanceArgs memory args) internal returns (uint256) {
        Token1 vaultValueBefore = VaultMath.vaultValueDown(_holdings(), _sqrtPriceHat());
        _removeAllLiquidity();
        Token1 swapCost = args.swapParams.amountSpecified == 0 ? Token1.wrap(0) : _swapIdle(args.swapParams);
        VaultMath.requireRebalanceCostWithinCap(swapCost, vaultValueBefore, maxRebalanceCostBps);
        tickLower = args.newTickLower;
        tickUpper = args.newTickUpper;
        _reinvestIdle();
        _chargeRebalanceCost(swapCost);
        emit INetVault.Rebalanced(args.newTickLower, args.newTickUpper, swapCost.raw());
        return swapCost.raw();
    }

    function _syncIndices() internal {
        uint128 positionLiquidity = liquidity();
        if (positionLiquidity == 0) return;
        (BalanceDelta collected,) = _modifyLiquidity(0);
        TokenAmounts memory fees = _takeToIdle(collected);
        Token1 collectedFees = VaultMath.amountsValueDown(fees, _sqrtPriceHat());
        (uint256 lvrInsideNowX128, uint64 secondsInsideNow) = hook.lvrGrowthInside(poolId, tickLower, tickUpper);
        GrowthX128 lvrInsideNow = GrowthX128.wrap(lvrInsideNowX128);
        VaultIndices memory updated = indices;
        VaultIdx.accrue(
            updated,
            collectedFees,
            lvrInsideNow - lvrInsideSnapshot,
            VaultMath.secondsInsideGrowth(secondsInsideNow, secondsInsideSnapshot),
            positionLiquidity,
            Shares.wrap(totalSupply)
        );
        indices = updated;
        lvrInsideSnapshot = lvrInsideNow;
        secondsInsideSnapshot = secondsInsideNow;
    }

    function _snapshotRange() internal {
        (uint256 lvrInsideNowX128, uint64 secondsInsideNow) = hook.lvrGrowthInside(poolId, tickLower, tickUpper);
        lvrInsideSnapshot = GrowthX128.wrap(lvrInsideNowX128);
        secondsInsideSnapshot = secondsInsideNow;
    }

    function _bookDeposit(address lp, TokenAmounts memory paidIn, SqrtPriceX96 sqrtPriceHat, Shares minted) internal {
        Shares sharesBefore = Shares.wrap(balanceOf[lp]) - minted;
        uint128 benchmarkLiquidity =
            accountant.onDeposit(lp, paidIn.amount0, paidIn.amount1, sqrtPriceHat, sharesBefore);
        emit INetVault.Deposited(lp, paidIn.amount0, paidIn.amount1, minted.raw(), benchmarkLiquidity);
    }

    function _requireMintable(Shares minted, uint256 minShares) internal pure {
        if (minted.isZero()) revert INetVault.ZeroShares();
        if (minted.raw() < minShares) revert INetVault.Slippage();
    }

    function _requireRedeemable(address lp, uint256 shares) internal view returns (Shares sharesBefore) {
        sharesBefore = Shares.wrap(balanceOf[lp]);
        if (shares == 0 || shares > sharesBefore.raw()) revert INetVault.InsufficientShares();
    }

    function _valuationAt(SqrtPriceX96 sqrtPrice) internal view returns (Valuation memory) {
        return Valuation(sqrtPrice, VaultMath.vaultValueDown(_holdings(), sqrtPrice));
    }

    function _settleExit(ExitArgs memory args, SqrtPriceX96 sqrtPriceHat, ExitQuote memory charged)
        internal
        returns (TokenAmounts memory paidOut)
    {
        TokenAmounts memory redeemed = _redeem(Shares.wrap(args.shares));
        _burn(args.lp, args.shares);
        TokenAmounts memory fee = VaultMath.feeInTokensDown(charged.fee, redeemed, sqrtPriceHat);
        _send(curator, fee);
        paidOut = TokenAmounts(redeemed.amount0 - fee.amount0, redeemed.amount1 - fee.amount1);
        _send(args.to, paidOut);
        emit INetVault.ExitFee(args.lp, fee.amount0, fee.amount1, charged.excessOverHurdle, charged.pnlVsHodl);
        emit INetVault.Withdrawn(args.lp, args.shares, paidOut.amount0, paidOut.amount1);
    }

    function _redeem(Shares redeemedShares) internal returns (TokenAmounts memory redeemed) {
        VaultHoldings memory part =
            VaultMath.redeemedHoldingsDown(_holdings(), redeemedShares, Shares.wrap(totalSupply));
        redeemed = part.idle;
        if (part.liquidity > 0) {
            (BalanceDelta removed,) = _modifyLiquidity(-_toLiquidityDelta(part.liquidity));
            TokenAmounts memory taken = _takeToIdle(removed);
            redeemed.amount0 += taken.amount0;
            redeemed.amount1 += taken.amount1;
        }
        idleToken0 -= redeemed.amount0;
        idleToken1 -= redeemed.amount1;
    }

    function _swapIdle(SwapParams memory swapParams) internal returns (Token1 cost) {
        BalanceDelta swapDelta = poolManager.swap(_poolKey(), swapParams, "");
        cost = VaultMath.swapCostAtHatUp(swapDelta, _sqrtPriceHat());
        _payFromIdle(VaultMath.amountsOwedByVault(swapDelta));
        _takeToIdle(swapDelta);
    }

    function _chargeRebalanceCost(Token1 cost) internal {
        if (cost.isZero()) return;
        indices.rebalanceCostPerShare =
            indices.rebalanceCostPerShare + VaultIdx.rebalanceCostPerShareUp(cost, Shares.wrap(totalSupply));
    }

    function _addLiquidity(address payer, TokenAmounts memory amountsMax)
        internal
        returns (TokenAmounts memory paidIn)
    {
        bool wasEmpty = liquidity() == 0;
        uint128 added = _liquidityForAmounts(amountsMax);
        if (added == 0) revert INetVault.ZeroLiquidity();
        (BalanceDelta callerDelta, BalanceDelta feesAccrued) = _modifyLiquidity(_toLiquidityDelta(added));
        if (!hook.registered(poolId, positionKey())) revert INetVault.NotRegistered();
        if (wasEmpty) _snapshotRange();
        paidIn = VaultMath.amountsPaidIn(callerDelta, feesAccrued);
        if (payer == address(this)) {
            _payFromIdle(paidIn);
        } else {
            _pay(currency0, payer, paidIn.amount0);
            _pay(currency1, payer, paidIn.amount1);
        }
        _takeToIdle(feesAccrued);
    }

    function _reinvestIdle() internal {
        if (idleToken0 > 0 || idleToken1 > 0) _addLiquidity(address(this), TokenAmounts(idleToken0, idleToken1));
    }

    function _removeAllLiquidity() internal {
        uint128 positionLiquidity = liquidity();
        if (positionLiquidity == 0) return;
        (BalanceDelta removed,) = _modifyLiquidity(-_toLiquidityDelta(positionLiquidity));
        _takeToIdle(removed);
    }

    function _liquidityForAmounts(TokenAmounts memory amounts) internal view returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmounts(
            _sqrtPriceLive().raw(),
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            amounts.amount0,
            amounts.amount1
        );
    }

    function _modifyLiquidity(int256 liquidityDelta)
        internal
        returns (BalanceDelta callerDelta, BalanceDelta feesAccrued)
    {
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: liquidityDelta, salt: 0
        });
        (callerDelta, feesAccrued) = poolManager.modifyLiquidity(_poolKey(), params, METER_ONLY_REGISTRATION);
    }

    function _toLiquidityDelta(uint128 amount) internal pure returns (int256) {
        return int256(uint256(amount));
    }

    function _takeToIdle(BalanceDelta delta) internal returns (TokenAmounts memory taken) {
        taken = VaultMath.amountsOwedToVault(delta);
        if (taken.amount0 > 0) {
            poolManager.take(currency0, address(this), taken.amount0);
            idleToken0 += taken.amount0;
        }
        if (taken.amount1 > 0) {
            poolManager.take(currency1, address(this), taken.amount1);
            idleToken1 += taken.amount1;
        }
    }

    function _payFromIdle(TokenAmounts memory amounts) internal {
        idleToken0 -= amounts.amount0;
        idleToken1 -= amounts.amount1;
        _pay(currency0, address(this), amounts.amount0);
        _pay(currency1, address(this), amounts.amount1);
    }

    function _pay(Currency currency, address payer, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.sync(currency);
        ERC20 token = ERC20(Currency.unwrap(currency));
        if (payer == address(this)) token.safeTransfer(address(poolManager), amount);
        else token.safeTransferFrom(payer, address(poolManager), amount);
        poolManager.settle();
    }

    function _send(address to, TokenAmounts memory amounts) internal {
        if (amounts.amount0 > 0) ERC20(Currency.unwrap(currency0)).safeTransfer(to, amounts.amount0);
        if (amounts.amount1 > 0) ERC20(Currency.unwrap(currency1)).safeTransfer(to, amounts.amount1);
    }

    function _holdings() internal view returns (VaultHoldings memory) {
        return VaultHoldings(tickLower, tickUpper, liquidity(), TokenAmounts(idleToken0, idleToken1));
    }

    function _sqrtPriceHat() internal view returns (SqrtPriceX96) {
        (uint160 lastMeanSqrtPriceX96,) = hook.closeState(poolId);
        return SqrtPriceX96.wrap(lastMeanSqrtPriceX96);
    }

    function _sqrtPriceLive() internal view returns (SqrtPriceX96) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        return SqrtPriceX96.wrap(sqrtPriceX96);
    }

    function _poolKey() internal view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, lpFee, tickSpacing, IHooks(address(hook)));
    }
}
