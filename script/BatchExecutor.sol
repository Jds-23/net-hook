// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice EIP-7702 delegate for the deployer EOA: the EOA calls itself with a batch of calls, which run
///         with msg.sender = the EOA. Nobody else can execute.
contract BatchExecutor {
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    error NotSelf();

    function execute(Call[] calldata calls) external payable {
        if (msg.sender != address(this)) revert NotSelf();
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call{value: calls[i].value}(calls[i].data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }

    receive() external payable {}
}
