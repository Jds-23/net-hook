// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";

import {Token1, SqrtPriceX96, Shares} from "../types/Units.sol";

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
    /// @notice Raised by every rule whose body is still to be written (phase 0 skeleton).
    error NotImplemented();

    function requireWithinDrift(SqrtPriceX96 sqrtPriceLive, SqrtPriceX96 sqrtPriceHat, uint16 maxDriftBps)
        internal
        pure
    {
        revert NotImplemented();
    }

    function requireRebalanceCostWithinCap(Token1 cost, Token1 vaultValueBefore, uint16 maxRebalanceCostBps)
        internal
        pure
    {
        revert NotImplemented();
    }

    function amountsValueDown(TokenAmounts memory amounts, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        revert NotImplemented();
    }

    function vaultValueDown(VaultHoldings memory holdings, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        revert NotImplemented();
    }

    function sharesForDepositDown(Token1 depositValue, Token1 vaultValueBefore, Shares totalSupply)
        internal
        pure
        returns (Shares)
    {
        revert NotImplemented();
    }

    function redeemedHoldingsDown(VaultHoldings memory holdings, Shares redeemed, Shares totalSupply)
        internal
        pure
        returns (VaultHoldings memory part)
    {
        revert NotImplemented();
    }

    function feeInTokensDown(Token1 fee, TokenAmounts memory redeemed, SqrtPriceX96 sqrtPriceHat)
        internal
        pure
        returns (TokenAmounts memory feeAmounts)
    {
        revert NotImplemented();
    }

    function swapCostAtHatUp(BalanceDelta swapDelta, SqrtPriceX96 sqrtPriceHat) internal pure returns (Token1) {
        revert NotImplemented();
    }

    function amountsPaidIn(BalanceDelta callerDelta, BalanceDelta feesAccrued)
        internal
        pure
        returns (TokenAmounts memory paidIn)
    {
        revert NotImplemented();
    }

    function amountsOwedToVault(BalanceDelta delta) internal pure returns (TokenAmounts memory owed) {
        revert NotImplemented();
    }

    function amountsOwedByVault(BalanceDelta delta) internal pure returns (TokenAmounts memory owed) {
        revert NotImplemented();
    }

    function secondsInsideGrowth(uint64 secondsInsideNow, uint64 secondsInsideSnapshot) internal pure returns (uint64) {
        revert NotImplemented();
    }
}
