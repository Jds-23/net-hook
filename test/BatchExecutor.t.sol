// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {BatchExecutor} from "../script/BatchExecutor.sol";

contract Target {
    address public lastSender;
    uint256 public n;

    function hit(uint256 x) external {
        lastSender = msg.sender;
        n += x;
    }

    function boom() external pure {
        revert("boom");
    }
}

contract BatchExecutorTest is Test {
    address eoa = makeAddr("eoa");
    Target t;

    function setUp() public {
        vm.etch(eoa, type(BatchExecutor).runtimeCode); // stands in for the 7702 delegation
        t = new Target();
    }

    function _calls(bytes memory a, bytes memory b) internal view returns (BatchExecutor.Call[] memory c) {
        c = new BatchExecutor.Call[](2);
        c[0] = BatchExecutor.Call(address(t), 0, a);
        c[1] = BatchExecutor.Call(address(t), 0, b);
    }

    function test_selfCall_runsBatchAsEoa() public {
        vm.prank(eoa);
        BatchExecutor(payable(eoa)).execute(_calls(abi.encodeCall(Target.hit, (2)), abi.encodeCall(Target.hit, (3))));
        assertEq(t.n(), 5);
        assertEq(t.lastSender(), eoa);
    }

    function test_otherCaller_reverts() public {
        vm.prank(makeAddr("attacker"));
        vm.expectRevert(BatchExecutor.NotSelf.selector);
        BatchExecutor(payable(eoa)).execute(_calls(abi.encodeCall(Target.hit, (1)), ""));
    }

    function test_failingCall_bubblesAndRevertsBatch() public {
        vm.prank(eoa);
        vm.expectRevert(bytes("boom"));
        BatchExecutor(payable(eoa)).execute(_calls(abi.encodeCall(Target.hit, (1)), abi.encodeCall(Target.boom, ())));
        assertEq(t.n(), 0);
    }
}
