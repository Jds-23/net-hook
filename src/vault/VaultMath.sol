// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";

import {INetVault} from "../interfaces/INetVault.sol";
import {NetMath} from "../libraries/NetMath.sol";
import {Token1, SqrtPriceX96, Shares, ProRata} from "../types/Units.sol";

struct TokenAmounts {
    uint256 amount0;
    uint256 amount1;
}

struct VaultHoldings {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    TokenAmounts idle;
}

library VaultMath {
    uint256 private constant BPS = 10_000;

    function requireWithinDrift(SqrtPriceX96 sqrtPriceLive, SqrtPriceX96 sqrtPriceHat, uint16 maxDriftBps)
        internal
        pure
    {
        if (!_isWithinDrift(sqrtPriceLive.raw(), sqrtPriceHat.raw(), maxDriftBps)) revert INetVault.Drift();
    }

    function requireRebalanceCostWithinCap(Token1 cost, Token1 vaultValueBefore, uint16 maxRebalanceCostBps)
        internal
        pure
    {
        if (cost.raw() * BPS > vaultValueBefore.raw() * maxRebalanceCostBps) {
            revert INetVault.RebalanceCostTooHigh(cost.raw(), vaultValueBefore.raw());
        }
    }

    function amountsValueDown(TokenAmounts memory amounts, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        return sqrtPrice.valueToken0Down(amounts.amount0) + Token1.wrap(amounts.amount1);
    }

    function vaultValueDown(VaultHoldings memory holdings, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        Token1 positionValue = Token1.wrap(
            NetMath.positionValue(holdings.liquidity, holdings.tickLower, holdings.tickUpper, sqrtPrice.raw())
        );
        return positionValue + amountsValueDown(holdings.idle, sqrtPrice);
    }

    function sharesForDepositDown(Token1 depositValue, Token1 vaultValueBefore, Shares totalSupply)
        internal
        pure
        returns (Shares)
    {
        if (totalSupply.isZero()) return Shares.wrap(depositValue.raw());
        return Shares.wrap(FullMath.mulDiv(depositValue.raw(), totalSupply.raw(), vaultValueBefore.raw()));
    }

    function redeemedHoldingsDown(VaultHoldings memory holdings, Shares redeemed, Shares totalSupply)
        internal
        pure
        returns (VaultHoldings memory part)
    {
        part.tickLower = holdings.tickLower;
        part.tickUpper = holdings.tickUpper;
        uint256 liquidityPart = ProRata.down(holdings.liquidity, redeemed, totalSupply);
        // forge-lint: disable-next-line(unsafe-typecast)
        part.liquidity = uint128(liquidityPart);
        part.idle.amount0 = ProRata.down(holdings.idle.amount0, redeemed, totalSupply);
        part.idle.amount1 = ProRata.down(holdings.idle.amount1, redeemed, totalSupply);
    }

    function feeInTokensDown(Token1 fee, TokenAmounts memory redeemed, SqrtPriceX96 sqrtPriceHat)
        internal
        pure
        returns (TokenAmounts memory feeAmounts)
    {
        if (fee.isZero()) return feeAmounts;
        Token1 redeemedValue = _amountsValueUp(redeemed, sqrtPriceHat);
        if (redeemedValue.isZero()) return feeAmounts;
        Token1 cappedFee = fee < redeemedValue ? fee : redeemedValue;
        feeAmounts.amount0 = FullMath.mulDiv(redeemed.amount0, cappedFee.raw(), redeemedValue.raw());
        feeAmounts.amount1 = FullMath.mulDiv(redeemed.amount1, cappedFee.raw(), redeemedValue.raw());
    }

    function swapCostAtHatUp(BalanceDelta swapDelta, SqrtPriceX96 sqrtPriceHat) internal pure returns (Token1) {
        Token1 paidValue = _amountsValueUp(amountsOwedByVault(swapDelta), sqrtPriceHat);
        Token1 receivedValue = amountsValueDown(amountsOwedToVault(swapDelta), sqrtPriceHat);
        return paidValue > receivedValue ? paidValue - receivedValue : Token1.wrap(0);
    }

    function amountsPaidIn(BalanceDelta callerDelta, BalanceDelta feesAccrued)
        internal
        pure
        returns (TokenAmounts memory paidIn)
    {
        paidIn.amount0 = _principalPaid(callerDelta.amount0(), feesAccrued.amount0());
        paidIn.amount1 = _principalPaid(callerDelta.amount1(), feesAccrued.amount1());
    }

    function amountsOwedToVault(BalanceDelta delta) internal pure returns (TokenAmounts memory owed) {
        owed.amount0 = _positivePart(delta.amount0());
        owed.amount1 = _positivePart(delta.amount1());
    }

    function amountsOwedByVault(BalanceDelta delta) internal pure returns (TokenAmounts memory owed) {
        owed.amount0 = _negativePartNegated(delta.amount0());
        owed.amount1 = _negativePartNegated(delta.amount1());
    }

    function secondsInsideGrowth(uint64 secondsInsideNow, uint64 secondsInsideSnapshot) internal pure returns (uint64) {
        unchecked {
            return secondsInsideNow - secondsInsideSnapshot;
        }
    }

    function _isWithinDrift(uint256 sqrtPriceLive, uint256 sqrtPriceHat, uint16 maxDriftBps)
        private
        pure
        returns (bool)
    {
        uint256 sqrtPriceGap =
            sqrtPriceLive > sqrtPriceHat ? sqrtPriceLive - sqrtPriceHat : sqrtPriceHat - sqrtPriceLive;
        if (sqrtPriceGap > sqrtPriceHat) return false;
        uint256 driftTimesSqrtPriceHatUp =
            FullMath.mulDivRoundingUp(sqrtPriceGap, sqrtPriceLive + sqrtPriceHat, sqrtPriceHat);
        return driftTimesSqrtPriceHatUp * BPS <= uint256(maxDriftBps) * sqrtPriceHat;
    }

    function _amountsValueUp(TokenAmounts memory amounts, SqrtPriceX96 sqrtPrice) private pure returns (Token1) {
        return sqrtPrice.valueToken0Up(amounts.amount0) + Token1.wrap(amounts.amount1);
    }

    function _principalPaid(int128 callerAmount, int128 feeAmount) private pure returns (uint256) {
        int128 principalAmount = callerAmount - feeAmount;
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(-int256(principalAmount));
    }

    function _positivePart(int128 amount) private pure returns (uint256) {
        if (amount <= 0) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(int256(amount));
    }

    function _negativePartNegated(int128 amount) private pure returns (uint256) {
        if (amount >= 0) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(-int256(amount));
    }
}
