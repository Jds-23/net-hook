// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";

import {DemoPoolFactory} from "../src/demo/DemoPoolFactory.sol";

/// @notice Deploys DemoPoolFactory (default: Unichain Sepolia PoolManager and PoolModifyLiquidityTest).
/// @dev PRIVATE_KEY=<key> forge script script/DeployDemoPoolFactory.s.sol --rpc-url https://sepolia.unichain.org --broadcast
///      Env: POOL_MANAGER, LP_ROUTER override the defaults.
contract DeployDemoPoolFactory is Script {
    address constant POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    address constant LP_ROUTER = 0xFe49fdA2164B9715a79c2313502c328630cE1f17;

    function run() external returns (DemoPoolFactory factory) {
        IPoolManager pm = IPoolManager(vm.envOr("POOL_MANAGER", POOL_MANAGER));
        PoolModifyLiquidityTest lpRouter = PoolModifyLiquidityTest(vm.envOr("LP_ROUTER", LP_ROUTER));
        require(address(pm).code.length > 0, "no PoolManager at POOL_MANAGER");
        require(address(lpRouter).code.length > 0, "no router at LP_ROUTER");
        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        factory = new DemoPoolFactory(pm, lpRouter);
        vm.stopBroadcast();
        console.log("DemoPoolFactory", address(factory));
    }
}
