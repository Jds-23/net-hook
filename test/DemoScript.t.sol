// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetVault} from "../src/NetVault.sol";
import {HookParams} from "./utils/HookParams.sol";
import {Demo} from "../script/Demo.s.sol";

contract DemoScriptTest is Test, Deployers {
    uint256 constant LP_KEY = 0xA11CE;
    uint256 constant CURATOR_KEY = 0xC0FFEE;
    string constant STATE = "broadcast/demo/test-state.json";
    string constant RESULT = "broadcast/demo/test-result.json";

    function test_demoPaysTheCurator() public {
        deployFreshManagerAndRouters();
        address hook = address(
            uint160(
                Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                    | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            ) ^ (0x4444 << 144)
        );
        deployCodeTo("NetHook.sol:NetHook", HookParams.args(manager, 1e15, 30, 30, 60), hook);

        vm.setEnv("POOL_MANAGER", vm.toString(address(manager)));
        vm.setEnv("SWAP_ROUTER", vm.toString(address(swapRouter)));
        vm.setEnv("LP_ROUTER", vm.toString(address(modifyLiquidityRouter)));
        vm.setEnv("DEMO_HOOK", vm.toString(hook));
        vm.setEnv("PRIVATE_KEY", vm.toString(LP_KEY));
        vm.setEnv("CURATOR_PRIVATE_KEY", vm.toString(CURATOR_KEY));
        vm.setEnv("DEMO_STATE", STATE);
        vm.setEnv("DEMO_RESULT", RESULT);

        Demo d = new Demo();
        vm.warp(1_700_000_000);
        d.prepare("ALICE");
        _next(2);
        d.deposit();
        for (uint256 i = 1; i <= 8; i++) {
            _next(10);
            d.round(i);
            if (i == 4) {
                _next(2);
                d.rebalance();
            }
        }
        _next(61);
        _next(31);
        d.poke();
        _next(1);
        d.poke();
        _next(1);

        string memory json = vm.readFile(STATE);
        MockERC20 t0 = MockERC20(vm.parseJsonAddress(json, ".token0"));
        MockERC20 t1 = MockERC20(vm.parseJsonAddress(json, ".token1"));
        address curator = vm.addr(CURATOR_KEY);
        (uint256 c0, uint256 c1) = (t0.balanceOf(curator), t1.balanceOf(curator));

        vm.recordLogs();
        d.payout();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 fee0, uint256 fee1, int256 excess) = _exitFee(logs);

        assertGt(excess, 0, "excess");
        assertGt(fee0 + fee1, 0, "curator fee");
        assertEq(t0.balanceOf(curator) - c0, fee0, "curator delta 0");
        assertEq(t1.balanceOf(curator) - c1, fee1, "curator delta 1");
        assertEq(NetVault(vm.parseJsonAddress(json, ".vault")).balanceOf(vm.addr(LP_KEY)), 0, "all shares out");
        string memory result = vm.readFile(RESULT);
        assertEq(vm.parseJsonString(result, ".sym0"), MockERC20(address(t0)).symbol(), "result sym0");
        assertTrue(keccak256(bytes(vm.parseJsonString(result, ".curatorFee"))) != keccak256("0.0000"), "result fee");
        assertEq(vm.parseJsonString(result, ".perfPct"), "20", "result perf");
        vm.removeFile(STATE);
        vm.removeFile(RESULT);
    }

    function _next(uint256 dt) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function _exitFee(Vm.Log[] memory logs) internal pure returns (uint256 fee0, uint256 fee1, int256 excess) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != NetVault.ExitFee.selector) continue;
            (fee0, fee1, excess,) = abi.decode(logs[i].data, (uint256, uint256, int256, int256));
            return (fee0, fee1, excess);
        }
        revert("no ExitFee");
    }
}
