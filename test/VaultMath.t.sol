// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta, toBalanceDelta} from "v4-core/src/types/BalanceDelta.sol";

import {INetVault} from "../src/interfaces/INetVault.sol";
import {NetMath} from "../src/libraries/NetMath.sol";
import {Token1, SqrtPriceX96, Shares} from "../src/types/Units.sol";
import {VaultMath, VaultHoldings, TokenAmounts} from "../src/vault/VaultMath.sol";

contract VaultMathTest is Test {
    uint160 constant SQRT_PRICE_ONE = uint160(1 << 96);
    uint160 constant SQRT_PRICE_HAT_EXACT = 1e28;

    function requireWithinDrift(uint160 sqrtPriceLive, uint160 sqrtPriceHat, uint16 maxDriftBps) external pure {
        VaultMath.requireWithinDrift(SqrtPriceX96.wrap(sqrtPriceLive), SqrtPriceX96.wrap(sqrtPriceHat), maxDriftBps);
    }

    function oldRequireNoDrift(uint160 sqrtPriceLive, uint160 sqrtPriceHat, uint16 maxDriftBps) external pure {
        _oldRequireNoDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps);
    }

    function requireRebalanceCostWithinCap(uint256 cost, uint256 vaultValueBefore, uint16 maxRebalanceCostBps)
        external
        pure
    {
        VaultMath.requireRebalanceCostWithinCap(Token1.wrap(cost), Token1.wrap(vaultValueBefore), maxRebalanceCostBps);
    }

    function oldRebalanceCostCheck(uint256 cost, uint256 vaultValueBefore, uint16 maxRebalanceCostBps) external pure {
        _oldRebalanceCostCheck(cost, vaultValueBefore, maxRebalanceCostBps);
    }

    function amountsValueDown(uint256 amount0, uint256 amount1, uint160 sqrtPrice) external pure returns (uint256) {
        return VaultMath.amountsValueDown(TokenAmounts(amount0, amount1), SqrtPriceX96.wrap(sqrtPrice)).raw();
    }

    function oldDepositValue(uint256 amount0, uint256 amount1, uint160 sqrtPrice) external pure returns (uint256) {
        return _oldDepositValue(amount0, amount1, sqrtPrice);
    }

    function vaultValueDown(VaultHoldings memory holdings, uint160 sqrtPrice) external pure returns (uint256) {
        return VaultMath.vaultValueDown(holdings, SqrtPriceX96.wrap(sqrtPrice)).raw();
    }

    function oldVaultValue(VaultHoldings memory holdings, uint160 sqrtPrice) external pure returns (uint256) {
        return _oldVaultValue(
            holdings.liquidity,
            holdings.tickLower,
            holdings.tickUpper,
            holdings.idle.amount0,
            holdings.idle.amount1,
            sqrtPrice
        );
    }

    function sharesForDepositDown(uint256 depositValue, uint256 vaultValueBefore, uint256 totalSupply)
        external
        pure
        returns (uint256)
    {
        return VaultMath.sharesForDepositDown(
                Token1.wrap(depositValue), Token1.wrap(vaultValueBefore), Shares.wrap(totalSupply)
            )
            .raw();
    }

    function oldDepositShares(uint256 depositValue, uint256 vaultValueBefore, uint256 totalSupply)
        external
        pure
        returns (uint256)
    {
        return _oldDepositShares(depositValue, vaultValueBefore, totalSupply);
    }

    function redeemedHoldingsDown(VaultHoldings memory holdings, uint256 redeemed, uint256 totalSupply)
        external
        pure
        returns (VaultHoldings memory)
    {
        return VaultMath.redeemedHoldingsDown(holdings, Shares.wrap(redeemed), Shares.wrap(totalSupply));
    }

    function oldRedeem(VaultHoldings memory holdings, uint256 redeemed, uint256 totalSupply)
        external
        pure
        returns (VaultHoldings memory part)
    {
        part.tickLower = holdings.tickLower;
        part.tickUpper = holdings.tickUpper;
        (part.liquidity, part.idle.amount0, part.idle.amount1) =
            _oldRedeem(holdings.liquidity, holdings.idle.amount0, holdings.idle.amount1, redeemed, totalSupply);
    }

    function feeInTokensDown(uint256 fee, uint256 redeemed0, uint256 redeemed1, uint160 sqrtPriceHat)
        external
        pure
        returns (TokenAmounts memory)
    {
        return VaultMath.feeInTokensDown(
            Token1.wrap(fee), TokenAmounts(redeemed0, redeemed1), SqrtPriceX96.wrap(sqrtPriceHat)
        );
    }

    function oldSplitFee(uint256 fee, uint256 redeemed0, uint256 redeemed1, uint160 sqrtPriceHat)
        external
        pure
        returns (TokenAmounts memory feeAmounts)
    {
        (feeAmounts.amount0, feeAmounts.amount1) = _oldSplitFee(fee, redeemed0, redeemed1, sqrtPriceHat);
    }

    function swapCostAtHatUp(int128 delta0, int128 delta1, uint160 sqrtPriceHat) external pure returns (uint256) {
        return VaultMath.swapCostAtHatUp(toBalanceDelta(delta0, delta1), SqrtPriceX96.wrap(sqrtPriceHat)).raw();
    }

    function oldSwapCost(int128 delta0, int128 delta1, uint160 sqrtPriceHat) external pure returns (uint256) {
        return _oldSwapCost(toBalanceDelta(delta0, delta1), sqrtPriceHat);
    }

    function amountsPaidIn(int128 caller0, int128 caller1, int128 fees0, int128 fees1)
        external
        pure
        returns (TokenAmounts memory)
    {
        return VaultMath.amountsPaidIn(toBalanceDelta(caller0, caller1), toBalanceDelta(fees0, fees1));
    }

    function oldPaidIn(int128 caller0, int128 caller1, int128 fees0, int128 fees1)
        external
        pure
        returns (TokenAmounts memory paidIn)
    {
        (paidIn.amount0, paidIn.amount1) = _oldPaidIn(toBalanceDelta(caller0, caller1), toBalanceDelta(fees0, fees1));
    }

    function testFuzz_requireWithinDrift_matchesOld(uint160 sqrtPriceLive, uint160 sqrtPriceHat, uint16 maxDriftBps)
        public
    {
        _assertSameOutcome(
            abi.encodeCall(this.requireWithinDrift, (sqrtPriceLive, sqrtPriceHat, maxDriftBps)),
            abi.encodeCall(this.oldRequireNoDrift, (sqrtPriceLive, sqrtPriceHat, maxDriftBps))
        );
    }

    function testFuzz_requireWithinDrift_matchesOldNearHat(
        uint160 sqrtPriceHat,
        uint256 gap,
        bool liveAboveHat,
        uint16 maxDriftBps
    ) public {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE / 2));
        gap = bound(gap, 0, sqrtPriceHat / 10);
        uint160 sqrtPriceLive = liveAboveHat ? uint160(sqrtPriceHat + gap) : uint160(sqrtPriceHat - gap);
        maxDriftBps = uint16(bound(maxDriftBps, 0, 1_000));
        _assertSameOutcome(
            abi.encodeCall(this.requireWithinDrift, (sqrtPriceLive, sqrtPriceHat, maxDriftBps)),
            abi.encodeCall(this.oldRequireNoDrift, (sqrtPriceLive, sqrtPriceHat, maxDriftBps))
        );
    }

    function test_requireWithinDrift_liveAboveHat_exactlyAtCapPasses_oneAboveReverts() public {
        uint160 sqrtPriceLive = SQRT_PRICE_HAT_EXACT + 999950004999375087486877;
        uint256 driftTimesHatUp = FullMath.mulDivRoundingUp(
            sqrtPriceLive - SQRT_PRICE_HAT_EXACT, uint256(sqrtPriceLive) + SQRT_PRICE_HAT_EXACT, SQRT_PRICE_HAT_EXACT
        );
        assertEq(driftTimesHatUp * 10_000, 2 * uint256(SQRT_PRICE_HAT_EXACT), "case sits exactly on the cap");

        this.requireWithinDrift(sqrtPriceLive, SQRT_PRICE_HAT_EXACT, 2);
        vm.expectRevert(INetVault.Drift.selector);
        this.requireWithinDrift(sqrtPriceLive + 1, SQRT_PRICE_HAT_EXACT, 2);
    }

    function test_requireWithinDrift_liveBelowHat_exactlyAtCapPasses_oneBelowReverts() public {
        uint160 sqrtPriceLive = SQRT_PRICE_HAT_EXACT - 500012500625039065234580;
        uint256 driftTimesHatUp = FullMath.mulDivRoundingUp(
            SQRT_PRICE_HAT_EXACT - sqrtPriceLive, uint256(sqrtPriceLive) + SQRT_PRICE_HAT_EXACT, SQRT_PRICE_HAT_EXACT
        );
        assertEq(driftTimesHatUp * 10_000, uint256(SQRT_PRICE_HAT_EXACT), "case sits exactly on the cap");

        this.requireWithinDrift(sqrtPriceLive, SQRT_PRICE_HAT_EXACT, 1);
        vm.expectRevert(INetVault.Drift.selector);
        this.requireWithinDrift(sqrtPriceLive - 1, SQRT_PRICE_HAT_EXACT, 1);
    }

    function test_requireWithinDrift_capZero_onlyEqualPricesPass() public {
        this.requireWithinDrift(SQRT_PRICE_ONE, SQRT_PRICE_ONE, 0);
        vm.expectRevert(INetVault.Drift.selector);
        this.requireWithinDrift(SQRT_PRICE_ONE + 1, SQRT_PRICE_ONE, 0);
        vm.expectRevert(INetVault.Drift.selector);
        this.requireWithinDrift(SQRT_PRICE_ONE - 1, SQRT_PRICE_ONE, 0);
    }

    function test_requireWithinDrift_gapAboveHat_revertsWhateverTheCap() public {
        uint160 sqrtPriceHat = SQRT_PRICE_ONE;
        this.requireWithinDrift(2 * sqrtPriceHat, sqrtPriceHat, type(uint16).max);
        vm.expectRevert(INetVault.Drift.selector);
        this.requireWithinDrift(2 * sqrtPriceHat + 1, sqrtPriceHat, type(uint16).max);
    }

    function testFuzz_requireWithinDrift_tighterCapNeverPassesMore(
        uint160 sqrtPriceLive,
        uint160 sqrtPriceHat,
        uint16 maxDriftBps
    ) public view {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        maxDriftBps = uint16(bound(maxDriftBps, 1, 1_000));
        if (!_passesDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps - 1)) return;
        assertTrue(_passesDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps));
    }

    function testFuzz_requireRebalanceCostWithinCap_matchesOld(
        uint256 cost,
        uint256 vaultValueBefore,
        uint16 maxRebalanceCostBps
    ) public {
        _assertSameOutcome(
            abi.encodeCall(this.requireRebalanceCostWithinCap, (cost, vaultValueBefore, maxRebalanceCostBps)),
            abi.encodeCall(this.oldRebalanceCostCheck, (cost, vaultValueBefore, maxRebalanceCostBps))
        );
    }

    function testFuzz_requireRebalanceCostWithinCap_matchesOldInRange(
        uint128 cost,
        uint128 vaultValueBefore,
        uint16 maxRebalanceCostBps
    ) public {
        maxRebalanceCostBps = uint16(bound(maxRebalanceCostBps, 0, 1_000));
        _assertSameOutcome(
            abi.encodeCall(this.requireRebalanceCostWithinCap, (cost, vaultValueBefore, maxRebalanceCostBps)),
            abi.encodeCall(this.oldRebalanceCostCheck, (cost, vaultValueBefore, maxRebalanceCostBps))
        );
    }

    function test_requireRebalanceCostWithinCap_costAtCapPasses_oneAboveReverts() public {
        uint256 vaultValueBefore = 1_000_000;
        this.requireRebalanceCostWithinCap(1_000, vaultValueBefore, 10);
        vm.expectRevert(abi.encodeWithSelector(INetVault.RebalanceCostTooHigh.selector, 1_001, vaultValueBefore));
        this.requireRebalanceCostWithinCap(1_001, vaultValueBefore, 10);
    }

    function test_requireRebalanceCostWithinCap_capZero_allowsOnlyZeroCost() public {
        this.requireRebalanceCostWithinCap(0, 1e18, 0);
        this.requireRebalanceCostWithinCap(0, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(INetVault.RebalanceCostTooHigh.selector, 1, 1e18));
        this.requireRebalanceCostWithinCap(1, 1e18, 0);
    }

    function testFuzz_amountsValueDown_matchesOld(uint128 amount0, uint128 amount1, uint160 sqrtPrice) public {
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        _assertSameOutcome(
            abi.encodeCall(this.amountsValueDown, (amount0, amount1, sqrtPrice)),
            abi.encodeCall(this.oldDepositValue, (amount0, amount1, sqrtPrice))
        );
    }

    function testFuzz_amountsValueDown_matchesOldSyncFeeValuation(uint128 fees0, uint128 fees1, uint160 sqrtPrice)
        public
        pure
    {
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        int128 delta0 = int128(uint128(bound(fees0, 0, uint128(type(int128).max))));
        int128 delta1 = int128(uint128(bound(fees1, 0, uint128(type(int128).max))));
        BalanceDelta pokeDelta = toBalanceDelta(delta0, delta1);
        uint256 typed =
            VaultMath.amountsValueDown(VaultMath.amountsOwedToVault(pokeDelta), SqrtPriceX96.wrap(sqrtPrice)).raw();
        assertEq(typed, _oldSyncFeeValue(pokeDelta, sqrtPrice));
    }

    function testFuzz_amountsValueDown_unbounded_matchesOld(uint256 amount0, uint256 amount1, uint160 sqrtPrice)
        public
    {
        _assertSameOutcome(
            abi.encodeCall(this.amountsValueDown, (amount0, amount1, sqrtPrice)),
            abi.encodeCall(this.oldDepositValue, (amount0, amount1, sqrtPrice))
        );
    }

    function testFuzz_amountsValueDown_roundsToken0Down(uint128 amount0, uint160 sqrtPrice) public pure {
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        uint256 value = VaultMath.amountsValueDown(TokenAmounts(amount0, 0), SqrtPriceX96.wrap(sqrtPrice)).raw();
        assertLe(value, SqrtPriceX96.wrap(sqrtPrice).valueToken0Up(amount0).raw());
        assertEq(value, SqrtPriceX96.wrap(sqrtPrice).valueToken0Down(amount0).raw());
    }

    function testFuzz_vaultValueDown_matchesOld(
        uint128 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 idle0,
        uint128 idle1,
        uint160 sqrtPrice
    ) public {
        VaultHoldings memory holdings = _boundedHoldings(liquidity, tickLower, tickUpper, idle0, idle1);
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        _assertSameOutcome(
            abi.encodeCall(this.vaultValueDown, (holdings, sqrtPrice)),
            abi.encodeCall(this.oldVaultValue, (holdings, sqrtPrice))
        );
    }

    function testFuzz_vaultValueDown_emptyPositionIsIdleValue(uint128 idle0, uint128 idle1, uint160 sqrtPrice)
        public
        pure
    {
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        VaultHoldings memory holdings = VaultHoldings(-600, 600, 0, TokenAmounts(idle0, idle1));
        assertEq(
            VaultMath.vaultValueDown(holdings, SqrtPriceX96.wrap(sqrtPrice)).raw(),
            VaultMath.amountsValueDown(holdings.idle, SqrtPriceX96.wrap(sqrtPrice)).raw()
        );
    }

    function testFuzz_sharesForDepositDown_matchesOld(
        uint256 depositValue,
        uint256 vaultValueBefore,
        uint256 totalSupply
    ) public {
        _assertSameOutcome(
            abi.encodeCall(this.sharesForDepositDown, (depositValue, vaultValueBefore, totalSupply)),
            abi.encodeCall(this.oldDepositShares, (depositValue, vaultValueBefore, totalSupply))
        );
    }

    function testFuzz_sharesForDepositDown_firstDepositMintsItsValue(uint256 depositValue, uint256 vaultValueBefore)
        public
        pure
    {
        assertEq(
            VaultMath.sharesForDepositDown(Token1.wrap(depositValue), Token1.wrap(vaultValueBefore), Shares.wrap(0))
                .raw(),
            depositValue
        );
    }

    function testFuzz_sharesForDepositDown_proRataRoundsDown(
        uint128 depositValue,
        uint128 vaultValueBefore,
        uint128 totalSupply
    ) public pure {
        vaultValueBefore = uint128(bound(vaultValueBefore, 1, type(uint128).max));
        totalSupply = uint128(bound(totalSupply, 1, type(uint128).max));
        uint256 minted = VaultMath.sharesForDepositDown(
                Token1.wrap(depositValue), Token1.wrap(vaultValueBefore), Shares.wrap(totalSupply)
            )
            .raw();
        uint256 exactNumerator = uint256(depositValue) * totalSupply;
        assertLe(minted * vaultValueBefore, exactNumerator, "never more than pro rata");
        assertGt((minted + 1) * vaultValueBefore, exactNumerator, "less than one share below pro rata");
    }

    function test_sharesForDepositDown_supplyWithZeroValueReverts() public {
        vm.expectRevert();
        this.sharesForDepositDown(1e18, 0, 1e18);
    }

    function testFuzz_redeemedHoldingsDown_matchesOld(
        uint128 liquidity,
        uint256 idle0,
        uint256 idle1,
        uint256 redeemed,
        uint256 totalSupply
    ) public {
        VaultHoldings memory holdings = VaultHoldings(-120, 360, liquidity, TokenAmounts(idle0, idle1));
        _assertSameOutcome(
            abi.encodeCall(this.redeemedHoldingsDown, (holdings, redeemed, totalSupply)),
            abi.encodeCall(this.oldRedeem, (holdings, redeemed, totalSupply))
        );
    }

    function testFuzz_redeemedHoldingsDown_isAtMostTheHoldings(
        uint128 liquidity,
        uint256 idle0,
        uint256 idle1,
        uint256 redeemed,
        uint256 totalSupply
    ) public pure {
        totalSupply = bound(totalSupply, 1, type(uint256).max);
        redeemed = bound(redeemed, 0, totalSupply);
        VaultHoldings memory holdings = VaultHoldings(-120, 360, liquidity, TokenAmounts(idle0, idle1));
        VaultHoldings memory part =
            VaultMath.redeemedHoldingsDown(holdings, Shares.wrap(redeemed), Shares.wrap(totalSupply));
        assertEq(part.tickLower, holdings.tickLower, "range copied");
        assertEq(part.tickUpper, holdings.tickUpper, "range copied");
        assertLe(part.liquidity, holdings.liquidity, "liquidity");
        assertLe(part.idle.amount0, holdings.idle.amount0, "idle0");
        assertLe(part.idle.amount1, holdings.idle.amount1, "idle1");
        assertEq(part.liquidity, FullMath.mulDiv(liquidity, redeemed, totalSupply), "liquidity pro rata, down");
    }

    function testFuzz_redeemedHoldingsDown_allSharesTakeEverything(
        uint128 liquidity,
        uint256 idle0,
        uint256 idle1,
        uint256 totalSupply
    ) public pure {
        totalSupply = bound(totalSupply, 1, type(uint256).max);
        VaultHoldings memory holdings = VaultHoldings(-120, 360, liquidity, TokenAmounts(idle0, idle1));
        VaultHoldings memory part =
            VaultMath.redeemedHoldingsDown(holdings, Shares.wrap(totalSupply), Shares.wrap(totalSupply));
        assertEq(part.liquidity, liquidity);
        assertEq(part.idle.amount0, idle0);
        assertEq(part.idle.amount1, idle1);
    }

    function testFuzz_feeInTokensDown_matchesOld(
        uint256 fee,
        uint256 redeemed0,
        uint256 redeemed1,
        uint160 sqrtPriceHat
    ) public {
        _assertSameOutcome(
            abi.encodeCall(this.feeInTokensDown, (fee, redeemed0, redeemed1, sqrtPriceHat)),
            abi.encodeCall(this.oldSplitFee, (fee, redeemed0, redeemed1, sqrtPriceHat))
        );
    }

    function testFuzz_feeInTokensDown_matchesOldInRange(
        uint128 fee,
        uint128 redeemed0,
        uint128 redeemed1,
        uint160 sqrtPriceHat
    ) public {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        _assertSameOutcome(
            abi.encodeCall(this.feeInTokensDown, (fee, redeemed0, redeemed1, sqrtPriceHat)),
            abi.encodeCall(this.oldSplitFee, (fee, redeemed0, redeemed1, sqrtPriceHat))
        );
    }

    function testFuzz_feeInTokensDown_neverExceedsFeeOrAmounts(
        uint128 fee,
        uint128 redeemed0,
        uint128 redeemed1,
        uint160 sqrtPriceHat
    ) public pure {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        SqrtPriceX96 price = SqrtPriceX96.wrap(sqrtPriceHat);
        TokenAmounts memory feeAmounts =
            VaultMath.feeInTokensDown(Token1.wrap(fee), TokenAmounts(redeemed0, redeemed1), price);
        assertLe(feeAmounts.amount0, redeemed0, "fee0 <= redeemed0");
        assertLe(feeAmounts.amount1, redeemed1, "fee1 <= redeemed1");
        assertLe(VaultMath.amountsValueDown(feeAmounts, price).raw(), fee, "fee value <= fee");
    }

    function testFuzz_feeInTokensDown_feeAboveValueTakesEverything(
        uint128 redeemed0,
        uint128 redeemed1,
        uint160 sqrtPriceHat
    ) public pure {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        TokenAmounts memory feeAmounts = VaultMath.feeInTokensDown(
            Token1.wrap(type(uint256).max), TokenAmounts(redeemed0, redeemed1), SqrtPriceX96.wrap(sqrtPriceHat)
        );
        assertEq(feeAmounts.amount0, redeemed0);
        assertEq(feeAmounts.amount1, redeemed1);
    }

    function test_feeInTokensDown_zeroFeeOrNothingRedeemed() public pure {
        SqrtPriceX96 price = SqrtPriceX96.wrap(SQRT_PRICE_ONE);
        TokenAmounts memory noFee = VaultMath.feeInTokensDown(Token1.wrap(0), TokenAmounts(5, 7), price);
        assertEq(noFee.amount0 + noFee.amount1, 0);
        TokenAmounts memory nothingRedeemed = VaultMath.feeInTokensDown(Token1.wrap(9), TokenAmounts(0, 0), price);
        assertEq(nothingRedeemed.amount0 + nothingRedeemed.amount1, 0);
    }

    function test_feeInTokensDown_splitsProRataAtHat() public pure {
        TokenAmounts memory feeAmounts =
            VaultMath.feeInTokensDown(Token1.wrap(30), TokenAmounts(100, 200), SqrtPriceX96.wrap(SQRT_PRICE_ONE));
        assertEq(feeAmounts.amount0, 10);
        assertEq(feeAmounts.amount1, 20);
    }

    function testFuzz_swapCostAtHatUp_matchesOld(int128 delta0, int128 delta1, uint160 sqrtPriceHat) public {
        _assertSameOutcome(
            abi.encodeCall(this.swapCostAtHatUp, (delta0, delta1, sqrtPriceHat)),
            abi.encodeCall(this.oldSwapCost, (delta0, delta1, sqrtPriceHat))
        );
    }

    function testFuzz_swapCostAtHatUp_matchesOldInRange(int128 delta0, int128 delta1, uint160 sqrtPriceHat) public {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        _assertSameOutcome(
            abi.encodeCall(this.swapCostAtHatUp, (delta0, delta1, sqrtPriceHat)),
            abi.encodeCall(this.oldSwapCost, (delta0, delta1, sqrtPriceHat))
        );
    }

    function test_swapCostAtHatUp_signHandling() public pure {
        SqrtPriceX96 price = SqrtPriceX96.wrap(SQRT_PRICE_ONE);
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(-100, 90), price).raw(), 10, "paid token0, received token1");
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(90, -100), price).raw(), 10, "paid token1, received token0");
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(-100, 120), price).raw(), 0, "gain at P-hat costs 0");
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(5, 7), price).raw(), 0, "received both");
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(-5, -7), price).raw(), 12, "paid both");
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(0, 0), price).raw(), 0, "no swap");
    }

    function test_swapCostAtHatUp_int128Extremes() public pure {
        SqrtPriceX96 price = SqrtPriceX96.wrap(SQRT_PRICE_ONE);
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(type(int128).min, 0), price).raw(), uint256(1) << 127, "min");
        assertEq(
            VaultMath.swapCostAtHatUp(toBalanceDelta(type(int128).min, type(int128).max), price).raw(), 1, "min, max"
        );
        assertEq(VaultMath.swapCostAtHatUp(toBalanceDelta(type(int128).max, type(int128).min), price).raw(), 1);
    }

    function testFuzz_swapCostAtHatUp_roundsPaidUpAndReceivedDown(
        uint128 paid0,
        uint128 received1,
        uint160 sqrtPriceHat
    ) public pure {
        sqrtPriceHat = uint160(bound(sqrtPriceHat, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        paid0 = uint128(bound(paid0, 0, uint128(type(int128).max)));
        received1 = uint128(bound(received1, 0, uint128(type(int128).max)));
        SqrtPriceX96 price = SqrtPriceX96.wrap(sqrtPriceHat);
        uint256 paidValueUp = price.valueToken0Up(paid0).raw();
        uint256 expected = paidValueUp > received1 ? paidValueUp - received1 : 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        BalanceDelta swapDelta = toBalanceDelta(-int128(paid0), int128(received1));
        assertEq(VaultMath.swapCostAtHatUp(swapDelta, price).raw(), expected);
    }

    function testFuzz_amountsPaidIn_matchesOld(int128 caller0, int128 caller1, int128 fees0, int128 fees1) public {
        _assertSameOutcome(
            abi.encodeCall(this.amountsPaidIn, (caller0, caller1, fees0, fees1)),
            abi.encodeCall(this.oldPaidIn, (caller0, caller1, fees0, fees1))
        );
    }

    function test_amountsPaidIn_principalNetOfFees() public pure {
        TokenAmounts memory paidIn = VaultMath.amountsPaidIn(toBalanceDelta(-90, -195), toBalanceDelta(10, 5));
        assertEq(paidIn.amount0, 100);
        assertEq(paidIn.amount1, 200);
    }

    function test_amountsPaidIn_int128Min() public pure {
        TokenAmounts memory paidIn =
            VaultMath.amountsPaidIn(toBalanceDelta(type(int128).min, type(int128).min), toBalanceDelta(0, 0));
        assertEq(paidIn.amount0, uint256(1) << 127);
        assertEq(paidIn.amount1, uint256(1) << 127);
    }

    function test_amountsPaidIn_principalOverflowPanics() public {
        vm.expectRevert(stdError.arithmeticError);
        this.amountsPaidIn(type(int128).min, 0, 1, 0);
    }

    function testFuzz_amountsOwedToAndByVault_matchOld(int128 delta0, int128 delta1) public pure {
        BalanceDelta delta = toBalanceDelta(delta0, delta1);
        TokenAmounts memory owedToVault = VaultMath.amountsOwedToVault(delta);
        TokenAmounts memory owedByVault = VaultMath.amountsOwedByVault(delta);
        (uint256 oldTo0, uint256 oldTo1) = _oldTakeToIdleAmounts(delta);
        (uint256 oldBy0, uint256 oldBy1) = _oldSwapPaidAmounts(delta);
        assertEq(owedToVault.amount0, oldTo0, "to vault 0");
        assertEq(owedToVault.amount1, oldTo1, "to vault 1");
        assertEq(owedByVault.amount0, oldBy0, "by vault 0");
        assertEq(owedByVault.amount1, oldBy1, "by vault 1");
        assertTrue(owedToVault.amount0 == 0 || owedByVault.amount0 == 0, "one side per token");
        assertTrue(owedToVault.amount1 == 0 || owedByVault.amount1 == 0, "one side per token");
    }

    function test_amountsOwed_int128Extremes() public pure {
        BalanceDelta delta = toBalanceDelta(type(int128).min, type(int128).max);
        TokenAmounts memory owedToVault = VaultMath.amountsOwedToVault(delta);
        TokenAmounts memory owedByVault = VaultMath.amountsOwedByVault(delta);
        assertEq(owedToVault.amount0, 0);
        assertEq(owedToVault.amount1, uint256(uint128(type(int128).max)));
        assertEq(owedByVault.amount0, uint256(1) << 127);
        assertEq(owedByVault.amount1, 0);
    }

    function testFuzz_secondsInsideGrowth_matchesOld(uint64 secondsInsideNow, uint64 secondsInsideSnapshot)
        public
        pure
    {
        uint64 oldGrowth;
        unchecked {
            oldGrowth = secondsInsideNow - secondsInsideSnapshot;
        }
        assertEq(VaultMath.secondsInsideGrowth(secondsInsideNow, secondsInsideSnapshot), oldGrowth);
    }

    function test_secondsInsideGrowth_acrossWrap() public pure {
        assertEq(VaultMath.secondsInsideGrowth(5, type(uint64).max - 4), 10);
        assertEq(VaultMath.secondsInsideGrowth(42, 42), 0);
    }

    function _assertSameOutcome(bytes memory typedCall, bytes memory oldCall) private {
        (bool typedOk, bytes memory typedResult) = address(this).call(typedCall);
        (bool oldOk, bytes memory oldResult) = address(this).call(oldCall);
        assertEq(typedOk, oldOk, "same success");
        assertEq(typedResult, oldResult, "same return or revert data");
    }

    function _passesDrift(uint160 sqrtPriceLive, uint160 sqrtPriceHat, uint16 maxDriftBps) private view returns (bool) {
        try this.requireWithinDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps) {
            return true;
        } catch {
            return false;
        }
    }

    function _boundedHoldings(uint128 liquidity, int24 tickLower, int24 tickUpper, uint128 idle0, uint128 idle1)
        private
        pure
        returns (VaultHoldings memory)
    {
        tickLower = int24(bound(tickLower, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        tickUpper = int24(bound(tickUpper, tickLower + 1, TickMath.MAX_TICK));
        return VaultHoldings(tickLower, tickUpper, liquidity, TokenAmounts(idle0, idle1));
    }

    function _oldRequireNoDrift(uint160 s, uint160 h, uint16 maxDriftBps) private pure {
        uint256 d = s > h ? s - h : h - s;
        if (d > h || FullMath.mulDivRoundingUp(d, uint256(s) + h, h) * 10_000 > uint256(maxDriftBps) * h) {
            revert INetVault.Drift();
        }
    }

    function _oldRebalanceCostCheck(uint256 cost, uint256 v, uint16 maxRebalCostBps) private pure {
        if (cost * 10_000 > v * maxRebalCostBps) revert INetVault.RebalanceCostTooHigh(cost, v);
    }

    function _oldDepositValue(uint256 x0, uint256 y0, uint160 s) private pure returns (uint256) {
        return NetMath.value0(x0, s, false) + y0;
    }

    function _oldSyncFeeValue(BalanceDelta d, uint160 s) private pure returns (uint256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return NetMath.value0(uint256(int256(d.amount0())), s, false) + uint256(int256(d.amount1()));
    }

    function _oldVaultValue(uint128 l, int24 lo, int24 hi, uint256 idle0, uint256 idle1, uint160 s)
        private
        pure
        returns (uint256)
    {
        return NetMath.positionValue(l, lo, hi, s) + NetMath.value0(idle0, s, false) + idle1;
    }

    function _oldDepositShares(uint256 v, uint256 vBefore, uint256 totalSupply) private pure returns (uint256) {
        return totalSupply == 0 ? v : FullMath.mulDiv(v, totalSupply, vBefore);
    }

    function _oldRedeem(uint128 l, uint256 idle0, uint256 idle1, uint256 shares, uint256 supply)
        private
        pure
        returns (uint128 lRem, uint256 out0, uint256 out1)
    {
        // forge-lint: disable-next-line(unsafe-typecast)
        lRem = uint128(FullMath.mulDiv(l, shares, supply));
        out0 = FullMath.mulDiv(idle0, shares, supply);
        out1 = FullMath.mulDiv(idle1, shares, supply);
    }

    function _oldSplitFee(uint256 fee, uint256 w0, uint256 w1, uint160 sX96)
        private
        pure
        returns (uint256 t0, uint256 t1)
    {
        if (fee == 0) return (0, 0);
        uint256 v = NetMath.value0(w0, sX96, true) + w1;
        if (v == 0) return (0, 0);
        if (fee > v) fee = v;
        t0 = FullMath.mulDiv(w0, fee, v);
        t1 = FullMath.mulDiv(w1, fee, v);
    }

    function _oldSwapCost(BalanceDelta d, uint160 s) private pure returns (uint256 cost) {
        uint256 paid;
        uint256 recv;
        if (d.amount0() < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 a = uint256(-int256(d.amount0()));
            paid = NetMath.value0(a, s, true);
        }
        if (d.amount1() < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 a = uint256(-int256(d.amount1()));
            paid += a;
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        if (d.amount0() > 0) recv = NetMath.value0(uint256(int256(d.amount0())), s, false);
        // forge-lint: disable-next-line(unsafe-typecast)
        if (d.amount1() > 0) recv += uint256(int256(d.amount1()));
        if (paid > recv) cost = paid - recv;
    }

    function _oldPaidIn(BalanceDelta d, BalanceDelta f) private pure returns (uint256 x0, uint256 y0) {
        // forge-lint: disable-next-line(unsafe-typecast)
        x0 = uint256(-int256(d.amount0() - f.amount0()));
        // forge-lint: disable-next-line(unsafe-typecast)
        y0 = uint256(-int256(d.amount1() - f.amount1()));
    }

    function _oldTakeToIdleAmounts(BalanceDelta d) private pure returns (uint256 a0, uint256 a1) {
        // forge-lint: disable-next-line(unsafe-typecast)
        if (d.amount0() > 0) a0 = uint256(int256(d.amount0()));
        // forge-lint: disable-next-line(unsafe-typecast)
        if (d.amount1() > 0) a1 = uint256(int256(d.amount1()));
    }

    function _oldSwapPaidAmounts(BalanceDelta d) private pure returns (uint256 a0, uint256 a1) {
        // forge-lint: disable-next-line(unsafe-typecast)
        if (d.amount0() < 0) a0 = uint256(-int256(d.amount0()));
        // forge-lint: disable-next-line(unsafe-typecast)
        if (d.amount1() < 0) a1 = uint256(-int256(d.amount1()));
    }
}
