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

    /// @notice Reverts with `Drift` unless the live price is within `maxDriftBps` of P̂, rounded toward reverting.
    function requireWithinDrift(SqrtPriceX96 sqrtPriceLive, SqrtPriceX96 sqrtPriceHat, uint16 maxDriftBps)
        internal
        pure
    {
        revert NotImplemented();
    }

    /// @notice Reverts with `RebalanceCostTooHigh` if `cost` is above `maxRebalanceCostBps` of `vaultValueBefore`.
    function requireRebalanceCostWithinCap(Token1 cost, Token1 vaultValueBefore, uint16 maxRebalanceCostBps)
        internal
        pure
    {
        revert NotImplemented();
    }

    /// @notice Token1 value of a pair of amounts at `sqrtPrice`, token0 part rounded down.
    function amountsValueDown(TokenAmounts memory amounts, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        revert NotImplemented();
    }

    /// @notice Token1 value of the position and the idle tokens at `sqrtPrice`, rounded down.
    function vaultValueDown(VaultHoldings memory holdings, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        revert NotImplemented();
    }

    /// @notice Shares minted for a deposit worth `depositValue`: the value itself for the first deposit, else
    ///         its pro-rata part of the supply, rounded down.
    function sharesForDepositDown(Token1 depositValue, Token1 vaultValueBefore, Shares totalSupply)
        internal
        pure
        returns (Shares)
    {
        revert NotImplemented();
    }

    /// @notice The part of the vault's liquidity and idle tokens that `redeemed` of `totalSupply` shares own,
    ///         each rounded down. The range is copied unchanged.
    function redeemedHoldingsDown(VaultHoldings memory holdings, Shares redeemed, Shares totalSupply)
        internal
        pure
        returns (VaultHoldings memory part)
    {
        revert NotImplemented();
    }

    /// @notice A token1-valued exit fee as token amounts, pro rata over the redeemed amounts at P̂, each rounded
    ///         down and capped at them.
    function feeInTokensDown(Token1 fee, TokenAmounts memory redeemed, SqrtPriceX96 sqrtPriceHat)
        internal
        pure
        returns (TokenAmounts memory feeAmounts)
    {
        revert NotImplemented();
    }

    /// @notice A swap's cost at P̂: value paid (rounded up) minus value received (rounded down), or 0 if the
    ///         swap gained at P̂.
    function swapCostAtHatUp(BalanceDelta swapDelta, SqrtPriceX96 sqrtPriceHat) internal pure returns (Token1) {
        revert NotImplemented();
    }

    /// @notice The tokens a liquidity add took from the vault, net of the fees it collected: −(callerDelta −
    ///         feesAccrued), per token.
    function amountsPaidIn(BalanceDelta callerDelta, BalanceDelta feesAccrued)
        internal
        pure
        returns (TokenAmounts memory paidIn)
    {
        revert NotImplemented();
    }

    /// @notice The positive parts of `delta`: what the pool owes the vault, per token.
    function amountsOwedToVault(BalanceDelta delta) internal pure returns (TokenAmounts memory owed) {
        revert NotImplemented();
    }

    /// @notice The negated negative parts of `delta`: what the vault owes the pool, per token.
    function amountsOwedByVault(BalanceDelta delta) internal pure returns (TokenAmounts memory owed) {
        revert NotImplemented();
    }

    /// @notice Growth of the hook's wrapping seconds-inside value since `secondsInsideSnapshot`.
    function secondsInsideGrowth(uint64 secondsInsideNow, uint64 secondsInsideSnapshot) internal pure returns (uint64) {
        revert NotImplemented();
    }
}
