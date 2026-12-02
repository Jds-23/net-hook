// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title CloneArgs
/// @notice Reads the immutable args of a Solady `LibClone.clone(impl, args)` instance from inside the
///         implementation's code (running under DELEGATECALL). `CODECOPY` would read the implementation,
///         so the args are copied from the clone's own code with `EXTCODECOPY(address())` (warm, ~110 gas).
/// @dev Clone runtime = 0x2d bytes of proxy code, then the packed args. Reads past the end are zero.
library CloneArgs {
    uint256 internal constant START = 0x2d;

    function word(uint256 offset) internal view returns (bytes32 r) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0x00, add(START, offset), 0x20)
            r := mload(0x00)
        }
    }

    function addr(uint256 offset) internal view returns (address) {
        return address(bytes20(word(offset)));
    }

    function u16(uint256 offset) internal view returns (uint16) {
        return uint16(bytes2(word(offset)));
    }

    function u24(uint256 offset) internal view returns (uint24) {
        return uint24(bytes3(word(offset)));
    }

    function i24(uint256 offset) internal view returns (int24) {
        return int24(uint24(bytes3(word(offset))));
    }
}
