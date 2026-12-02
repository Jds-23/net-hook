// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {NetHook} from "../NetHook.sol";
import {INetAccountant} from "./INetAccountant.sol";
import {Token1, GrowthX128} from "../types/Units.sol";

interface INetVaultCore is IUnlockCallback {
    /// @notice Deposit up to the given amounts into the current range, pulled from the caller. Shares are
    ///         priced at P̂; reverts with `Drift` if the live price is more than `maxDriftBps` from P̂.
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares) external returns (uint256 shares);

    /// @notice Redeem `shares` for the caller's pro-rata part of the position and the idle tokens, minus the
    ///         exit fee at P̂. Reverts with `Drift` if the live price is more than `maxDriftBps` from P̂.
    function withdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1);

    /// @notice `withdraw` without the drift check. Same tokens out; the exit fee is the higher of the fees at
    ///         P̂ and at the live price.
    function emergencyWithdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1);

    /// @notice Curator only: move the position to [newTickLower, newTickUpper), optionally swapping idle tokens
    ///         on the way. The swap's cost at P̂ is charged to every LP's curator side and capped at
    ///         `maxRebalanceCostBps` of the vault's value at P̂ before the swap.
    function rebalance(int24 newTickLower, int24 newTickUpper, SwapParams calldata swapParams)
        external
        returns (uint256 cost);

    /// @notice The v4 pool manager.
    function poolManager() external view returns (IPoolManager);

    /// @notice The Net hook of the vault's pool.
    function hook() external view returns (NetHook);

    /// @notice The per-LP accounts and exit fee, created by this vault (CREATE, nonce 1).
    function accountant() external view returns (INetAccountant);

    /// @notice Receives the exit fees and may rebalance.
    function curator() external view returns (address);

    /// @notice PERF in bps of min(E', H), at most `hook.MAX_PERF_BPS()`.
    function perfBps() external view returns (uint16);

    /// @notice Max rebalance swap cost at P̂, in bps of the vault's value at P̂ before the swap (at most 1,000).
    function maxRebalanceCostBps() external view returns (uint16);

    /// @notice Max |p/P̂ − 1| for `deposit` and `withdraw`, in bps (at most 1,000).
    function maxDriftBps() external view returns (uint16);

    /// @notice The vault's pool.
    function poolId() external view returns (PoolId);

    /// @notice Lower tick of the vault's position.
    function tickLower() external view returns (int24);

    /// @notice Upper tick (exclusive) of the vault's position.
    function tickUpper() external view returns (int24);

    /// @notice Token0 held by the vault outside the position (collected fees, leftovers).
    function idleToken0() external view returns (uint256);

    /// @notice Token1 held by the vault outside the position (collected fees, leftovers).
    function idleToken1() external view returns (uint256);

    /// @notice Curator-side growth per share (`VaultIndices`) as booked at the last sync.
    function indices()
        external
        view
        returns (
            GrowthX128 feesPerShare,
            GrowthX128 lvrPerShare,
            uint256 liquiditySecondsPerShareX64,
            GrowthX128 rebalanceCostPerShare
        );

    /// @notice The hook's `lvrGrowthInside` of the current range at the last sync.
    function lvrInsideSnapshot() external view returns (GrowthX128);

    /// @notice The hook's wrapping seconds inside the current range at the last sync.
    function secondsInsideSnapshot() external view returns (uint64);

    /// @notice The v4 position key of the vault's position (salt 0).
    function positionKey() external view returns (bytes32);

    /// @notice Liquidity of the vault's position.
    function liquidity() external view returns (uint128);

    /// @notice Token1 value at P̂ of the position and the idle tokens, rounded down. Excludes fees not yet
    ///         collected by a sync.
    function totalValueAtHat() external view returns (Token1);
}

interface INetVault is INetVaultCore {
    /// @notice `unlockCallback` called by anyone but the pool manager.
    error NotPoolManager();
    /// @notice `rebalance` called by anyone but the curator.
    error NotCurator();
    /// @notice Shares cannot be transferred.
    error NonTransferable();
    /// @notice The pool's currency0 is native ETH.
    error NativeUnsupported();
    /// @notice The hook did not register the vault's position after a liquidity add.
    error NotRegistered();
    /// @notice The amounts buy no liquidity at the live price.
    error ZeroLiquidity();
    /// @notice The deposit is worth 0 shares.
    error ZeroShares();
    /// @notice The deposit mints fewer than `minShares`.
    error Slippage();
    /// @notice `shares` is 0 or above the caller's balance.
    error InsufficientShares();
    /// @notice Constructor: `maxRebalanceCostBps` above 1,000.
    error RebalanceCostCapTooHigh(uint16 maxRebalanceCostBps);
    /// @notice Constructor: `maxDriftBps` above 1,000.
    error DriftCapTooHigh(uint16 maxDriftBps);
    /// @notice A rebalance swap cost more than `maxRebalanceCostBps` of the vault's value at P̂ before it.
    error RebalanceCostTooHigh(uint256 cost, uint256 vaultValueBefore);
    /// @notice The live price is more than `maxDriftBps` from P̂.
    error Drift();

    /// @notice A deposit: the tokens paid in, the shares minted and the LP's new benchmark liquidity ℓ_f.
    event Deposited(address indexed lp, uint256 amount0, uint256 amount1, uint256 shares, uint128 benchmarkLiquidity);
    /// @notice An exit: the shares burnt and the tokens paid to the receiver, after the exit fee.
    event Withdrawn(address indexed lp, uint256 shares, uint256 amount0, uint256 amount1);
    /// @notice A rebalance to [tickLower, tickUpper) and its swap cost at P̂ (token1).
    event Rebalanced(int24 tickLower, int24 tickUpper, uint256 cost);
    /// @notice The exit fee paid to the curator in tokens, with E' (`excessOverHurdle`) and H (`pnlVsHodl`) of
    ///         the whole account at the quote that was charged.
    event ExitFee(address indexed lp, uint256 fee0, uint256 fee1, int256 excessOverHurdle, int256 pnlVsHodl);

    /// @notice The LP's shares.
    function balanceOf(address lp) external view returns (uint256);

    /// @notice All shares.
    function totalSupply() external view returns (uint256);

    /// @notice "Net vault share".
    function name() external view returns (string memory);

    /// @notice "NETV".
    function symbol() external view returns (string memory);

    /// @notice 18.
    function decimals() external view returns (uint8);

    /// @notice Always reverts with `NonTransferable`.
    function transfer(address to, uint256 amount) external returns (bool);

    /// @notice Always reverts with `NonTransferable`.
    function transferFrom(address from, address to, uint256 amount) external returns (bool);

    /// @notice ERC20 allowance; has no use, since transfers revert.
    function allowance(address owner, address spender) external view returns (uint256);

    /// @notice ERC20 approve; has no use, since transfers revert.
    function approve(address spender, uint256 amount) external returns (bool);

    /// @notice EIP-2612 permit; has no use, since transfers revert.
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;

    /// @notice EIP-2612 nonces.
    function nonces(address owner) external view returns (uint256);

    /// @notice EIP-712 domain separator of the share token.
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}
