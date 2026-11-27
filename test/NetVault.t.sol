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
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetMath} from "../src/libraries/NetMath.sol";
import {NetRef} from "./utils/NetRef.sol";

contract NetVaultTest is Test, Deployers {
    using NetRef for NetRef.Lp;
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
            swap(key, false, 4e19, ""); // exact output: buy the token0 back, so the price returns at any level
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

    // ---------------------------------------------------------------- 3a-2: accounts vs the reference model

    bytes32 constant SALT_H = bytes32(uint256(9));

    /// @dev ALICE's account in the reference model (test/utils/NetRef.sol): built from pool state and the
    ///      hook's meter views only, independent of NetVault.
    NetRef.Lp refA;

    function _ctx() internal view returns (NetRef.Ctx memory) {
        return NetRef.Ctx({manager: manager, hook: hook, id: id, perfBps: 2000});
    }

    /// @dev Deposit `a` into the vault (ALICE) and open the same account in the reference model: the
    ///      liquidity the deposit minted on [VLO, VHI) and the principal ALICE paid.
    ///      Cross-check while the hook still keeps accounts (#17 removes this): also add the same liquidity
    ///      on the same range as a direct hook-accounted position, in the same block; returns its key.
    function _twin(uint256 a) internal returns (bytes32 pkH) {
        (uint256 b0, uint256 b1) = _bal(ALICE);
        uint128 l0 = manager.getPositionLiquidity(id, vault.positionKey());
        _deposit(ALICE, a, a);
        uint128 l = manager.getPositionLiquidity(id, vault.positionKey()) - l0;
        (uint256 a0, uint256 a1) = _bal(ALICE);
        refA.deposit(_ctx(), VLO, VHI, l, b0 - a0, b1 - a1);

        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: VLO, tickUpper: VHI, liquidityDelta: int256(uint256(l)), salt: SALT_H}),
            abi.encodePacked(bytes1(0x01), abi.encode(CURATOR, uint16(2000)))
        );
        pkH = Position.calculatePositionKey(address(modifyLiquidityRouter), VLO, VHI, SALT_H);
    }

    /// @dev The vault books what the reference model books for ALICE; the reference agrees with the
    ///      hook-accounted twin (cross-check, removed with the twin in #17).
    function _assertTwin(bytes32 pkH, uint256 tol) internal view {
        (int256 vc, int256 vf) = vault.pendingNet(ALICE);
        (int256 rc, int256 rf) = refA.net(_ctx());
        assertApproxEqAbs(vc, rc, tol, "netC vault == reference");
        assertApproxEqAbs(vf, rf, tol, "netF vault == reference");
        (int256 hc, int256 hf) = hook.pendingNet(id, pkH);
        assertApproxEqAbs(rc, hc, tol, "netC reference == hook twin");
        assertApproxEqAbs(rf, hf, tol, "netF reference == hook twin");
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

    /// @dev Differential (spec §4 item 5/6): a one-LP vault books exactly what the reference model books
    ///      for the same liquidity on the same range, under random flow, including vault syncs mid-way.
    function testFuzz_twin_matchesReference(uint256 seed) public {
        bytes32 pkH = _twin(1e20);
        uint256 n = bound(seed % 1000, 3, 15);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            _step(uint32(seed % 1500), amt);
            if ((seed >> 200) % 2 == 0) swap(key, amt < 0, -(amt > 0 ? amt : -amt), "");
            if ((seed >> 210) % 4 == 0) {
                // A vault sync mid-way values the fees collected so far at the P̂ of that moment; make
                // the reference (and the hook twin) crystallise at the same moment. The twin removes a
                // negligible 1e9 of L: the test router asserts that a removal returns tokens.
                _deposit(BOB, 1e10, 1e10);
                refA.checkpoint(_ctx());
                modifyLiquidityRouter.modifyLiquidity(
                    key, ModifyLiquidityParams({tickLower: VLO, tickUpper: VHI, liquidityDelta: -1e9, salt: SALT_H}), ""
                );
            }
        }
        _step(1, 0);
        // BOB's shares are priced at P̂ while his liquidity enters at the live price, which moves ALICE's
        // part of L by (BOB's fraction ≈ 1e-10) × (P̂ vs live gap): far below 1e-9 of the flows. The
        // reference keeps ALICE's minted L; the twin loses 1e9 of L per sync: both inside the same bound.
        _assertTwin(pkH, 1e9);
    }

    // ---------------------------------------------------------------- 3a-3: exit fee

    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 s,) = hook.closeState(id);
        return NetMath.value0(a0, s, false) + a1;
    }

    /// @dev Withdraw and return (LP received, curator received), token1 at P̂.
    function _exit(address who, uint256 shares) internal returns (uint256 lpValue, uint256 feeValue) {
        (uint256 c0, uint256 c1) = _bal(CURATOR);
        (uint256 o0, uint256 o1) = _withdraw(who, shares);
        (uint256 c0b, uint256 c1b) = _bal(CURATOR);
        lpValue = _value(o0, o1);
        feeValue = _value(c0b - c0, c1b - c1);
    }

    function test_exit_sameBlock_paysZero() public {
        _noise(5, 30); // some rate
        _step(W, 0);
        vm.roll(block.number + 1);
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        (uint256 lp, uint256 f) = _exit(ALICE, sh);
        assertEq(f, 0);
        assertGt(lp, 0);
        assertEq(vault.getLp(ALICE).entryTs, 0, "account closed");
    }

    function test_exit_neverInRange_paysZero() public {
        NetVault v2 = new NetVault(manager, hook, key, CURATOR, 3000, 20000, 22000);
        vm.startPrank(ALICE);
        MockERC20(Currency.unwrap(currency0)).approve(address(v2), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(v2), type(uint256).max);
        uint256 sh = v2.deposit(1e20, 0, 0);
        vm.stopPrank();
        _step(3600, 0);
        _noise(20, 30);
        _step(W, 0);
        _step(1, 0);
        (uint256 c0, uint256 c1) = _bal(CURATOR);
        vm.prank(ALICE);
        v2.withdraw(sh, ALICE);
        (uint256 c0b, uint256 c1b) = _bal(CURATOR);
        assertEq(c0b, c0);
        assertEq(c1b, c1);
    }

    /// @dev Noise flow: the vault charges what the reference model charges, within bounds; the reference
    ///      charges what the hook charges a twin position (cross-check, removed with the twin in #17).
    function test_exit_win_matchesReference() public {
        bytes32 pkH = _twin(1e20);
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0);
        uint256 sh = vault.balanceOf(ALICE);
        (uint256 want, int256 excess, int256 h) = vault.previewExitFee(ALICE, sh);
        assertGt(excess, 0, "beats benchmark");
        assertGt(h, 0, "beats HODL");
        assertGt(want, 0);
        // Read the reference before the exit: a vault's last removal can clear the range's ticks.
        (uint256 refFee, int256 refExcess, int256 refH) = refA.exitFee(_ctx(), refA.l);
        assertApproxEqAbs(excess, refExcess, 4, "excess vault == reference");
        assertApproxEqAbs(h, refH, 4, "H vault == reference");
        (, uint256 fee) = _exit(ALICE, sh);
        assertApproxEqAbs(fee, refFee, 8, "vault fee == reference fee");
        assertLe(fee, want, "never above the rule");
        assertApproxEqAbs(fee, want, 3, "split loses only rounding");
        assertLe(fee * 10_000, 2000 * uint256(h), "fee <= PERF * H");

        // Cross-check, hook twin: same liquidity, range, flow; fee paid as ERC6909 claims.
        uint256 hc0 = manager.balanceOf(CURATOR, currency0.toId());
        uint256 hc1 = manager.balanceOf(CURATOR, currency1.toId());
        uint128 lH = manager.getPositionLiquidity(id, pkH);
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: VLO, tickUpper: VHI, liquidityDelta: -int256(uint256(lH)), salt: SALT_H}),
            ""
        );
        uint256 hookFee = _value(
            manager.balanceOf(CURATOR, currency0.toId()) - hc0, manager.balanceOf(CURATOR, currency1.toId()) - hc1
        );
        assertApproxEqAbs(refFee, hookFee, 8, "reference fee == hook fee");
    }

    function test_exit_loss_paysZero() public {
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        _step(3600, 0);
        _step(5, -6e20); // big move up, held
        _step(3 * W, 0);
        _step(1, 0);
        (uint256 want, int256 excess, int256 h) = vault.previewExitFee(ALICE, sh);
        assertEq(want, 0);
        assertTrue(excess <= 0 || h <= 0);
        (, uint256 fee) = _exit(ALICE, sh);
        assertEq(fee, 0);
    }

    function test_exit_partialEqualsFull() public {
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        _step(3600, 0);
        _noise(30, 60);
        _step(W, 0);
        _step(1, 0);
        uint256 snap = vm.snapshotState();
        (, uint256 full) = _exit(ALICE, sh);
        vm.revertToState(snap);
        (, uint256 half1) = _exit(ALICE, sh / 2);
        assertGt(vault.getLp(ALICE).entryTs, 0, "account kept");
        (, uint256 half2) = _exit(ALICE, vault.balanceOf(ALICE));
        assertGt(full, 0);
        assertApproxEqRel(half1 + half2, full, 1e12, "partial == full");
    }

    /// @dev Per-LP H: a late entrant who only saw a loss pays nothing, while the early LP, who also
    ///      earned the earlier fees, is charged on its own account.
    function test_exit_lateEntrant_ownH() public {
        uint256 sa = _deposit(ALICE, 1e20, 1e20);
        _step(3600, 0);
        _noise(100, 60); // ALICE alone earns fees
        _step(W, 0);
        _step(1, 0);
        uint256 sb = _deposit(BOB, 1e20, 1e20);
        _step(3600, 0);
        _step(5, -8e19); // a move both hold through
        _step(2 * W, 0);
        _step(1, 0);
        (uint256 wantA,, int256 hA) = vault.previewExitFee(ALICE, sa);
        (uint256 wantB,, int256 hB) = vault.previewExitFee(BOB, sb);
        assertGt(hA, hB, "ALICE's H includes her earlier fees");
        assertLe(hB, 0, "BOB lost vs HODL");
        assertEq(wantB, 0);
        (, uint256 feeB) = _exit(BOB, sb);
        assertEq(feeB, 0, "late entrant pays nothing");
        (, uint256 feeA) = _exit(ALICE, sa);
        assertLe(feeA, wantA);
        if (hA > 0) assertLe(feeA * 10_000, 2000 * uint256(hA));
    }

    /// @dev Random flow, two LPs, random exit fraction: the vault charges exactly the previewed rule,
    ///      never more than PERF·φ·max(H, 0), never more than withdrawn.
    function testFuzz_exit_rule(uint256 seed, uint256 frac) public {
        _deposit(ALICE, 1e20, 1e20);
        uint256 n = bound(seed % 1000, 3, 15);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            _step(uint32(seed % 1500), amt);
            if ((seed >> 200) % 2 == 0) swap(key, amt < 0, -(amt > 0 ? amt : -amt), "");
            if (i == n / 2) _deposit(BOB, 5e19, 5e19);
        }
        _step(1, 0);
        address who = seed % 2 == 0 ? ALICE : BOB;
        uint256 sh = vault.balanceOf(who);
        uint256 shares = bound(frac, 1, sh);
        (uint256 want,, int256 h) = vault.previewExitFee(who, shares);
        (uint256 lp, uint256 fee) = _exit(who, shares);
        assertLe(fee, want);
        if (want > 0) assertApproxEqAbs(fee, want, 3);
        if (h <= 0) assertEq(fee, 0);
        else assertLe(fee * 10_000 * sh, 2000 * uint256(h) * shares + sh * 10_000);
        if (shares > 1e9) assertGt(lp, 0);
    }

    // ---------------------------------------------------------------- 3a-4: rebalance

    function _rebalance(int24 lo, int24 hi, bool zfo, int256 amt) internal returns (uint256 cost) {
        SwapParams memory sp = SwapParams({
            zeroForOne: zfo,
            amountSpecified: amt,
            sqrtPriceLimitX96: zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        vm.prank(CURATOR);
        cost = vault.rebalance(lo, hi, sp);
    }

    function test_rebalance_onlyCurator() public {
        _deposit(ALICE, 1e20, 1e20);
        SwapParams memory sp;
        vm.prank(ALICE);
        vm.expectRevert(NetVault.NotCurator.selector);
        vault.rebalance(-1000, 1000, sp);
    }

    /// @dev The swap's loss at P̂ is booked to the curator side exactly; ranges re-register; ℓ_f fixed.
    function test_rebalance_booksSwapCost_movesRange() public {
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        bytes32 pkOld = vault.positionKey();
        _step(3600, 0);
        _noise(5, 60);
        _step(W, 0);
        _step(1, 0);
        uint128 lF = vault.getLp(ALICE).lF;
        NetVault.Totals memory t0 = vault.pendingTotals(ALICE);
        uint256 cost = _rebalance(-1000, 1400, true, -2e19); // sell 2e19 token0
        assertGt(cost, 0, "swap fee + impact cost at P-hat");
        assertLt(cost, 2e19 / 20, "bounded: fee + impact on the remaining depth");
        assertFalse(hook.registered(id, pkOld), "old range deregistered");
        assertTrue(hook.registered(id, vault.positionKey()), "new range registered");
        assertEq(hook.rangesOf(id, address(vault)), 1, "a roll uses one cap slot");
        assertEq(vault.tickLower(), -1000);
        assertEq(vault.tickUpper(), 1400);
        assertGt(vault.liquidity(), 0);
        NetVault.Totals memory t1 = vault.pendingTotals(ALICE);
        assertApproxEqAbs(t1.costC, t0.costC + cost, 2, "cost booked to the LP");
        assertEq(vault.getLp(ALICE).lF, lF, "benchmark not resized");
        assertGe(t1.feeF, t0.feeF, "benchmark earns the swap's fees too");
        // Withdraw still works on the new range.
        (uint256 o0, uint256 o1) = _withdraw(ALICE, sh);
        assertGt(o0 + o1, 0);
        assertEq(vault.totalSupply(), 0);
    }

    /// @dev Spec §2.5 roll option: the curator loses on range A, rolls to range B and wins there. A
    ///      per-position account opened on B (phase 2) charges B's win alone; the vault's per-LP account
    ///      nets A's loss first, so it charges less (here: nothing).
    function test_rebalance_rollGaming_perLpBeatsPerPosition() public {
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        _step(3600, 0);
        _step(5, -4e20); // big move up: range A takes LVR and IL
        _step(3 * W, 0);
        _step(1, 0);
        (, int24 tick,,) = manager.getSlot0(id);
        int24 lo = ((tick - 1500) / 10) * 10;
        int24 hi = ((tick + 1500) / 10) * 10;
        _rebalance(lo, hi, false, -int256(1e18)); // small swap, roll to range B around the new price
        // Phase-2 comparison: a hook-accounted position opened on B now, same liquidity.
        uint128 lB = vault.liquidity();
        bytes32 salt = bytes32(uint256(11));
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: int256(uint256(lB)), salt: salt}),
            abi.encodePacked(bytes1(0x01), abi.encode(CURATOR, uint16(2000)))
        );
        _step(3600, 0);
        _noise(60, 60); // B wins on fees
        _step(W, 0);
        _step(1, 0);

        (, uint256 vaultFee) = _exit(ALICE, sh);
        uint256 hc0 = manager.balanceOf(CURATOR, currency0.toId());
        uint256 hc1 = manager.balanceOf(CURATOR, currency1.toId());
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: -int256(uint256(lB)), salt: salt}),
            ""
        );
        uint256 perPositionFee = _value(
            manager.balanceOf(CURATOR, currency0.toId()) - hc0, manager.balanceOf(CURATOR, currency1.toId()) - hc1
        );
        assertGt(perPositionFee, 0, "per-position account charges B's win");
        assertLt(vaultFee, perPositionFee, "per-LP account nets A's loss");
        assertEq(vaultFee, 0);
    }
}
