// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";

import {Token1, GrowthX128, GrowthX128Lib, Shares} from "../types/Units.sol";

/// @notice NetVault's curator-side growth per vault share (`NetVault.idx`): what one share earned and lost on
///         the vault's own range since the vault opened. Read as differences (an LP's account stores
///         snapshots), so every field wraps like v4 feeGrowth. Spec §2.5 `idx`, glossary in
///         docs/accountant-design.md.
struct VaultIndices {
    GrowthX128 feesPerShare; // idx.fee: fees collected, valued at P̂ when collected (rounded down)
    GrowthX128 lvrPerShare; // idx.lvr: realised LVR on the vault's range (rounded up)
    uint256 liquiditySecondsPerShareX64; // idx.lsec: L·seconds inside the range per share, X64 (short-hold rule)
    GrowthX128 rebalanceCostPerShare; // idx.cost: rebalance swap cost at P̂ (rounded up)
}

/// @title VaultIdx
/// @notice The per-share index update shared by `NetVault._sync` (books it) and `NetAccountant` (previews it).
library VaultIdx {
    uint256 internal constant Q64 = 1 << 64;

    /// @notice Add one sync's curator-side growth to `indices`: the fees collected and, for the vault's range
    ///         at `liquidity`, the growth since the last sync of the hook's inside LVR and seconds inside.
    /// @dev With S = totalSupply (no-op if 0), L = liquidity:
    ///          feesPerShare                += ⌊collectedFees · 2^128 / S⌋                 (down)
    ///          lvrPerShare                 += ⌈⌈L · lvrInsideGrowth / 2^128⌉ · 2^128 / S⌉ (up)
    ///          liquiditySecondsPerShareX64 += ⌈L · secondsInside · 2^64 / S⌉             (up)
    ///      Every sum wraps mod 2^256 (indices are only read as differences).
    /// @param collectedFees the fees the sync collected, token1 at P̂ (token0 part rounded down)
    /// @param lvrInsideGrowth hook lvrGrowthInside now − at the last sync (wrapping difference), per L
    /// @param secondsInside hook secondsInside now − at the last sync (wrapping difference)
    function accrue(
        VaultIndices memory indices,
        Token1 collectedFees,
        GrowthX128 lvrInsideGrowth,
        uint64 secondsInside,
        uint128 liquidity,
        Shares totalSupply
    ) internal pure {
        if (totalSupply.isZero()) return;
        uint256 supply = totalSupply.raw();
        indices.feesPerShare = indices.feesPerShare + GrowthX128Lib.perUnitDown(collectedFees, supply); // down
        Token1 lvr = lvrInsideGrowth.mulUp(liquidity); // up
        indices.lvrPerShare = indices.lvrPerShare + GrowthX128Lib.perUnitUp(lvr, supply); // up
        // Cannot overflow: liquidity < 2^128 and secondsInside < 2^64.
        uint256 liquiditySeconds = uint256(liquidity) * secondsInside;
        uint256 liquiditySecondsPerShareX64 = FullMath.mulDivRoundingUp(liquiditySeconds, Q64, supply); // up
        // Intended wrap: an index is only ever read as a difference of two of its values.
        unchecked {
            indices.liquiditySecondsPerShareX64 += liquiditySecondsPerShareX64;
        }
    }

    /// @notice A rebalance's swap cost per share: ⌈cost · 2^128 / totalSupply⌉ (up: more cost, lower fee).
    ///         Reverts if totalSupply is 0.
    function rebalanceCostPerShareUp(Token1 cost, Shares totalSupply) internal pure returns (GrowthX128) {
        return GrowthX128Lib.perUnitUp(cost, totalSupply.raw());
    }
}
