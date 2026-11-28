// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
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
    uint16 constant REBAL_BPS = 50; // MAX_REBAL_COST_BPS default
    uint16 constant DRIFT_BPS = 50; // MAX_DRIFT_BPS default
    uint32 constant WINDOW = 1 days; // REBAL_WINDOW default
    uint16 constant WINDOW_BPS = 200; // MAX_REBAL_WINDOW_BPS default
    uint32 constant INTERVAL = 1 hours; // MIN_REBAL_INTERVAL default
    address constant CURATOR = address(0xC0FFEE);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
        ) ^ (0x4444 << 144);
        deployCodeTo("NetHook.sol:NetHook", abi.encode(manager, uint128(1)), address(flags));
        hook = NetHook(address(flags));

        vm.warp(1_700_000_123);
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), 500, SQRT_PRICE_1_1);
        id = key.toId();
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e21, salt: 0}), ""
        );

        vault = _newVault(2000, VLO, VHI, REBAL_BPS, DRIFT_BPS);
        _fund(ALICE);
        _fund(BOB);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev A vault on `key` with the default rebalance window, window cap and cooldown.
    function _newVault(uint16 perf, int24 lo, int24 hi, uint16 rebalBps, uint16 driftBps) internal returns (NetVault) {
        return
            new NetVault(manager, hook, key, CURATOR, perf, lo, hi, rebalBps, driftBps, WINDOW, WINDOW_BPS, INTERVAL);
    }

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

    /// @dev Exact |p/P̂ − 1| ≤ bps on the squares of the live and P̂ sqrt prices (independent of the vault's
    ///      sqrt-form check).
    function _withinDrift(uint256 bps) internal view returns (bool) {
        (uint160 s,,,) = manager.getSlot0(id);
        uint160 h = _sHat();
        uint256 p = uint256(s) * s * 10_000;
        uint256 q = uint256(h) * h;
        return p <= q * (10_000 + bps) && p >= q * (10_000 - bps);
    }

    /// @dev Swap the live price to exactly `target` (in the same block P̂ does not move).
    function _moveTo(uint160 target) internal {
        (uint160 s,,,) = manager.getSlot0(id);
        if (s == target) return;
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: s > target, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev #24: deposit and withdraw revert when the live price is more than MAX_DRIFT_BPS from P̂. Scenario
    ///      tests that move the price with one-sided swaps bring it back to P̂ before a vault action: one more
    ///      swap, seen by the vault and the reference model alike.
    function _align() internal {
        if (!_withinDrift(DRIFT_BPS)) _moveTo(_sHat());
    }

    function _sHat() internal view returns (uint160 h) {
        (h,) = hook.closeState(id);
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
        assertEq(hook.registrant(id, pk), address(vault), "the vault is the registrant");
        assertEq(hook.rangesOf(id, address(vault)), 1);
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

    /// @dev ALICE's account in the reference model (test/utils/NetRef.sol): built from pool state and the
    ///      hook's meter views only, independent of NetVault.
    NetRef.Lp refA;

    function _ctx() internal view returns (NetRef.Ctx memory) {
        return NetRef.Ctx({manager: manager, hook: hook, id: id, perfBps: 2000});
    }

    /// @dev Deposit `a` into the vault (ALICE) and open the same account in the reference model: the
    ///      liquidity the deposit minted on [VLO, VHI) and the principal ALICE paid.
    function _twin(uint256 a) internal {
        (uint256 b0, uint256 b1) = _bal(ALICE);
        uint128 l0 = manager.getPositionLiquidity(id, vault.positionKey());
        _deposit(ALICE, a, a);
        uint128 l = manager.getPositionLiquidity(id, vault.positionKey()) - l0;
        (uint256 a0, uint256 a1) = _bal(ALICE);
        refA.deposit(_ctx(), VLO, VHI, l, b0 - a0, b1 - a1);
    }

    /// @dev The vault books what the reference model books for ALICE.
    function _assertTwin(uint256 tol) internal view {
        (int256 vc, int256 vf) = vault.accountant().pendingNet(ALICE);
        (int256 rc, int256 rf) = refA.net(_ctx());
        assertApproxEqAbs(vc, rc, tol, "netC vault == reference");
        assertApproxEqAbs(vf, rf, tol, "netF vault == reference");
    }

    function test_account_opensOnDeposit() public {
        _deposit(ALICE, 1e20, 1e20);
        NetAccountant.Lp memory p = vault.accountant().getLp(ALICE);
        assertEq(p.entryTs, block.timestamp);
        assertGt(p.lF, 0);
        assertGt(p.x0Dep, 0);
        assertGt(p.y0Dep, 0);
        (int256 c, int256 f) = vault.accountant().pendingNet(ALICE);
        assertEq(c, 0);
        assertEq(f, 0);
    }

    function test_twin_shortHold() public {
        _twin(1e20);
        _noise(5, 30);
        _step(W, 3e19);
        _step(1, 0);
        _assertTwin(4);
    }

    function test_twin_longHold() public {
        _twin(1e20);
        _step(3600, 0);
        _noise(20, 60);
        _step(W, -5e19);
        _step(W, 0);
        _step(1, 0);
        (int256 vc,) = vault.accountant().pendingNet(ALICE);
        assertTrue(vc != 0);
        _assertTwin(4);
    }

    /// @dev Differential (spec §4 item 5/6): a one-LP vault books exactly what the reference model books
    ///      for the same liquidity on the same range, under random flow, including vault syncs mid-way.
    function testFuzz_twin_matchesReference(uint256 seed) public {
        _twin(1e20);
        uint256 n = bound(seed % 1000, 3, 15);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            _step(uint32(seed % 1500), amt);
            if ((seed >> 200) % 2 == 0) swap(key, amt < 0, -(amt > 0 ? amt : -amt), "");
            if ((seed >> 210) % 4 == 0) {
                // A vault sync mid-way values the fees collected so far at the P̂ of that moment; make
                // the reference crystallise at the same moment.
                _align();
                _deposit(BOB, 1e10, 1e10);
                refA.checkpoint(_ctx());
            }
        }
        _step(1, 0);
        // BOB's shares are priced at P̂ while his liquidity enters at the live price, which moves ALICE's
        // part of L by (BOB's fraction ≈ 1e-10) × (P̂ vs live gap): far below 1e-9 of the flows. The
        // reference keeps ALICE's minted L.
        _assertTwin(1e9);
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
        assertEq(vault.accountant().getLp(ALICE).entryTs, 0, "account closed");
    }

    function test_exit_neverInRange_paysZero() public {
        NetVault v2 = _newVault(3000, 20000, 22000, REBAL_BPS, DRIFT_BPS);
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

    /// @dev Noise flow: the vault charges what the reference model charges, within bounds.
    function test_exit_win_matchesReference() public {
        _twin(1e20);
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0);
        uint256 sh = vault.balanceOf(ALICE);
        (uint256 want, int256 excess, int256 h) = vault.accountant().previewExitFee(ALICE, sh);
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
    }

    function test_exit_loss_paysZero() public {
        uint256 sh = _deposit(ALICE, 1e20, 1e20);
        _step(3600, 0);
        _step(5, -6e20); // big move up, held
        _step(3 * W, 0);
        _step(1, 0);
        (uint256 want, int256 excess, int256 h) = vault.accountant().previewExitFee(ALICE, sh);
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
        assertGt(vault.accountant().getLp(ALICE).entryTs, 0, "account kept");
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
        (uint256 wantA,, int256 hA) = vault.accountant().previewExitFee(ALICE, sa);
        (uint256 wantB,, int256 hB) = vault.accountant().previewExitFee(BOB, sb);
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
            if (i == n / 2) {
                _align();
                _deposit(BOB, 5e19, 5e19);
            }
        }
        _step(1, 0);
        _align();
        address who = seed % 2 == 0 ? ALICE : BOB;
        uint256 sh = vault.balanceOf(who);
        uint256 shares = bound(frac, 1, sh);
        (uint256 want,, int256 h) = vault.accountant().previewExitFee(who, shares);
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
        uint128 lF = vault.accountant().getLp(ALICE).lF;
        NetAccountant.Totals memory t0 = vault.accountant().pendingTotals(ALICE);
        uint256 cost = _rebalance(-1000, 1400, true, -2e19); // sell 2e19 token0
        assertGt(cost, 0, "swap fee + impact cost at P-hat");
        assertLt(cost, 2e19 / 20, "bounded: fee + impact on the remaining depth");
        assertFalse(hook.registered(id, pkOld), "old range deregistered");
        assertTrue(hook.registered(id, vault.positionKey()), "new range registered");
        assertEq(hook.rangesOf(id, address(vault)), 1, "a roll uses one cap slot");
        assertEq(vault.tickLower(), -1000);
        assertEq(vault.tickUpper(), 1400);
        assertGt(vault.liquidity(), 0);
        NetAccountant.Totals memory t1 = vault.accountant().pendingTotals(ALICE);
        assertApproxEqAbs(t1.costC, t0.costC + cost, 2, "cost booked to the LP");
        assertEq(vault.accountant().getLp(ALICE).lF, lF, "benchmark not resized");
        assertGe(t1.feeF, t0.feeF, "benchmark earns the swap's fees too");
        // Withdraw still works on the new range (once the live price, moved by the swap, is back at P̂).
        _align();
        (uint256 o0, uint256 o1) = _withdraw(ALICE, sh);
        assertGt(o0 + o1, 0);
        assertEq(vault.totalSupply(), 0);
    }

    /// @dev Spec §2.5 roll option: the curator loses on range A, rolls to range B and wins there. A
    ///      per-position account opened on B (the phase-2 hook rule, here the reference model on a direct
    ///      position) charges B's win alone; the vault's per-LP account nets A's loss first, so it charges
    ///      less (here: nothing).
    NetRef.Lp refB;
    bytes32 constant SALT_B = bytes32(uint256(11));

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
        // Per-position comparison: a direct position opened on B now, same liquidity, accounted by the
        // reference model from its own entry (what a phase-2 hook account did).
        uint128 lB = vault.liquidity();
        BalanceDelta dB = modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: int256(uint256(lB)), salt: SALT_B}),
            ""
        );
        refB.deposit(_ctx(), lo, hi, lB, uint256(int256(-dB.amount0())), uint256(int256(-dB.amount1())));
        _step(3600, 0);
        _noise(60, 60); // B wins on fees
        _step(W, 0);
        _step(1, 0);

        (uint256 perPositionFee,,) = refB.exitFee(_ctx(), refB.l);
        (, uint256 vaultFee) = _exit(ALICE, sh);
        assertGt(perPositionFee, 0, "per-position account charges B's win");
        assertLt(vaultFee, perPositionFee, "per-LP account nets A's loss");
        assertEq(vaultFee, 0);
    }

    // ---------------------------------------------------------------- #23: rebalance cost cap

    /// @dev Swap the vault's runtime for one built with cap `bps` (the cap is an immutable; storage stays).
    ///      The new runtime's `accountant` immutable is pointed back at the vault's own accountant (#32).
    function _setCap(uint16 bps) internal {
        _setCaps(bps, WINDOW_BPS);
    }

    /// @dev `_setCap` with the window cap `windowBps` too.
    function _setCaps(uint16 bps, uint16 windowBps) internal {
        address acc = address(vault.accountant());
        NetVault tmp =
            new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, bps, DRIFT_BPS, WINDOW, windowBps, INTERVAL);
        bytes memory code = address(tmp).code;
        bytes20 from = bytes20(address(tmp.accountant()));
        uint256 hits;
        for (uint256 i; i + 20 <= code.length; i++) {
            bytes20 w;
            assembly {
                w := mload(add(add(code, 32), i))
            }
            if (w != from) continue;
            for (uint256 j; j < 20; j++) {
                code[i + j] = bytes20(acc)[j];
            }
            hits++;
        }
        assertGt(hits, 0, "accountant immutable patched");
        vm.etch(address(vault), code);
        assertEq(vault.MAX_REBAL_COST_BPS(), bps);
        assertEq(vault.MAX_REBAL_WINDOW_BPS(), windowBps);
        assertEq(address(vault.accountant()), acc);
    }

    /// @dev Rebalance to [lo, hi) selling `amt` token0; on a cap revert return the error's (cost, value).
    function _tryRebalance(int24 lo, int24 hi, int256 amt) internal returns (bool ok, uint256 c, uint256 v) {
        SwapParams memory sp =
            SwapParams({zeroForOne: true, amountSpecified: amt, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1});
        vm.prank(CURATOR);
        try vault.rebalance(lo, hi, sp) returns (uint256 cost) {
            return (true, cost, 0);
        } catch (bytes memory e) {
            assertEq(bytes4(e), NetVault.RebalCostTooHigh.selector, "cap error");
            assembly {
                c := mload(add(e, 36))
                v := mload(add(e, 68))
            }
        }
    }

    function test_ctor_rebalCap_bounded() public {
        NetVault v = new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, 1000, DRIFT_BPS, WINDOW, 1000, INTERVAL);
        assertEq(v.MAX_REBAL_COST_BPS(), 1000);
        vm.expectRevert(abi.encodeWithSelector(NetVault.RebalCapTooHigh.selector, uint16(1001)));
        _newVault(2000, VLO, VHI, 1001, DRIFT_BPS);
        assertEq(vault.MAX_REBAL_COST_BPS(), 50, "default");
    }

    /// @dev Cap 0 forbids any swap loss, but a roll without a swap costs 0 and passes (cost == cap).
    function test_rebalance_zeroCap_noSwapPasses() public {
        _deposit(ALICE, 1e20, 1e20);
        _step(60, 0);
        _setCap(0);
        (bool ok, uint256 c,) = _tryRebalance(-1000, 1400, 0);
        assertTrue(ok);
        assertEq(c, 0);
        assertEq(vault.tickLower(), -1000);
    }

    /// @dev Boundary: with b = ⌈cost·1e4 / value⌉ the rebalance passes at cap b and reverts at b − 1,
    ///      with the same cost and pre-swap value at P̂ as the cap-0 probe. The passing rebalance books
    ///      the cost to net_c exactly as before.
    function test_rebalance_costCap_boundary() public {
        _deposit(ALICE, 1e20, 1e20);
        _deposit(BOB, 5e19, 5e19);
        _step(3600, 0);
        _noise(5, 60);
        _step(W, 0);
        _step(1, 0);
        uint256 tv = vault.totalValue();

        _setCap(0);
        (bool ok, uint256 cost, uint256 value) = _tryRebalance(-1000, 1400, -2e19);
        assertFalse(ok, "cap 0 reverts on any loss");
        assertGt(cost, 0);
        assertApproxEqRel(value, tv, 1e15, "value at P-hat before the swap (incl. just-collected fees)");
        uint256 b = (cost * 10_000 + value - 1) / value;
        assertGt(b, 1, "boundary above 1 bp");
        assertLe(b, REBAL_BPS, "a normal swap fits the default cap");

        _setCap(uint16(b - 1));
        (bool ok2, uint256 cost2, uint256 value2) = _tryRebalance(-1000, 1400, -2e19);
        assertFalse(ok2, "reverts just below the boundary");
        assertEq(cost2, cost);
        assertEq(value2, value);

        _setCap(uint16(b));
        NetAccountant.Totals memory a0 = vault.accountant().pendingTotals(ALICE);
        NetAccountant.Totals memory b0 = vault.accountant().pendingTotals(BOB);
        (bool ok3, uint256 cost3,) = _tryRebalance(-1000, 1400, -2e19);
        assertTrue(ok3, "passes at the boundary");
        assertEq(cost3, cost, "same swap");
        assertEq(vault.tickLower(), -1000);
        NetAccountant.Totals memory a1 = vault.accountant().pendingTotals(ALICE);
        NetAccountant.Totals memory b1 = vault.accountant().pendingTotals(BOB);
        assertApproxEqAbs(a1.costC + b1.costC - a0.costC - b0.costC, cost, 2, "cost booked to net_c");
        assertApproxEqAbs(
            a1.costC - a0.costC, cost * vault.balanceOf(ALICE) / vault.totalSupply(), 2, "pro rata by shares"
        );
    }

    /// @dev Default cap 50 bp: dumping all idle token0 into the pool loses far more at P̂ and reverts;
    ///      nothing moves.
    function test_rebalance_aboveDefaultCap_reverts() public {
        _deposit(ALICE, 1e20, 1e20);
        _step(60, 0);
        _step(1, 0);
        bytes32 pk = vault.positionKey();
        uint128 l = vault.liquidity();
        (bool ok, uint256 cost, uint256 value) = _tryRebalance(-1000, 1400, -9e19);
        assertFalse(ok);
        assertGt(cost * 10_000, value * REBAL_BPS, "above 50 bp");
        assertEq(vault.positionKey(), pk, "range unchanged");
        assertEq(vault.liquidity(), l);
        assertEq(vault.accountant().pendingTotals(ALICE).costC, 0, "nothing booked");
    }

    // ---------------------------------------------------------------- rebalance guards: drift, cooldown, window

    /// @dev Rebalance to [-1000, 1400) selling `amt` of token0 (`zfo`) or token1; return the revert data.
    function _rebalTry(bool zfo, int256 amt) internal returns (bool ok, uint256 cost, bytes memory err) {
        SwapParams memory sp = SwapParams({
            zeroForOne: zfo,
            amountSpecified: amt,
            sqrtPriceLimitX96: zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        vm.prank(CURATOR);
        try vault.rebalance(-1000, 1400, sp) returns (uint256 c) {
            return (true, c, "");
        } catch (bytes memory e) {
            return (false, 0, e);
        }
    }

    /// @dev The exact (cost, value) a rebalance would book, from a cap-0 probe (reverted, nothing moves);
    ///      leaves the per-call cap at its default and the window cap at `windowBps`.
    function _probeCost(bool zfo, int256 amt, uint16 windowBps) internal returns (uint256 c, uint256 v) {
        _setCaps(0, windowBps);
        (bool ok,, bytes memory e) = _rebalTry(zfo, amt);
        assertFalse(ok, "probe reverts");
        assertEq(bytes4(e), NetVault.RebalCostTooHigh.selector, "probe error");
        assembly {
            c := mload(add(e, 36))
            v := mload(add(e, 68))
        }
        _setCaps(REBAL_BPS, windowBps);
    }

    /// @dev Past the cooldown, with the meter touched and the live price back at P̂.
    function _nextRebal() internal {
        _step(INTERVAL, 0);
        _step(1, 0);
        _align();
    }

    function _bps(uint256 c, uint256 v) internal pure returns (uint256) {
        return (c * 10_000 + v - 1) / v;
    }

    function test_ctor_rebalWindow_bounded() public {
        NetVault v = new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, 50, DRIFT_BPS, 1, 50, 0);
        assertEq(v.MAX_REBAL_WINDOW_BPS(), 50, "window cap = per-call cap");
        assertEq(v.REBAL_WINDOW(), 1);
        assertEq(v.MIN_REBAL_INTERVAL(), 0, "no cooldown");
        v = new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, 50, DRIFT_BPS, WINDOW, 1000, INTERVAL);
        assertEq(v.MAX_REBAL_WINDOW_BPS(), 1000, "at CAP_LIMIT");
        vm.expectRevert(NetVault.RebalWindowBad.selector);
        new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, 50, DRIFT_BPS, WINDOW, 1001, INTERVAL);
        vm.expectRevert(NetVault.RebalWindowBad.selector);
        new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, 50, DRIFT_BPS, WINDOW, 49, INTERVAL);
        vm.expectRevert(NetVault.RebalWindowBad.selector);
        new NetVault(manager, hook, key, CURATOR, 2000, VLO, VHI, 50, DRIFT_BPS, 0, WINDOW_BPS, INTERVAL);
        assertEq(vault.REBAL_WINDOW(), 1 days, "default window");
        assertEq(vault.MAX_REBAL_WINDOW_BPS(), 200, "default window cap");
        assertEq(vault.MIN_REBAL_INTERVAL(), 1 hours, "default cooldown");
    }

    /// @dev Drift gate: the rebalance reverts with `Drift` just outside MAX_DRIFT_BPS of P̂ on either side, and
    ///      passes just inside and at P̂ (same block, so P̂ stays put).
    function test_rebalance_drift_boundary() public {
        _deposit(ALICE, 1e20, 1e20);
        (uint160 up, uint160 dn) = _driftBounds(DRIFT_BPS);
        uint160[5] memory at = [up + 1, dn - 1, up - 1, dn + 1, _sHat()];
        for (uint256 i; i < 5; i++) {
            uint256 snap = vm.snapshotState();
            _moveTo(at[i]);
            bytes32 pk = vault.positionKey();
            (bool ok,, bytes memory e) = _rebalTry(true, 0);
            if (i < 2) {
                assertFalse(ok, "outside the cap");
                assertEq(bytes4(e), NetVault.Drift.selector);
                assertEq(vault.positionKey(), pk, "range unchanged");
            } else {
                assertTrue(ok, "inside the cap");
                assertEq(vault.tickLower(), -1000);
            }
            vm.revertToState(snap);
        }
    }

    /// @dev A one-sided move blocks the rebalance until the live price is back at P̂ (`_align`).
    function test_rebalance_drift_afterMove_thenAlign() public {
        _deposit(ALICE, 1e20, 1e20);
        _step(60, 0);
        swap(key, true, -5e19, ""); // ≈ 10% in p, P̂ unchanged in this block
        (bool ok,, bytes memory e) = _rebalTry(true, -1e19);
        assertFalse(ok);
        assertEq(bytes4(e), NetVault.Drift.selector);
        _align();
        (ok,,) = _rebalTry(true, -1e19);
        assertTrue(ok, "passes at P-hat");
    }

    /// @dev Cooldown: the first rebalance is always allowed; the next reverts `RebalTooSoon(last + interval)`
    ///      one second early and passes at exactly the interval.
    function test_rebalance_cooldown() public {
        _deposit(ALICE, 1e20, 1e20);
        _step(60, 0);
        assertEq(vault.lastRebalTs(), 0);
        (bool ok,,) = _rebalTry(true, 0);
        assertTrue(ok, "first rebalance");
        uint256 t0 = block.timestamp;
        assertEq(vault.lastRebalTs(), t0);
        vm.warp(t0 + INTERVAL - 1);
        bytes memory e;
        (ok,, e) = _rebalTry(true, 0);
        assertFalse(ok, "too soon");
        assertEq(e, abi.encodeWithSelector(NetVault.RebalTooSoon.selector, t0 + INTERVAL));
        vm.warp(t0 + INTERVAL);
        (ok,,) = _rebalTry(true, 0);
        assertTrue(ok, "at exactly the interval");
        assertEq(vault.lastRebalTs(), t0 + INTERVAL);
    }

    /// @dev Default caps: rebalances of ~30 bp each (under the 50 bp per-call cap), one per hour, add up past
    ///      the 200 bp window cap, and the one that would cross it reverts `RebalWindowCapHit` with nothing
    ///      moved. Once the window has rolled (1 day after its first rebalance) the same swap passes and opens
    ///      a new window holding only its own cost.
    function test_rebalance_windowCap_sumOfUnderCapRebalances() public {
        _deposit(ALICE, 1e20, 1e20);
        _deposit(BOB, 5e19, 5e19);
        _step(3600, 0);
        uint256 used;
        uint256 n;
        bool zfo = true;
        for (;; n++) {
            _nextRebal();
            (uint256 c, uint256 v) = _probeCost(zfo, -3e19, WINDOW_BPS);
            uint256 b = _bps(c, v);
            assertLe(b, REBAL_BPS, "each under the per-call cap");
            bytes32 pk = vault.positionKey();
            (bool ok,, bytes memory e) = _rebalTry(zfo, -3e19);
            if (!ok) {
                assertEq(e, abi.encodeWithSelector(NetVault.RebalWindowCapHit.selector, used + b, WINDOW_BPS));
                assertGt(used + b, WINDOW_BPS);
                assertEq(vault.positionKey(), pk, "range unchanged");
                assertEq(vault.windowCostBps(), used, "nothing booked");
                break;
            }
            used += b;
            assertEq(vault.windowCostBps(), used, "sum of per-rebalance bps");
            zfo = !zfo;
        }
        assertGt(n, 1, "several rebalances fit");
        uint256 end = vault.windowStart() + WINDOW;
        assertLt(block.timestamp, end, "all in one window");

        vm.warp(end - 1);
        _step(0, 0);
        _align();
        (bool ok2,, bytes memory e2) = _rebalTry(zfo, -3e19);
        assertFalse(ok2, "one second before the window rolls");
        assertEq(bytes4(e2), NetVault.RebalWindowCapHit.selector);

        _step(1, 0);
        _align();
        assertEq(block.timestamp, end);
        (uint256 c3, uint256 v3) = _probeCost(zfo, -3e19, WINDOW_BPS);
        (bool ok3,,) = _rebalTry(zfo, -3e19);
        assertTrue(ok3, "passes once the window rolls");
        assertEq(vault.windowStart(), block.timestamp, "new window");
        assertEq(vault.windowCostBps(), _bps(c3, v3), "only this rebalance");
    }

    /// @dev Window boundary and rounding: each term is ⌈cost·1e4 / V⌉ at that rebalance's own V (up, against
    ///      the curator). With b1 booked, a second rebalance of b2 reverts at window cap b1 + b2 − 1 and
    ///      passes at b1 + b2.
    function test_rebalance_windowCap_boundary_roundsUp() public {
        _deposit(ALICE, 1e20, 1e20);
        _deposit(BOB, 5e19, 5e19);
        _step(3600, 0);
        _noise(5, 60);
        _nextRebal();
        (uint256 c1, uint256 v1) = _probeCost(true, -2e19, WINDOW_BPS);
        assertGt(c1, 0);
        assertGt((c1 * 10_000) % v1, 0, "not a whole bp");
        uint256 b1 = _bps(c1, v1);
        (bool ok, uint256 cost,) = _rebalTry(true, -2e19);
        assertTrue(ok);
        assertEq(cost, c1, "same swap as the probe");
        assertEq(vault.windowCostBps(), b1, "rounded up");
        assertEq(b1, c1 * 10_000 / v1 + 1, "floor + 1");

        _nextRebal();
        (uint256 c2, uint256 v2) = _probeCost(false, -2e19, WINDOW_BPS);
        uint256 b2 = _bps(c2, v2);
        assertGt(b2, 0);
        _setCaps(uint16(b2), uint16(b1 + b2 - 1)); // per-call cap at b2: the window cap is the one that binds
        bytes memory e;
        (ok,, e) = _rebalTry(false, -2e19);
        assertFalse(ok, "one bp short");
        assertEq(e, abi.encodeWithSelector(NetVault.RebalWindowCapHit.selector, b1 + b2, b1 + b2 - 1));
        _setCaps(uint16(b2), uint16(b1 + b2));
        (ok,,) = _rebalTry(false, -2e19);
        assertTrue(ok, "at the cap");
        assertEq(vault.windowCostBps(), b1 + b2);
    }

    // ---------------------------------------------------------------- #22: HWM carry (top-up, partial exit)

    /// @dev E' = excess − hwmCarry of `who`'s whole account, as an exit now would book it.
    function _ePrime(address who) internal view returns (int256) {
        (, int256 excess,) = vault.accountant().previewExitFee(who, vault.balanceOf(who));
        return excess - int256(vault.accountant().getLp(who).hwmCarry);
    }

    /// @dev Withdraw `shares` of ALICE in the vault and the same fraction in the reference model.
    function _twinExit(uint256 shares) internal returns (uint256 fee) {
        uint256 sh = vault.balanceOf(ALICE);
        (, fee) = _exit(ALICE, shares);
        refA.exitPart(_ctx(), sh - shares, sh);
    }

    function _assertCarry(uint256 tol) internal view {
        assertApproxEqAbs(vault.accountant().getLp(ALICE).hwmCarry, refA.hwmCarry, tol, "carry vault == reference");
    }

    /// @dev A loss move that stays in range (≈ tick 480): LVR and IL, then settles. `_recover` wins it back.
    function _loss() internal {
        _step(3600, 0);
        _step(5, -5e19);
        _step(3 * W, 0);
        _step(1, 0);
    }

    /// @dev A top-up after the minimum hold crystallises the benchmark hurdle into the carry, keeps E'
    ///      (the new lot only adds its own entry stub), and books what the reference model books.
    function test_topUp_carriesHurdle_matchesReference() public {
        _twin(1e20);
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0);
        (int256 netC, int256 netF) = vault.accountant().pendingNet(ALICE);
        assertGt(netF, 0, "benchmark earned");
        int256 e0 = _ePrime(ALICE);
        assertEq(vault.accountant().getLp(ALICE).hwmCarry, 0);

        _twin(2e20); // top-up, same block
        NetAccountant.Lp memory p = vault.accountant().getLp(ALICE);
        assertGt(p.hwmCarry, 0, "hurdle crystallised");
        assertEq(p.accFeeF, 0);
        assertEq(p.accLvrF, 0);
        _assertCarry(4);
        (int256 netC1,) = vault.accountant().pendingNet(ALICE);
        assertApproxEqAbs(netC1, netC, uint256(netC > 0 ? netC : -netC) / 10 + 1e12, "curator side stays cumulative");
        assertLe(_ePrime(ALICE), e0 + 4, "a top-up never forgives");

        _noise(20, 60);
        _step(W, 0);
        _step(1, 0);
        _assertTwin(8);
        uint256 sh = vault.balanceOf(ALICE);
        (uint256 want,,) = vault.accountant().previewExitFee(ALICE, sh);
        (uint256 refFee,,) = refA.exitFee(_ctx(), refA.l);
        assertApproxEqAbs(want, refFee, 16, "fee vault == reference");
    }

    /// @dev A top-up inside the minimum hold keeps the benchmark as one segment (short-hold rule).
    function test_topUp_shortHold_noCarry() public {
        _twin(1e20);
        _noise(5, 30);
        _step(W, 3e19);
        _step(1, 0);
        _align();
        _twin(1e20);
        assertEq(vault.accountant().getLp(ALICE).hwmCarry, 0);
        _assertCarry(0);
        _step(1, 0);
        _assertTwin(8);
    }

    /// @dev Under-water top-up, then `rounds` of winning flow. World A: the loss lot alone. World B: ALICE
    ///      merges a new lot into it. BOB holds the same new lot fresh in both worlds, so the pools match.
    function _underWaterTopUp(uint256 rounds) internal returns (uint256 lossAlone, uint256 merged, uint256 fresh) {
        uint256 sa = _deposit(ALICE, 1e20, 1e20);
        _loss();
        int256 e0 = _ePrime(ALICE);
        assertLt(e0, 0, "under water");
        uint256 snap = vm.snapshotState();

        _deposit(BOB, 2e20, 2e20);
        _recover(rounds);
        (, lossAlone) = _exit(ALICE, sa);
        vm.revertToState(snap);

        _deposit(ALICE, 2e20, 2e20);
        assertLe(_ePrime(ALICE), e0, "deficit kept at the merge");
        (uint256 feeNow,,) = vault.accountant().previewExitFee(ALICE, vault.balanceOf(ALICE));
        assertEq(feeNow, 0, "no fee at a top-up");
        uint256 sb = _deposit(BOB, 2e20, 2e20);
        _recover(rounds);
        (, merged) = _exit(ALICE, vault.balanceOf(ALICE));
        (, fresh) = _exit(BOB, sb);
        emit log_named_uint("loss lot alone", lossAlone);
        emit log_named_uint("merged", merged);
        emit log_named_uint("fresh new lot", fresh);
    }

    /// @dev The loss lot has not recovered: merged pays less than the new lot alone (the loss is earned
    ///      back first) and no less than the loss lot alone (0).
    function test_topUp_underWater_lossEarnedBackFirst() public {
        (uint256 lossAlone, uint256 merged, uint256 fresh) = _underWaterTopUp(15);
        assertEq(lossAlone, 0, "loss lot still under water");
        assertGt(fresh, 0, "the new lot wins");
        assertLt(merged, fresh, "the loss is earned back before any fee");
    }

    /// @dev The loss lot has recovered: a top-up never lowers the fee below the loss lot alone, and the
    ///      merge charges no more than the two lots would separately.
    function test_topUp_underWater_neverBelowLossLot() public {
        (uint256 lossAlone, uint256 merged, uint256 fresh) = _underWaterTopUp(80);
        assertGt(lossAlone, 0, "loss lot recovered");
        assertGe(merged, lossAlone, "never below the loss lot alone");
        assertLe(merged, lossAlone + fresh, "never above separate lots");
    }

    function _recover(uint256 rounds) internal {
        _step(3600, 0);
        _noise(rounds, 60);
        _step(W, 0);
        _step(1, 0);
    }

    /// @dev Partial exit keeps the HWM: ALICE and BOB hold the same account (same deposits, same top-up);
    ///      ALICE exits 40% under water, then both exit after a win. ALICE's last exit pays 60% of BOB's.
    function test_partialExit_keepsHwm_laterExitMatchesFull() public {
        _deposit(ALICE, 1e20, 1e20);
        _deposit(BOB, 1e20, 1e20);
        _recover(5);
        _deposit(ALICE, 1e20, 1e20); // both top up: carry > 0
        _deposit(BOB, 1e20, 1e20);
        _loss();
        assertLt(_ePrime(ALICE), 0, "under water");
        uint256 carryBefore = vault.accountant().getLp(ALICE).hwmCarry;
        assertGt(carryBefore, 0);
        uint256 sa = vault.balanceOf(ALICE);
        (, uint256 fee1) = _exit(ALICE, sa * 2 / 5);
        assertEq(fee1, 0, "under water: no fee");
        uint256 saRem = vault.balanceOf(ALICE);
        assertEq(vault.accountant().getLp(ALICE).hwmCarry, (carryBefore * saRem + sa - 1) / sa, "carry scaled, rounded up");
        _recover(120);
        uint256 sb = vault.balanceOf(BOB);
        (, uint256 feeA) = _exit(ALICE, saRem);
        (, uint256 feeB) = _exit(BOB, sb);
        assertGt(feeB, 0, "recovered");
        // Per share, ALICE's and BOB's accounts differ only by BOB's P̂-vs-live share pricing (≈ 1e-6).
        assertApproxEqRel(feeA * sb, feeB * saRem, 1e13, "later exit == its share of one full exit");
    }

    /// @dev Differential over random deposit / top-up / partial-withdraw sequences: the vault books what
    ///      the reference model books (net_c, net_f, carry, exit fee). Tolerance as the one-lot fuzz.
    function testFuzz_twin_topUpPartial(uint256 seed) public {
        _twin(1e20);
        uint256 n = bound(seed % 1000, 4, 16);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            _step(uint32(seed % 1500), amt);
            if ((seed >> 200) % 2 == 0) swap(key, amt < 0, -(amt > 0 ? amt : -amt), "");
            uint256 op = (seed >> 210) % 6;
            if (op == 0) {
                _align();
                _deposit(BOB, 1e10, 1e10); // a sync values fees at this P̂
                refA.checkpoint(_ctx());
            } else if (op == 1) {
                _step(1, 0);
                _align();
                _twin(1e18 + (seed >> 100) % 2e20); // top-up
            } else if (op == 2) {
                _step(1, 0);
                _align();
                uint256 sh = vault.balanceOf(ALICE);
                _twinExit(bound(seed >> 120, 1, sh - sh / 10)); // partial: keep ≥ 10%
            }
        }
        _step(1, 0);
        _align();
        _assertTwin(1e9);
        _assertCarry(1e9);
        uint256 sh = vault.balanceOf(ALICE);
        uint256 part = bound(seed >> 40, 1, sh);
        (uint256 want, int256 excess, int256 h) = vault.accountant().previewExitFee(ALICE, part);
        (uint256 refFee, int256 refExcess, int256 refH) = refA.exitFee(_ctx(), uint128(uint256(refA.l) * part / sh));
        assertApproxEqAbs(excess, refExcess, 1e9, "excess");
        // H differs by design: the vault marks its collected (idle) token0 fees at today's P̂, the reference
        // at the P̂ of each collection. Compare the fee where E' binds on both sides.
        int256 eP = excess - int256(vault.accountant().getLp(ALICE).hwmCarry);
        if (eP + 1e9 < (h < refH ? h : refH)) assertApproxEqAbs(want, refFee, 1e9, "fee");
        uint256 fee = _twinExit(part);
        assertLe(fee, want, "fee <= rule");
        if (h <= 0) assertEq(fee, 0);
        else assertLe(fee * 10_000 * sh, 2000 * uint256(h) * part + sh * 10_000, "fee <= PERF * phi * H");
    }

    // ---------------------------------------------------------------- #24: drift guard (live price vs P̂)

    function test_ctor_driftCap_bounded() public {
        NetVault v = _newVault(2000, VLO, VHI, REBAL_BPS, 1000);
        assertEq(v.MAX_DRIFT_BPS(), 1000);
        vm.expectRevert(NetVault.DriftCapTooHigh.selector);
        _newVault(2000, VLO, VHI, REBAL_BPS, 1001);
        assertEq(vault.MAX_DRIFT_BPS(), 50, "default");
    }

    /// @dev Exact √p bounds of |p/P̂ − 1| ≤ bps: the largest √p above P̂ and the smallest below (on squares).
    function _driftBounds(uint256 bps) internal view returns (uint160 up, uint160 dn) {
        uint256 q = uint256(_sHat()) * _sHat();
        up = uint160(FixedPointMathLib.sqrt(q * (10_000 + bps) / 10_000));
        uint256 t = (q * (10_000 - bps) + 9_999) / 10_000;
        uint256 r = FixedPointMathLib.sqrt(t);
        dn = uint160(r * r < t ? r + 1 : r);
    }

    /// @dev At √p the vault takes BOB's deposit and ALICE's partial withdraw, or reverts both with Drift.
    function _assertGuard(uint160 sqrtP, bool ok) internal {
        uint256 snap = vm.snapshotState();
        _moveTo(sqrtP);
        (uint160 s,,,) = manager.getSlot0(id);
        assertEq(s, sqrtP, "live price set");
        assertEq(_withinDrift(DRIFT_BPS), ok, "oracle agrees");
        uint256 sh = vault.balanceOf(ALICE);
        if (!ok) {
            vm.expectRevert(NetVault.Drift.selector);
            _deposit(BOB, 1e19, 1e19);
            vm.expectRevert(NetVault.Drift.selector);
            _withdraw(ALICE, sh / 2);
        } else {
            assertGt(_deposit(BOB, 1e19, 1e19), 0);
            (uint256 o0, uint256 o1) = _withdraw(ALICE, sh / 2);
            assertGt(o0 + o1, 0);
        }
        vm.revertToState(snap);
    }

    /// @dev Boundary on both sides, to one wei of √p: the guard passes just inside the exact price bound and
    ///      reverts just outside it. Same block, so P̂ stays put.
    function test_drift_boundary() public {
        _deposit(ALICE, 1e20, 1e20);
        (uint160 up, uint160 dn) = _driftBounds(DRIFT_BPS);
        _assertGuard(up - 1, true);
        _assertGuard(up + 1, false);
        _assertGuard(dn + 1, true);
        _assertGuard(dn - 1, false);
        _assertGuard(_sHat(), true);
    }

    /// @dev Against the exact oracle on squares: the guard never lets through a price outside the cap (its
    ///      rounding is toward reverting) and never refuses one inside the cap by a margin of 1e-8 in p.
    function testFuzz_drift_matchesExactBound(uint256 x) public {
        _deposit(ALICE, 1e20, 1e20);
        uint256 h = _sHat();
        uint160 s = uint160(bound(x, h * 9960 / 10_000, h * 10_040 / 10_000)); // ±0.4% in √p ≈ ±0.8% in p
        _moveTo(s);
        vm.prank(BOB);
        try vault.deposit(1e19, 1e19, 0) {
            assertTrue(_withinDrift(DRIFT_BPS), "never lenient");
        } catch (bytes memory e) {
            assertEq(bytes4(e), NetVault.Drift.selector);
            uint256 p = uint256(s) * s * 1e12;
            uint256 q = h * h;
            uint256 b = uint256(DRIFT_BPS) * 1e8; // bps in 1e-12
            bool inside = p <= q * (1e12 + b - 1e4) && p >= q * (1e12 - b + 1e4);
            assertFalse(inside, "refused well inside the cap");
        }
    }

    /// @dev Drift is on price, not √price: 50 ticks above P̂ is a 0.25% move in √p but 0.5012% in p and
    ///      reverts; 49 ticks (0.4912%) passes. Below, 50 ticks (−0.4988%) passes and 51 (−0.5087%) reverts.
    function test_drift_onPriceNotSqrt() public {
        _deposit(ALICE, 1e20, 1e20);
        int24 t = TickMath.getTickAtSqrtPrice(_sHat());
        assertEq(TickMath.getSqrtPriceAtTick(t), _sHat(), "P-hat sits on a tick");
        _assertGuard(TickMath.getSqrtPriceAtTick(t + 49), true);
        _assertGuard(TickMath.getSqrtPriceAtTick(t + 50), false);
        _assertGuard(TickMath.getSqrtPriceAtTick(t - 50), true);
        _assertGuard(TickMath.getSqrtPriceAtTick(t - 51), false);
    }

    /// @dev The guard reads P̂ after the vault's own poke: once windows close at the new price, P̂ catches up
    ///      and the same live price is accepted again.
    function test_drift_clearsWhenPHatCatchesUp() public {
        _deposit(ALICE, 1e20, 1e20);
        _step(1, 3e19); // one-sided move of several percent in p
        _step(1, 0);
        assertFalse(_withinDrift(DRIFT_BPS));
        vm.expectRevert(NetVault.Drift.selector);
        _deposit(BOB, 1e19, 1e19);
        _step(2 * W, 0); // windows close at the new price
        assertTrue(_withinDrift(DRIFT_BPS));
        assertGt(_deposit(BOB, 1e19, 1e19), 0);
    }

    /// @dev Emergency exit: skips the guard, returns the same pro-rata tokens and charges the larger of the
    ///      fees at P̂ and at the live price, so it is never cheaper than the guarded exit.
    function test_emergencyWithdraw_bypassesGuard_worseOfFee() public {
        _deposit(ALICE, 1e20, 1e20);
        _deposit(BOB, 1e20, 1e20);
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0);
        uint256 sh = vault.balanceOf(ALICE);

        // At P̂ the two exits are the same.
        uint256 snap = vm.snapshotState();
        _moveTo(_sHat());
        (uint256 want,,) = vault.accountant().previewExitFee(ALICE, sh);
        assertGt(want, 0, "a winning hold");
        uint256[4] memory a = _exitPaid(sh, false);
        vm.revertToState(snap);
        _moveTo(_sHat());
        uint256[4] memory b = _exitPaid(sh, true);
        for (uint256 i; i < 4; i++) {
            assertEq(a[i], b[i], "same tokens out, same fee");
        }
        vm.revertToState(snap);

        // Live price 2% either way: withdraw reverts; the emergency exit passes and costs at least the fee at P̂.
        int24 t = TickMath.getTickAtSqrtPrice(_sHat());
        for (uint256 k; k < 2; k++) {
            snap = vm.snapshotState();
            _moveTo(TickMath.getSqrtPriceAtTick(k == 0 ? t + 200 : t - 200));
            vm.expectRevert(NetVault.Drift.selector);
            _withdraw(ALICE, sh);
            (want,,) = vault.accountant().previewExitFee(ALICE, sh);
            b = _exitPaid(sh, true);
            assertGt(b[0] + b[1], 0, "LP gets out");
            assertEq(vault.balanceOf(ALICE), 0);
            assertGe(_value(b[2], b[3]) + 3, want, "never below the fee at P-hat");
            vm.revertToState(snap);
        }
    }

    /// @dev Worse-of bites where H binds: the LPs enter at p₀, the price moves and P̂ follows, so H at P̂
    ///      carries the IL of the move and is below E'. With the live price back at p₀ the IL is gone, H at the
    ///      live price is higher, and the emergency exit charges more than the guarded fee at P̂ would.
    function test_emergencyWithdraw_hBindsAtLive_paysMore() public {
        _deposit(ALICE, 1e20, 1e20);
        _deposit(BOB, 1e20, 1e20);
        _step(3600, 0);
        _noise(40, 60);
        _step(5, -5e19); // move up, then let P̂ follow
        _step(3 * W, 0);
        _step(W, 0);
        _step(1, 0);
        uint256 sh = vault.balanceOf(ALICE);
        (uint256 want, int256 excess, int256 h) = vault.accountant().previewExitFee(ALICE, sh);
        assertGt(want, 0);
        assertLt(h, excess - int256(vault.accountant().getLp(ALICE).hwmCarry), "H binds at P-hat");
        _moveTo(TickMath.getSqrtPriceAtTick(0)); // live back at the entry price
        vm.expectRevert(NetVault.Drift.selector);
        _withdraw(ALICE, sh);
        uint256[4] memory b = _exitPaid(sh, true);
        assertGt(_value(b[2], b[3]), want + want / 20, "fee at the live price, > 5% above the fee at P-hat");
    }

    /// @dev ALICE exits `sh` (guarded or emergency); return [out0, out1, curator fee0, curator fee1].
    function _exitPaid(uint256 sh, bool emergency) internal returns (uint256[4] memory r) {
        (uint256 c0, uint256 c1) = _bal(CURATOR);
        vm.prank(ALICE);
        (r[0], r[1]) = emergency ? vault.emergencyWithdraw(sh, ALICE) : vault.withdraw(sh, ALICE);
        (uint256 c0b, uint256 c1b) = _bal(CURATOR);
        r[2] = c0b - c0;
        r[3] = c1b - c1;
    }
}
