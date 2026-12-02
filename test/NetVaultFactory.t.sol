// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetVaultFactory} from "../src/NetVaultFactory.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
import {HookParams} from "./utils/HookParams.sol";
import {LibClone} from "solady/utils/LibClone.sol";

contract NetVaultFactoryTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    NetHook hook;
    NetAccountant accImpl;
    NetVault vaultImpl;
    NetVaultFactory factory;
    address constant CURATOR = address(0xC0FFEE);

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
        ) ^ (0x4444 << 144);
        deployCodeTo("NetHook.sol:NetHook", HookParams.args(manager, uint128(1)), address(flags));
        hook = NetHook(address(flags));
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), 500, SQRT_PRICE_1_1);
        accImpl = new NetAccountant(manager, hook);
        vaultImpl = new NetVault(manager, hook, accImpl);
        factory = new NetVaultFactory(vaultImpl);
    }

    function _create(bytes32 salt) internal returns (NetVault) {
        return factory.createVault(key, CURATOR, 2000, -2000, 2000, 50, 60, salt);
    }

    function test_argsRoundTrip() public {
        NetVault v = _create(0);
        assertEq(address(v.poolManager()), address(manager));
        assertEq(address(v.hook()), address(hook));
        assertEq(v.curator(), CURATOR);
        assertEq(v.perfBps(), 2000);
        assertEq(v.MAX_REBAL_COST_BPS(), 50);
        assertEq(v.MAX_DRIFT_BPS(), 60);
        assertEq(PoolId.unwrap(v.id()), PoolId.unwrap(key.toId()));
        assertEq(v.tickLower(), -2000);
        assertEq(v.tickUpper(), 2000);
        assertEq(v.name(), "Net vault share");
        assertEq(v.symbol(), "NETV");
        assertEq(v.decimals(), 18);
    }

    function test_accountant_createdByClone() public {
        NetVault v = _create(0);
        NetAccountant acc = v.accountant();
        assertEq(address(acc), vm.computeCreateAddress(address(v), 1), "CREATE from the vault, nonce 1");
        assertGt(address(acc).code.length, 0);
        assertEq(address(acc.vault()), address(v));
        assertEq(PoolId.unwrap(acc.id()), PoolId.unwrap(key.toId()));
        assertEq(acc.perfBps(), 2000);
        assertEq(address(acc.hook()), address(hook));
        assertEq(address(acc.poolManager()), address(manager));
    }

    function test_initialize_onlyOnce() public {
        NetVault v = _create(0);
        vm.expectRevert(NetVault.AlreadyInitialized.selector);
        v.initialize(-10, 10);
        vm.expectRevert(NetVault.AlreadyInitialized.selector);
        vaultImpl.initialize(-10, 10);
    }

    function test_predictVault_matches() public {
        address want = factory.predictVault(address(this), key, CURATOR, 2000, 50, 60, bytes32("s"));
        assertEq(address(_create(bytes32("s"))), want);
        // Same salt from another sender: another address.
        assertTrue(factory.predictVault(address(0xBEEF), key, CURATOR, 2000, 50, 60, bytes32("s")) != want);
    }

    function test_createVault_sameSaltTwice_reverts() public {
        _create(0);
        vm.expectRevert();
        _create(0);
    }

    function test_createVault_emits() public {
        address v = factory.predictVault(address(this), key, CURATOR, 2000, 50, 60, 0);
        vm.expectEmit(address(factory));
        emit NetVaultFactory.VaultCreated(v, vm.computeCreateAddress(v, 1), key.toId(), CURATOR);
        _create(0);
    }

    function test_createVault_wrongHook_reverts() public {
        PoolKey memory k = key;
        k.hooks = IHooks(address(0x1234));
        vm.expectRevert(NetVaultFactory.WrongHook.selector);
        factory.createVault(k, CURATOR, 2000, -2000, 2000, 50, 50, 0);
    }

    function test_createVault_nativeUnsupported() public {
        PoolKey memory k = key;
        k.currency0 = Currency.wrap(address(0));
        vm.expectRevert(NetVault.NativeUnsupported.selector);
        factory.createVault(k, CURATOR, 2000, -2000, 2000, 50, 50, 0);
    }

    function test_createVault_perfTooHigh() public {
        uint16 bad = hook.MAX_PERF_BPS() + 1;
        vm.expectRevert(abi.encodeWithSelector(NetHook.PerfTooHigh.selector, bad));
        factory.createVault(key, CURATOR, bad, -2000, 2000, 50, 50, 0);
    }

    function test_initialize_idMismatch_reverts() public {
        bytes memory args = abi.encodePacked(
            CURATOR,
            bytes32(uint256(1)),
            Currency.unwrap(key.currency0),
            Currency.unwrap(key.currency1),
            key.fee,
            key.tickSpacing,
            uint16(2000),
            uint16(50),
            uint16(60)
        );
        NetVault v = NetVault(LibClone.clone(address(vaultImpl), args));
        vm.expectRevert(NetVault.BadPoolId.selector);
        v.initialize(-2000, 2000);
    }

    function test_domainSeparator_perClone() public {
        NetVault a = _create(bytes32(uint256(1)));
        NetVault b = _create(bytes32(uint256(2)));
        assertTrue(a.DOMAIN_SEPARATOR() != b.DOMAIN_SEPARATOR());
        assertTrue(a.DOMAIN_SEPARATOR() != vaultImpl.DOMAIN_SEPARATOR());
    }

    function test_gas_createVault() public {
        uint256 g = gasleft();
        _create(0);
        g -= gasleft();
        emit log_named_uint("createVault gas", g);
        assertLt(g, 350_000);
    }
}
