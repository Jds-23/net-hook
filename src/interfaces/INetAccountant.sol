// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {NetHook} from "../NetHook.sol";
import {GrowthX128, SqrtPriceX96, Shares} from "../types/Units.sol";
import {AccountState} from "../accounting/LpAccount.sol";
import {ExitQuote, PnlSinceEntry, Valuation} from "../accounting/ExitFee.sol";

/// @notice The NetVault state the accountant reads (public getters of NetVault).
interface INetVaultState {
    /// @dev The vault's per-share indices (`VaultIndices`) as booked at its last sync.
    function idx()
        external
        view
        returns (
            GrowthX128 feesPerShare,
            GrowthX128 lvrPerShare,
            uint256 liquiditySecondsPerShareX64,
            GrowthX128 rebalanceCostPerShare
        );
    function liquidity() external view returns (uint128);
    function tickLower() external view returns (int24);
    function tickUpper() external view returns (int24);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function positionKey() external view returns (bytes32);
    function lvrInsideSnapX128() external view returns (uint256);
    function secondsInsideSnap() external view returns (uint64);
    function totalValue() external view returns (uint256);
}

/// @title INetAccountant
/// @notice Per-LP accounts of one NetVault (spec §2.5): open / top-up on deposit, exit fee on withdraw, and
///         the LP views. Created by the vault (CREATE, nonce 1); only the vault calls the `on*` hooks.
///         Design: docs/accountant-design.md.
interface INetAccountant {
    error NotVault();

    function vault() external view returns (INetVaultState);
    function poolManager() external view returns (IPoolManager);
    function hook() external view returns (NetHook);
    function poolId() external view returns (PoolId);
    /// @notice PERF in bps of min(E', H), ≤ hook.MAX_PERF_BPS.
    function perfBps() external view returns (uint16);

    // ------------------------------------------------------------------ vault hooks (onlyVault)

    /// @notice After the vault minted a deposit's shares: open the LP's account or merge the top-up into it
    ///         (at `sharesBefore`, the LP's shares before this mint), then add the principal and grow ℓ_f by
    ///         the deposit's value at P̂. No fee at deposit.
    /// @return benchmarkLiquidity the account's new ℓ_f
    function onDeposit(address lp, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat, Shares sharesBefore)
        external
        returns (uint128 benchmarkLiquidity);

    /// @notice After the vault's sync and drift check, before it redeems or burns: book the exit fee for
    ///         redeeming `redeemed` of the LP's `sharesBefore` at P̂, then keep the rest of the account or
    ///         close it.
    function onWithdraw(address lp, Shares redeemed, Shares sharesBefore, Valuation calldata atHat)
        external
        returns (ExitQuote memory charged);

    /// @notice As `onWithdraw` for an exit that skipped the drift check: charges the higher of the fees at P̂
    ///         and at the live price.
    function onEmergencyWithdraw(
        address lp,
        Shares redeemed,
        Shares sharesBefore,
        Valuation calldata atHat,
        Valuation calldata atLive
    ) external returns (ExitQuote memory charged);

    // ------------------------------------------------------------------ views

    /// @notice The LP's stored account (all zero if none). Was `getLp`.
    function getAccount(address lp) external view returns (AccountState memory);

    /// @notice P&L since entry if `lp` exited all its shares now (fees not yet collected by the vault
    ///         included). Zero if no account.
    function pendingPnlSinceEntry(address lp) external view returns (PnlSinceEntry memory);

    /// @notice Spec net_c (vault side) and net_f (benchmark), token1, from `pendingPnlSinceEntry`.
    function pendingNet(address lp) external view returns (int256 netVault, int256 netBenchmark);

    /// @notice The quote redeeming `redeemed` of `lp`'s shares would be charged now at P̂ (guarded exit),
    ///         before the split over the withdrawn tokens. Zero if no account or `redeemed` is 0 or above
    ///         the LP's shares.
    function previewExitFee(address lp, Shares redeemed) external view returns (ExitQuote memory);
}
