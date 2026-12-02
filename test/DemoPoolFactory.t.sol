// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetVault} from "../src/NetVault.sol";
import {NetVaultFactory} from "../src/NetVaultFactory.sol";
import {DemoPoolFactory} from "../src/demo/DemoPoolFactory.sol";

contract DemoPoolFactoryTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0x00B036B58a818B1BC34d502D3fE730Db729e62AC);
    PoolModifyLiquidityTest constant LP_ROUTER = PoolModifyLiquidityTest(0xFe49fdA2164B9715a79c2313502c328630cE1f17);
    PoolSwapTest constant SWAP_ROUTER = PoolSwapTest(0xc222F72a2B318C668eCb00B194bF2D2d9FEb95B3);
    NetVaultFactory constant VAULTS = NetVaultFactory(0x0A97FfFd978478af76CcE3Ecd512653101AC047b);
    IHooks constant HOOK = IHooks(0xfAbB22D16e426bD5eD882f9eFA9F00EF15a29f80);
    int24 constant FULL = 887220;
    uint256 constant ROUND = 150e18;

    DemoPoolFactory factory;
    address lp = makeAddr("lp");
    address curator = makeAddr("curator");

    function setUp() public {
        vm.createSelectFork(vm.envOr("RPC_URL", string("https://sepolia.unichain.org")));
        factory = new DemoPoolFactory(PM, LP_ROUTER);
    }

    function test_createPairAndPool_setsUpPool() public {
        vm.recordLogs();
        vm.prank(curator);
        PoolKey memory key = factory.createPairAndPool("ALICE", HOOK, lp, curator);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        MockERC20 t0 = MockERC20(Currency.unwrap(key.currency0));
        MockERC20 t1 = MockERC20(Currency.unwrap(key.currency1));
        assertLt(uint160(address(t0)), uint160(address(t1)), "sorted");
        assertEq(key.fee, 3000);
        assertEq(key.tickSpacing, 60);
        assertEq(address(key.hooks), address(HOOK));
        assertTrue(
            keccak256(bytes(t0.symbol())) == keccak256("ALICE") || keccak256(bytes(t1.symbol())) == keccak256("ALICE")
        );
        assertTrue(
            keccak256(bytes(t0.symbol())) == keccak256("xALICE") || keccak256(bytes(t1.symbol())) == keccak256("xALICE")
        );
        assertEq(t0.balanceOf(lp), 1000e18);
        assertEq(t1.balanceOf(lp), 1000e18);
        assertEq(t0.balanceOf(curator), 100_000e18);
        assertEq(t1.balanceOf(curator), 100_000e18);

        (uint160 sqrtP, int24 tick,,) = PM.getSlot0(key.toId());
        assertEq(sqrtP, TickMath.getSqrtPriceAtTick(0));
        assertEq(tick, 0);
        (uint128 liq,,) = PM.getPositionInfo(key.toId(), address(LP_ROUTER), -FULL, FULL, bytes32(0));
        assertEq(liq, 1e21, "router owns background");

        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(factory) || logs[i].topics[0] != DemoPoolFactory.PairCreated.selector) {
                continue;
            }
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(curator))));
            (string memory name, address a0, address a1, bytes32 id) =
                abi.decode(logs[i].data, (string, address, address, bytes32));
            assertEq(name, "ALICE");
            assertEq(a0, address(t0));
            assertEq(a1, address(t1));
            assertEq(id, PoolId.unwrap(key.toId()));
            found = true;
        }
        assertTrue(found, "PairCreated");
    }

    function test_createPairAndPool_badName() public {
        string[5] memory bad = ["", "TOOLONG", "alice", "AB-C", "A B"];
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert(DemoPoolFactory.BadName.selector);
            factory.createPairAndPool(bad[i], HOOK, lp, curator);
        }
    }

    function test_fullDemoFlow_paysCurator() public {
        vm.prank(curator);
        PoolKey memory key = factory.createPairAndPool("BOB42", HOOK, lp, curator);
        MockERC20 t0 = MockERC20(Currency.unwrap(key.currency0));
        MockERC20 t1 = MockERC20(Currency.unwrap(key.currency1));

        vm.startPrank(curator);
        NetVault vault = VAULTS.createVault(key, curator, 2000, -1980, 1980, 50, 50, keccak256("demo-pool-factory"));
        t0.approve(address(SWAP_ROUTER), type(uint256).max);
        t1.approve(address(SWAP_ROUTER), type(uint256).max);
        vm.stopPrank();

        _next(2);
        vm.startPrank(lp);
        t0.approve(address(vault), 1000e18);
        t1.approve(address(vault), 1000e18);
        assertGt(vault.deposit(1000e18, 1000e18, 0), 0, "shares");
        vm.stopPrank();

        for (uint256 i = 1; i <= 8; i++) {
            _next(10);
            vm.startPrank(curator);
            _swap(key, true, -int256(ROUND));
            _swap(key, false, int256(ROUND));
            if (i == 4) {
                _next(2);
                vault.rebalance(-960, 960, SwapParams({zeroForOne: true, amountSpecified: 0, sqrtPriceLimitX96: 0}));
            }
            vm.stopPrank();
        }
        _next(61);
        _next(31);
        _poke(key);
        _next(1);
        _poke(key);
        _next(1);

        (uint256 c0, uint256 c1) = (t0.balanceOf(curator), t1.balanceOf(curator));
        uint256 shares = vault.balanceOf(lp);
        vm.recordLogs();
        vm.prank(lp);
        vault.withdraw(shares, lp);
        (uint256 fee0, uint256 fee1, int256 excess) = _exitFee(vm.getRecordedLogs());

        assertEq(vault.balanceOf(lp), 0, "all shares out");
        assertGt(excess, 0, "excess");
        assertGt(fee0 + fee1, 0, "curator fee");
        assertEq(t0.balanceOf(curator) - c0, fee0, "curator delta 0");
        assertEq(t1.balanceOf(curator) - c1, fee1, "curator delta 1");
    }

    function _swap(PoolKey memory key, bool zeroForOne, int256 amount) internal {
        SWAP_ROUTER.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amount,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _poke(PoolKey memory key) internal {
        vm.prank(curator);
        LP_ROUTER.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -FULL, tickUpper: FULL, liquidityDelta: 0, salt: 0}), ""
        );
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
