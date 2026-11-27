// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";

/// @dev Curator-side growth per vault share. All but lsec are token1 X128 and wrap like feeGrowth.
struct Idx {
    uint256 fee; // fees collected, valued at P̂ when collected, rounded down
    uint256 lvr; // realised LVR on the vault's range, rounded up
    uint256 lsec; // L·seconds inside the range, X64 (short-hold rule), rounded up
    uint256 cost; // rebalance swap cost at P̂, rounded up
}

/// @title VaultIdx
/// @notice The per-share index update shared by `NetVault._sync` (books it) and `NetAccountant` (previews it).
library VaultIdx {
    uint256 internal constant Q64 = 1 << 64;

    /// @dev Add one sync's curator-side growth to `x`: `feeValue` collected (token1 at P̂) and the range's
    ///      inside growth since the last sync, `dLvr` (lvrGrowthInside X128) and `dSec` (seconds inside), both
    ///      wrapping differences, at liquidity `l`.
    function accrue(Idx memory x, uint256 feeValue, uint256 dLvr, uint64 dSec, uint128 l, uint256 supply)
        internal
        pure
    {
        if (supply == 0) return;
        unchecked {
            x.fee += FullMath.mulDiv(feeValue, FixedPoint128.Q128, supply);
            uint256 lvr = FullMath.mulDivRoundingUp(l, dLvr, FixedPoint128.Q128);
            x.lvr += FullMath.mulDivRoundingUp(lvr, FixedPoint128.Q128, supply);
            uint256 ls = uint256(l) * dSec;
            x.lsec += FullMath.mulDivRoundingUp(ls, Q64, supply);
        }
    }
}
