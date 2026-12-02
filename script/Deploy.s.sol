// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetVaultFactory} from "../src/NetVaultFactory.sol";

/// @notice Testnet deployment (default: Unichain Sepolia, chain 1301): NetHook at a mined address, two
///         mock tokens, a 5bp Net pool with background liquidity, test routers, and a NetVault with a
///         first deposit. The broadcaster is the curator.
/// @dev Dry run:  forge script script/Deploy.s.sol --rpc-url https://sepolia.unichain.org
///      Deploy:   forge script script/Deploy.s.sol --rpc-url https://sepolia.unichain.org --broadcast \
///                  --browser --sender <wallet address> --slow   (browser wallet; 17 transactions)
///      Env: POOL_MANAGER (default Unichain Sepolia v4 PoolManager), MIN_REGISTER_L (default 1e15),
///           WINDOW_LOW / WINDOW_HIGH / MIN_HOLD_FLOOR in seconds (default 600 / 3600 / 3600, prod),
///           ADMIN for `setFeeWindow` (default the sender).
contract Deploy is Script {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant UNICHAIN_SEPOLIA_POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;

    struct Out {
        IPoolManager pm;
        NetHook hook;
        MockERC20 t0;
        MockERC20 t1;
        PoolModifyLiquidityTest lpRouter;
        PoolSwapTest swapRouter;
        NetVault vault;
    }

    function run() external returns (Out memory o) {
        o.pm = IPoolManager(vm.envOr("POOL_MANAGER", UNICHAIN_SEPOLIA_POOL_MANAGER));
        uint128 minL = uint128(vm.envOr("MIN_REGISTER_L", uint256(1e15)));
        bytes memory args = abi.encode(
            o.pm,
            minL,
            uint32(vm.envOr("WINDOW_LOW", uint256(600))),
            uint32(vm.envOr("WINDOW_HIGH", uint256(3600))),
            uint32(vm.envOr("MIN_HOLD_FLOOR", uint256(3600))),
            vm.envOr("ADMIN", msg.sender)
        );
        require(address(o.pm).code.length > 0, "no PoolManager at POOL_MANAGER");
        (address want, bytes32 salt) = _mine(args);

        vm.startBroadcast();
        // Explicit call to the CREATE2 factory: same address in simulation and broadcast.
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, type(NetHook).creationCode, args));
        require(ok && want.code.length > 0, "hook deploy failed");
        o.hook = NetHook(want);
        _tokensAndRouters(o);
        PoolKey memory key = _pool(o);
        _vault(o, key);
        o.t0.approve(address(o.vault), type(uint256).max);
        o.t1.approve(address(o.vault), type(uint256).max);
        o.vault.deposit(1e20, 1e20, 0);
        vm.stopBroadcast();
        _log(o);
    }

    function _vault(Out memory o, PoolKey memory key) internal {
        NetVaultFactory factory = new NetVaultFactory(new NetVault(o.pm, o.hook, new NetAccountant(o.pm, o.hook)));
        o.vault = factory.createVault(key, msg.sender, 2000, -2000, 2000, 50, 50, bytes32(0));
    }

    function _mine(bytes memory args) internal view returns (address, bytes32) {
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
        );
        return HookMiner.find(CREATE2_DEPLOYER, flags, type(NetHook).creationCode, args);
    }

    function _tokensAndRouters(Out memory o) internal {
        MockERC20 ta = new MockERC20("Net Test A", "NTA", 18);
        MockERC20 tb = new MockERC20("Net Test B", "NTB", 18);
        (o.t0, o.t1) = address(ta) < address(tb) ? (ta, tb) : (tb, ta);
        o.t0.mint(msg.sender, 1e30);
        o.t1.mint(msg.sender, 1e30);
        o.lpRouter = new PoolModifyLiquidityTest(o.pm);
        o.swapRouter = new PoolSwapTest(o.pm);
        o.t0.approve(address(o.lpRouter), type(uint256).max);
        o.t1.approve(address(o.lpRouter), type(uint256).max);
        o.t0.approve(address(o.swapRouter), type(uint256).max);
        o.t1.approve(address(o.swapRouter), type(uint256).max);
    }

    function _pool(Out memory o) internal returns (PoolKey memory key) {
        key = PoolKey({
            currency0: Currency.wrap(address(o.t0)),
            currency1: Currency.wrap(address(o.t1)),
            fee: 500,
            tickSpacing: 10,
            hooks: IHooks(address(o.hook))
        });
        o.pm.initialize(key, TickMath.getSqrtPriceAtTick(0));
        o.lpRouter
            .modifyLiquidity(
                key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e21, salt: 0}), ""
            );
    }

    function _log(Out memory o) internal view {
        console.log("chain id     ", block.chainid);
        console.log("PoolManager  ", address(o.pm));
        console.log("NetHook      ", address(o.hook));
        console.log("token0       ", address(o.t0));
        console.log("token1       ", address(o.t1));
        console.log("lpRouter     ", address(o.lpRouter));
        console.log("swapRouter   ", address(o.swapRouter));
        console.log("NetVault     ", address(o.vault));
        console.log("NetAccountant", address(o.vault.accountant()));
        console.log(
            "W low/high, min hold floor", o.hook.WINDOW_LOW_FEE(), o.hook.WINDOW_HIGH_FEE(), o.hook.MIN_HOLD_FLOOR()
        );
        console.log("hook admin   ", o.hook.admin());
        console.log("vault shares ", o.vault.balanceOf(msg.sender));
    }
}
