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
        Shares minShares;
    }

    struct ExitArgs {
        address lp;
        Shares shares;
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
    uint64 public secondsInsideSnapshot;
    /// @inheritdoc INetVaultCore
    uint256 public idleToken0;
    /// @inheritdoc INetVaultCore
    uint256 public idleToken1;
    /// @inheritdoc INetVaultCore
    VaultIndices public indices;
    /// @inheritdoc INetVaultCore
    GrowthX128 public lvrInsideSnapshot;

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
        DepositArgs memory args = DepositArgs(msg.sender, amount0Max, amount1Max, Shares.wrap(minShares));
        shares = abi.decode(poolManager.unlock(abi.encode(Action.Deposit, args)), (uint256));
    }

    /// @inheritdoc INetVaultCore
    function withdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        return _unlockExit(Action.Withdraw, ExitArgs(msg.sender, Shares.wrap(shares), to));
    }

    /// @inheritdoc INetVaultCore
    function emergencyWithdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        return _unlockExit(Action.EmergencyWithdraw, ExitArgs(msg.sender, Shares.wrap(shares), to));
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
        uint128 positionLiquidity = liquidity();
        SqrtPriceX96 sqrtPriceHat = _syncIndices(positionLiquidity);
        VaultHoldings memory holdings = _holdings(positionLiquidity);
        if (action == Action.Deposit) {
            return abi.encode(_deposit(abi.decode(args, (DepositArgs)), holdings, sqrtPriceHat));
        }
        if (action == Action.Rebalance) {
            return abi.encode(_rebalance(abi.decode(args, (RebalanceArgs)), holdings, sqrtPriceHat));
        }
        ExitArgs memory exitArgs = abi.decode(args, (ExitArgs));
        if (action == Action.Withdraw) return abi.encode(_withdraw(exitArgs, holdings, sqrtPriceHat));
        return abi.encode(_emergencyWithdraw(exitArgs, holdings, sqrtPriceHat));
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
        return VaultMath.vaultValueDown(_holdings(liquidity()), _sqrtPriceHat());
    }

    function _unlockExit(Action action, ExitArgs memory args) internal returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = abi.decode(poolManager.unlock(abi.encode(action, args)), (uint256, uint256));
    }

    function _deposit(DepositArgs memory args, VaultHoldings memory holdings, SqrtPriceX96 sqrtPriceHat)
        internal
        returns (Shares minted)
    {
        SqrtPriceX96 sqrtPriceLive = _sqrtPriceLive();
        VaultMath.requireWithinDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps);
        Token1 vaultValueBefore = VaultMath.vaultValueDown(holdings, sqrtPriceHat);
        TokenAmounts memory amountsMax = TokenAmounts(args.amount0Max, args.amount1Max);
        TokenAmounts memory paidIn = _addLiquidity(args.lp, amountsMax, sqrtPriceLive);
        if (holdings.liquidity == 0) _snapshotRange();
        Token1 depositValue = VaultMath.amountsValueDown(paidIn, sqrtPriceHat);
        minted = VaultMath.sharesForDepositDown(depositValue, vaultValueBefore, Shares.wrap(totalSupply));
        _requireMintable(minted, args.minShares);
        _mint(args.lp, minted.raw());
        _bookDeposit(args.lp, paidIn, sqrtPriceHat, minted);
    }

    function _withdraw(ExitArgs memory args, VaultHoldings memory holdings, SqrtPriceX96 sqrtPriceHat)
        internal
        returns (TokenAmounts memory)
    {
        Shares sharesBefore = _requireRedeemable(args.lp, args.shares);
        Valuation memory atHat = _valuationAt(holdings, sqrtPriceHat);
        VaultMath.requireWithinDrift(_sqrtPriceLive(), sqrtPriceHat, maxDriftBps);
        ExitQuote memory charged = accountant.onWithdraw(args.lp, args.shares, sharesBefore, atHat);
        return _settleExit(args, holdings, sqrtPriceHat, charged);
    }

    function _emergencyWithdraw(ExitArgs memory args, VaultHoldings memory holdings, SqrtPriceX96 sqrtPriceHat)
        internal
        returns (TokenAmounts memory)
    {
        Shares sharesBefore = _requireRedeemable(args.lp, args.shares);
        Valuation memory atHat = _valuationAt(holdings, sqrtPriceHat);
        Valuation memory atLive = _valuationAt(holdings, _sqrtPriceLive());
        ExitQuote memory charged = accountant.onEmergencyWithdraw(args.lp, args.shares, sharesBefore, atHat, atLive);
        return _settleExit(args, holdings, sqrtPriceHat, charged);
    }

    function _rebalance(RebalanceArgs memory args, VaultHoldings memory holdings, SqrtPriceX96 sqrtPriceHat)
        internal
        returns (Token1 swapCost)
    {
        Token1 vaultValueBefore = VaultMath.vaultValueDown(holdings, sqrtPriceHat);
        _removeAllLiquidity(holdings.liquidity);
        if (args.swapParams.amountSpecified != 0) swapCost = _swapIdle(args.swapParams, sqrtPriceHat);
        VaultMath.requireRebalanceCostWithinCap(swapCost, vaultValueBefore, maxRebalanceCostBps);
        tickLower = args.newTickLower;
        tickUpper = args.newTickUpper;
        _reinvestIdle();
        _chargeRebalanceCost(swapCost);
        emit INetVault.Rebalanced(args.newTickLower, args.newTickUpper, swapCost.raw());
    }

    function _syncIndices(uint128 positionLiquidity) internal returns (SqrtPriceX96 sqrtPriceHat) {
        if (positionLiquidity == 0) return _sqrtPriceHat();
        (BalanceDelta collected,) = _modifyLiquidity(0);
        TokenAmounts memory fees = _takeToIdle(collected);
        sqrtPriceHat = _sqrtPriceHat();
        Token1 collectedFees = VaultMath.amountsValueDown(fees, sqrtPriceHat);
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

    function _requireMintable(Shares minted, Shares minShares) internal pure {
        if (minted.isZero()) revert INetVault.ZeroShares();
        if (minted < minShares) revert INetVault.Slippage();
    }

    function _requireRedeemable(address lp, Shares shares) internal view returns (Shares sharesBefore) {
        sharesBefore = Shares.wrap(balanceOf[lp]);
        if (shares.isZero() || shares > sharesBefore) revert INetVault.InsufficientShares();
    }

    function _valuationAt(VaultHoldings memory holdings, SqrtPriceX96 sqrtPrice)
        internal
        pure
        returns (Valuation memory)
    {
        return Valuation(sqrtPrice, VaultMath.vaultValueDown(holdings, sqrtPrice));
    }

    function _settleExit(
        ExitArgs memory args,
        VaultHoldings memory holdings,
        SqrtPriceX96 sqrtPriceHat,
        ExitQuote memory charged
    ) internal returns (TokenAmounts memory paidOut) {
        TokenAmounts memory redeemed = _redeem(holdings, args.shares);
        _burn(args.lp, args.shares.raw());
        TokenAmounts memory fee = VaultMath.feeInTokensDown(charged.fee, redeemed, sqrtPriceHat);
        _send(curator, fee);
        paidOut = TokenAmounts(redeemed.amount0 - fee.amount0, redeemed.amount1 - fee.amount1);
        _send(args.to, paidOut);
        emit INetVault.ExitFee(args.lp, fee.amount0, fee.amount1, charged.excessOverHurdle, charged.pnlVsHodl);
        emit INetVault.Withdrawn(args.lp, args.shares.raw(), paidOut.amount0, paidOut.amount1);
    }

    function _redeem(VaultHoldings memory holdings, Shares redeemedShares)
        internal
        returns (TokenAmounts memory redeemed)
    {
        uint128 redeemedLiquidity;
        (redeemedLiquidity, redeemed) =
            VaultMath.redeemedHoldingsDown(holdings, redeemedShares, Shares.wrap(totalSupply));
        if (redeemedLiquidity > 0) {
            TokenAmounts memory taken = _removeLiquidity(redeemedLiquidity);
            redeemed.amount0 += taken.amount0;
            redeemed.amount1 += taken.amount1;
        }
        idleToken0 -= redeemed.amount0;
        idleToken1 -= redeemed.amount1;
    }

    function _swapIdle(SwapParams memory swapParams, SqrtPriceX96 sqrtPriceHat) internal returns (Token1 cost) {
        BalanceDelta swapDelta = poolManager.swap(_poolKey(), swapParams, "");
        cost = VaultMath.swapCostAtHatUp(swapDelta, sqrtPriceHat);
        _payFromIdle(VaultMath.amountsOwedByVault(swapDelta));
        _takeToIdle(swapDelta);
    }

    function _chargeRebalanceCost(Token1 cost) internal {
        if (cost.isZero()) return;
        indices.rebalanceCostPerShare =
            indices.rebalanceCostPerShare + VaultIdx.rebalanceCostPerShareUp(cost, Shares.wrap(totalSupply));
    }

    function _addLiquidity(address payer, TokenAmounts memory amountsMax, SqrtPriceX96 sqrtPriceLive)
        internal
        returns (TokenAmounts memory paidIn)
    {
        uint128 added = _liquidityForAmounts(amountsMax, sqrtPriceLive);
        if (added == 0) revert INetVault.ZeroLiquidity();
        (BalanceDelta callerDelta, BalanceDelta feesAccrued) = _modifyLiquidity(_toLiquidityDelta(added));
        if (!hook.registered(poolId, positionKey())) revert INetVault.NotRegistered();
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
        TokenAmounts memory idle = TokenAmounts(idleToken0, idleToken1);
        if (idle.amount0 == 0 && idle.amount1 == 0) return;
        _addLiquidity(address(this), idle, _sqrtPriceLive());
        _snapshotRange();
    }

    function _removeAllLiquidity(uint128 positionLiquidity) internal {
        if (positionLiquidity > 0) _removeLiquidity(positionLiquidity);
    }

    function _removeLiquidity(uint128 liquidityRemoved) internal returns (TokenAmounts memory taken) {
        (BalanceDelta callerDelta,) = _modifyLiquidity(-_toLiquidityDelta(liquidityRemoved));
        taken = _takeToIdle(callerDelta);
    }

    function _liquidityForAmounts(TokenAmounts memory amounts, SqrtPriceX96 sqrtPriceLive)
        internal
        view
        returns (uint128)
    {
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceLive.raw(),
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

    function _holdings(uint128 positionLiquidity) internal view returns (VaultHoldings memory) {
        return VaultHoldings(tickLower, tickUpper, positionLiquidity, TokenAmounts(idleToken0, idleToken1));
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
