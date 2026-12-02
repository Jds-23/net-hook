// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";

/// @notice Production NetHook time parameters (spec §2.1) and the constructor args tests deploy with.
library HookParams {
    uint32 internal constant WINDOW_LOW = 600;
    uint32 internal constant WINDOW_HIGH = 3600;
    uint32 internal constant MIN_HOLD_FLOOR = 3600;
    address internal constant ADMIN = address(0xAD);

    /// @dev `abi.encode` of the NetHook constructor args with the production time parameters.
    function args(IPoolManager manager, uint128 minL) internal pure returns (bytes memory) {
        return abi.encode(manager, minL, WINDOW_LOW, WINDOW_HIGH, MIN_HOLD_FLOOR, ADMIN);
    }

    /// @dev `abi.encode` of the NetHook constructor args with custom time parameters.
    function args(IPoolManager manager, uint128 minL, uint32 windowLow, uint32 windowHigh, uint32 minHoldFloor)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(manager, minL, windowLow, windowHigh, minHoldFloor, ADMIN);
    }
}
