// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

contract NetVaultTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;
    using CurrencyLibrary for Currency;

    NetHook hook;
    NetVault vault;
    PoolId id;
    uint32 constant W = 600;
    int24 constant VLO = -2000;
    int24 constant VHI = 2000;
    address constant CURATOR = address(0xC0FFEE);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        ) ^ (0x4444 << 144);
        deployCodeTo("NetHook.sol:NetHook", abi.encode(manager, uint128(1)), address(flags));
        hook = NetHook(address(flags));

        vm.warp(1_700_000_123);
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), 500, SQRT_PRICE_1_1);
        id = key.toId();
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e21, salt: 0}), ""
        );

        vault = new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI);
        _fund(ALICE);
        _fund(BOB);
    }

    // ---------------------------------------------------------------- helpers

    function _fund(address who) internal {
        MockERC20(Currency.unwrap(currency0)).transfer(who, 1e24);
        MockERC20(Currency.unwrap(currency1)).transfer(who, 1e24);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(vault), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _bal(address who) internal view returns (uint256 b0, uint256 b1) {
        b0 = currency0.balanceOf(who);
        b1 = currency1.balanceOf(who);
    }

    function _deposit(address who, uint256 a0, uint256 a1) internal returns (uint256 shares) {
        vm.prank(who);
        shares = vault.deposit(a0, a1, 0);
    }

    function _withdraw(address who, uint256 shares) internal returns (uint256 o0, uint256 o1) {
        vm.prank(who);
        (o0, o1) = vault.withdraw(shares, who);
    }

    function _step(uint32 dt, int256 amount) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + dt);
        if (amount != 0) swap(key, amount > 0, -(amount > 0 ? amount : -amount), "");
        else {
            modifyLiquidityRouter.modifyLiquidity(
                key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 0, salt: 0}), ""
            );
        }
    }

    function _noise(uint256 rounds, uint32 dt) internal {
        for (uint256 i; i < rounds; i++) {
            _step(dt, 4e19);
            swap(key, false, -4e19, "");
        }
    }

    // ---------------------------------------------------------------- skeleton

    function test_vault_registersMeterOnly() public {
        _deposit(ALICE, 1e20, 1e20);
        bytes32 pk = vault.positionKey();
        assertTrue(hook.registered(id, pk), "registered with the meter");
        assertEq(hook.getAccount(id, pk).curator, address(0), "no hook account");
        assertGt(vault.liquidity(), 0);
    }

    function test_vault_roundTrip_sameBlock() public {
        (uint256 b0, uint256 b1) = _bal(ALICE);
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        assertEq(vault.balanceOf(ALICE), sh);
        _withdraw(ALICE, sh);
        (uint256 a0, uint256 a1) = _bal(ALICE);
        assertApproxEqAbs(a0, b0, 2, "token0 back");
        assertApproxEqAbs(a1, b1, 2, "token1 back");
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.liquidity(), 0);
        assertFalse(hook.registered(id, vault.positionKey()), "deregistered when empty");
    }

    function test_vault_sharesNonTransferable() public {
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        vm.prank(ALICE);
        vm.expectRevert(NetVault.NonTransferable.selector);
        vault.transfer(BOB, sh);
    }

    function test_vault_feesCollectedToIdle() public {
        _deposit(ALICE, 1e20, 1e20);
        _noise(5, 30);
        assertEq(vault.idle0() + vault.idle1(), 0);
        _step(1, 0);
        _deposit(BOB, 1e18, 1e18); // sync pokes the position
        assertGt(vault.idle0() + vault.idle1(), 0, "fees collected");
    }

    /// @dev Equal deposits in one block get equal shares; later deposits are priced at vault value.
    function test_vault_twoLps_proRata() public {
        uint256 sa = _deposit(ALICE, 1e20, 1e20);
        uint256 sb = _deposit(BOB, 1e20, 1e20);
        assertApproxEqRel(sa, sb, 1e12); // P̂ vs live marking
        _noise(10, 30);
        _step(1, 0);
        uint256 v = vault.totalValue();
        (uint160 s,) = hook.closeState(id);
        uint256 vA = v * sa / vault.totalSupply();
        (uint256 b0, uint256 b1) = _bal(ALICE);
        _withdraw(ALICE, sa);
        (uint256 a0, uint256 a1) = _bal(ALICE);
        uint256 got = NetMath.value0(a0 - b0, s, false) + (a1 - b1);
        assertApproxEqRel(got, vA, 1e15, "half the vault"); // live vs P̂ marking, unsynced fees
    }

    // ---------------------------------------------------------------- 3a-2: accounts vs the hook

    bytes32 constant SALT_H = bytes32(uint256(9));

    /// @dev Deposit `a` into the vault (ALICE) and add the same liquidity on the same range as a direct
    ///      hook-accounted position, in the same block.
    function _twin(uint256 a) internal returns (bytes32 pkH) {
        _deposit(ALICE, a, a);
        uint128 l = vault.liquidity();
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: VLO, tickUpper: VHI, liquidityDelta: int256(uint256(l)), salt: SALT_H}),
            abi.encodePacked(bytes1(0x01), abi.encode(CURATOR, uint16(2000)))
        );
        pkH = Position.calculatePositionKey(address(modifyLiquidityRouter), VLO, VHI, SALT_H);
    }

    function _assertTwin(bytes32 pkH, uint256 tol) internal view {
        (int256 vc, int256 vf) = vault.pendingNet(ALICE);
        (int256 hc, int256 hf) = hook.pendingNet(id, pkH);
        assertApproxEqAbs(vc, hc, tol, "netC vault == hook");
        assertApproxEqAbs(vf, hf, tol, "netF vault == hook");
    }

    function test_account_opensOnDeposit() public {
        _deposit(ALICE, 1e20, 1e20);
        NetVault.Lp memory p = vault.getLp(ALICE);
        assertEq(p.entryTs, block.timestamp);
        assertGt(p.lF, 0);
        assertGt(p.x0Dep, 0);
        assertGt(p.y0Dep, 0);
        (int256 c, int256 f) = vault.pendingNet(ALICE);
        assertEq(c, 0);
        assertEq(f, 0);
    }

    function test_twin_shortHold() public {
        bytes32 pkH = _twin(1e20);
        _noise(5, 30);
        _step(W, 3e19);
        _step(1, 0);
        _assertTwin(pkH, 4);
    }

    function test_twin_longHold() public {
        bytes32 pkH = _twin(1e20);
        _step(3600, 0);
        _noise(20, 60);
        _step(W, -5e19);
        _step(W, 0);
        _step(1, 0);
        (int256 vc,) = vault.pendingNet(ALICE);
        assertTrue(vc != 0);
        _assertTwin(pkH, 4);
    }

    /// @dev Differential (spec §4 item 5/6): a one-LP vault books exactly what the hook books for the
    ///      same liquidity on the same range, under random flow, including vault syncs mid-way.
    function testFuzz_twin_matchesHook(uint256 seed) public {
        bytes32 pkH = _twin(1e20);
        uint256 n = bound(seed % 1000, 3, 15);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            _step(uint32(seed % 1500), amt);
            if ((seed >> 200) % 2 == 0) swap(key, amt < 0, -(amt > 0 ? amt : -amt), "");
            if ((seed >> 210) % 4 == 0) {
                // A vault sync mid-way values the fees collected so far at the P̂ of that moment; make
                // the hook twin crystallise at the same moment (remove 1 unit of L).
                _deposit(BOB, 1e10, 1e10);
                modifyLiquidityRouter.modifyLiquidity(
                    key, ModifyLiquidityParams({tickLower: VLO, tickUpper: VHI, liquidityDelta: -1, salt: SALT_H}), ""
                );
            }
        }
        _step(1, 0);
        // BOB's shares are priced at P̂ while his liquidity enters at the live price, which moves ALICE's
        // part of L by (BOB's fraction ≈ 1e-10) × (P̂ vs live gap): far below 1e-9 of the flows.
        _assertTwin(pkH, 1e9);
    }
}
