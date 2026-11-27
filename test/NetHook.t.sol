// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {CurrencyLibrary, Currency} from "v4-core/src/types/Currency.sol";

import {NetHook} from "../src/NetHook.sol";
import {LvrMath} from "../src/libraries/LvrMath.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

contract NetHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;
    using CurrencyLibrary for Currency;

    NetHook hook;
    PoolId id;
    uint32 constant W = 600;
    int24 constant LO = -1000;
    int24 constant HI = 1000;
    int24 initTick;
    uint32 t0;

    // Reference model: piecewise-constant price path. seg i: tick segTick[i] in force from segStart[i].
    uint256[] segStart;
    int24[] segTick;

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
        (, initTick,,) = manager.getSlot0(id);
        t0 = uint32(block.timestamp);

        // Deep background liquidity so swaps move the price a bounded amount.
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e21, salt: 0}), ""
        );
        // Curated range, registered with the meter.
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: LO, tickUpper: HI, liquidityDelta: 1e20, salt: 0}), hex"01"
        );

        segStart.push((t0 / W) * W);
        segTick.push(initTick);
    }

    // ---------------------------------------------------------------- helpers

    function _step(uint32 dt, int256 amount) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + dt);
        if (amount != 0) {
            swap(key, amount > 0, -(amount > 0 ? amount : -amount), "");
        } else {
            // Zero-delta poke of the background position: touches the meter without moving the price.
            modifyLiquidityRouter.modifyLiquidity(
                key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 0, salt: 0}), ""
            );
        }
        (, int24 tickAfter,,) = manager.getSlot0(id);
        segStart.push(block.timestamp);
        segTick.push(tickAfter);
    }

    function _windowMeanQ8(uint256 k) internal view returns (int40) {
        uint256 a = k * W;
        uint256 b = a + W;
        int256 acc;
        for (uint256 i; i < segStart.length; i++) {
            uint256 s = segStart[i] > a ? segStart[i] : a;
            uint256 e = i + 1 < segStart.length ? segStart[i + 1] : type(uint256).max;
            if (e > b) e = b;
            if (e > s) acc += int256(segTick[i]) * int256(e - s);
        }
        return int40(LvrMath.floorDiv(acc * 256, int256(uint256(W))));
    }

    /// @dev Expected global LVR, seconds, and the same attributed to [LO, HI), from first principles.
    function _reference()
        internal
        view
        returns (uint256 lvr, uint64 secs, uint256 lvrIn, uint64 secsIn, int40 lastMean)
    {
        uint256 k0 = t0 / W;
        uint256 kLast = (block.timestamp) / W; // windows < kLast are closed (last touch is in kLast)
        int40 prev = int40(initTick) * 256;
        for (uint256 k = k0; k < kLast; k++) {
            int40 m = _windowMeanQ8(k);
            uint256 inc = LvrMath.windowIncrement(prev, m, LvrMath.sqrtAtMeanUp(prev), LvrMath.sqrtAtMeanUp(m));
            int24 tp = LvrMath.floorTick(prev);
            unchecked {
                lvr += inc;
            }
            secs += W;
            if (tp >= LO && tp < HI) {
                unchecked {
                    lvrIn += inc;
                }
                secsIn += W;
            }
            prev = m;
        }
        lastMean = prev;
    }

    function _assertMatchesReference() internal view {
        (uint256 lvr, uint64 secs, uint256 lvrIn, uint64 secsIn, int40 lastMean) = _reference();
        (uint256 g, uint64 gs) = hook.growth(id);
        (,,,,, int40 meanQ8,) = hook.meter(id);
        assertEq(meanQ8, lastMean, "mean");
        assertEq(g, lvr, "lvrGlobal");
        assertEq(gs, secs, "secondsGlobal");
        (uint256 li, uint64 si) = hook.lvrGrowthInside(id, LO, HI);
        assertEq(li, lvrIn, "lvrInside");
        assertEq(si, secsIn, "secondsInside");
    }

    // ---------------------------------------------------------------- tests

    function test_initialize_setsWindowAndMean() public view {
        (,,, uint32 wid, int56 cum, int40 meanQ8, uint16 window) = hook.meter(id);
        assertEq(window, W);
        assertEq(wid, t0 / W);
        assertEq(meanQ8, int40(initTick) * 256);
        assertEq(cum, int56(initTick) * int56(uint56(t0 - wid * W)));
    }

    function test_unsupportedFeeTier_reverts() public {
        vm.expectRevert();
        initPool(currency0, currency1, IHooks(address(hook)), 10000, SQRT_PRICE_1_1);
    }

    function test_firstTouchGuard_onePerBlock() public {
        _step(7, 1e18);
        (uint40 lb, uint32 lts, int24 lt,, int56 cum,,) = hook.meter(id);
        swap(key, false, -1e19, ""); // second swap in the same block moves price
        (uint40 lb2, uint32 lts2, int24 lt2,, int56 cum2,,) = hook.meter(id);
        assertEq(lb, lb2);
        assertEq(lts, lts2);
        assertEq(lt, lt2, "block-start tick not overwritten");
        assertEq(cum, cum2);
    }

    function test_windowClose_and_multiWindowGap() public {
        _step(30, 5e19);
        _step(W, -8e19); // crosses a window
        _step(5 * W + 17, 3e19); // gap of several untouched windows
        _step(1, 0); // touch with no swap (zero-delta poke)
        _assertMatchesReference();
    }

    function test_meanCrossesRegisteredTick_insideStops() public {
        // Push far above HI and hold for whole windows: inside LVR must stop accruing.
        _step(5, -1e21); // oneForZero: price up
        (, int24 t,,) = manager.getSlot0(id);
        assertGt(t, HI);
        _step(3 * W, 0);
        _step(W, 1e21); // come back
        _step(2 * W, 0);
        _assertMatchesReference();
    }

    /// @notice Spec §4 item 2: differential test against a first-principles per-second integration.
    function testFuzz_meter_matchesReference(uint256 seed) public {
        uint256 n = bound(seed % 1000, 5, 25);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint32 dt = uint32(seed % 1500); // 0..25 min, includes same-second blocks
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            if ((seed >> 128) % 5 == 0) amt = 0;
            _step(dt, amt);
        }
        _assertMatchesReference();
    }

    function test_registration_refcount_and_deregister() public {
        bytes32 pk = Position.calculatePositionKey(address(modifyLiquidityRouter), LO, HI, 0);
        assertTrue(hook.registered(id, pk));
        (,, uint32 refs) = hook.ticks(id, LO);
        assertEq(refs, 1);

        // A second registered position sharing LO.
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: LO, tickUpper: 3000, liquidityDelta: 1e19, salt: bytes32(uint256(1))}),
            hex"01"
        );
        (,, refs) = hook.ticks(id, LO);
        assertEq(refs, 2);

        // Too narrow: not registered.
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -50, tickUpper: 50, liquidityDelta: 1e19, salt: bytes32(uint256(2))}),
            hex"01"
        );
        (,, uint32 r50) = hook.ticks(id, -50);
        assertEq(r50, 0);

        // Full removal deregisters.
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: LO, tickUpper: HI, liquidityDelta: -1e20, salt: 0}), ""
        );
        assertFalse(hook.registered(id, pk));
        (,, refs) = hook.ticks(id, LO);
        assertEq(refs, 1);
        vm.expectRevert(abi.encodeWithSelector(NetHook.NotRegistered.selector, HI));
        hook.lvrGrowthInside(id, LO, HI);
    }

    // ---------------------------------------------------------------- benchmark index Φ_G (spec §2.5)

    function _phiPlusLvr() internal view returns (uint256 x) {
        (uint256 phi,,) = hook.bench(id);
        (uint256 lvr,) = hook.growth(id);
        unchecked {
            x = phi + lvr;
        }
    }

    /// @dev oneForZero swaps pay fees in token1 only, so Φ_G + Λ_G must equal feeGrowthGlobal1 exactly.
    function test_phi_token1Fees_exact() public {
        _step(5, -3e19);
        _step(W, -2e19);
        _step(3 * W, -4e19);
        _step(W, 0); // close the last window: fees accrue into Φ_G at closes
        (uint256 fg0, uint256 fg1) = manager.getFeeGrowthGlobals(id);
        assertEq(fg0, 0);
        assertGt(fg1, 0);
        (, uint256 fg0L, uint256 fg1L) = hook.bench(id);
        assertEq(fg0L, fg0);
        assertEq(fg1L, fg1);
        assertEq(_phiPlusLvr(), fg1, "phi + lvr == fg1");
    }

    /// @dev One window, both tokens: fees are valued at the price in force before the close. A real
    ///      full-range position earns exactly feeGrowthGlobal, so Φ_G tracks it per unit liquidity.
    function test_phi_matchesFullRangePosition_oneWindow() public {
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: 1e18, salt: bytes32(uint256(9))}),
            ""
        );
        (uint256 fgIn0Before, uint256 fgIn1Before) = manager.getFeeGrowthInside(id, lo, hi);
        (uint160 s0,) = hook.closeState(id);
        uint32 tStart = uint32(block.timestamp);
        _step(1, 4e19);
        swap(key, false, -6e19, ""); // both directions, same block
        swap(key, true, -1e19, "");
        // next window: one close
        vm.roll(block.number + 1);
        vm.warp((tStart / W + 1) * W + 1);
        swap(key, true, -1, "");
        (uint256 fgIn0, uint256 fgIn1) = manager.getFeeGrowthInside(id, lo, hi);
        (uint256 fg0, uint256 fg1) = manager.getFeeGrowthGlobals(id);
        assertEq(fgIn0 - fgIn0Before, fg0, "full range earns global0");
        assertEq(fgIn1 - fgIn1Before, fg1, "full range earns global1");
        // The final tiny swap's fee landed after the close: exclude it via the snapshot.
        (, uint256 fg0L, uint256 fg1L) = hook.bench(id);
        assertEq(_phiPlusLvr(), NetMath.phiFeeIncrement(fg0L, fg1L, s0));
        assertGt(fg0L, 0);
        assertGt(fg1L, 0);
    }

    // ---------------------------------------------------------------- accounts (spec §2.5)

    address constant CURATOR = address(0xC0FFEE);
    bytes32 constant SALT_C = bytes32(uint256(7));
    int24 constant CLO = -2000;
    int24 constant CHI = 2000;

    function _curatorData(uint16 perf) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes1(0x01), abi.encode(CURATOR, perf));
    }

    function _addCurated(int256 l, bytes memory data) internal returns (BalanceDelta d) {
        d = modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: CLO, tickUpper: CHI, liquidityDelta: l, salt: SALT_C}), data
        );
    }

    function _pkC() internal view returns (bytes32) {
        return Position.calculatePositionKey(address(modifyLiquidityRouter), CLO, CHI, SALT_C);
    }

    /// @dev Expected stub per unit L from public meter state (mirrors NetHook._stub).
    function _stubNow(int24 lo, int24 hi) internal view returns (uint256 perL, bool inRange) {
        (, uint32 lts, int24 lt, uint32 wid,, int40 mq8, uint16 w) = hook.meter(id);
        (uint160 s, uint96 rate) = hook.closeState(id);
        perL = NetMath.stubPerL(lt, mq8, lts - uint256(wid) * w, w, rate, s);
        int24 cur = LvrMath.floorTick(mq8);
        inRange = lo <= cur && cur < hi;
    }

    function _stubCost(uint256 l, uint256 perL) internal pure returns (int256) {
        return int256(FullMath.mulDivRoundingUp(l, perL, 1 << 128));
    }

    function test_account_opensWithCurator() public {
        _step(3, 2e19);
        uint256 b0 = currency0.balanceOfSelf();
        uint256 b1 = currency1.balanceOfSelf();
        _addCurated(1e19, _curatorData(2000));
        uint256 paid0 = b0 - currency0.balanceOfSelf();
        uint256 paid1 = b1 - currency1.balanceOfSelf();

        NetHook.Account memory a = hook.getAccount(id, _pkC());
        assertEq(a.curator, CURATOR);
        assertEq(a.perfBps, 2000);
        assertEq(a.entryTs, block.timestamp);
        assertEq(a.tickLower, CLO);
        assertEq(a.tickUpper, CHI);
        assertEq(a.x0Dep, paid0);
        assertEq(a.y0Dep, paid1);
        (uint160 s,) = hook.closeState(id);
        assertEq(a.lF, NetMath.fullRangeLiquidity(NetMath.value0(paid0, s, true) + paid1, s));
        (int256 netC, int256 netF) = hook.pendingNet(id, _pkC());
        assertEq(netC, 0);
        assertEq(netF, 0);
    }

    function test_account_perfCap() public {
        vm.expectRevert();
        _addCurated(1e19, _curatorData(3001));
        _addCurated(1e19, _curatorData(3000));
        assertEq(hook.getAccount(id, _pkC()).perfBps, 3000);
    }

    function test_account_none_withoutCuratorOrOnOldPosition() public {
        // setUp's registered position used hookData 0x01 only: meter, no account.
        bytes32 pk = Position.calculatePositionKey(address(modifyLiquidityRouter), LO, HI, 0);
        assertEq(hook.getAccount(id, pk).curator, address(0));
        // A position with liquidity before registration gets no account (no entry snapshot).
        _addCurated(1e19, "");
        _addCurated(1e19, _curatorData(2000));
        assertTrue(hook.registered(id, _pkC()));
        assertEq(hook.getAccount(id, _pkC()).curator, address(0));
    }

    /// @dev Within one window (no LVR booked) the curator's net equals the fees v4 pays it, valued at P̂.
    function test_pendingNet_feesMatchCollected() public {
        _addCurated(1e19, _curatorData(2000));
        _step(5, 3e19);
        swap(key, false, -5e19, "");
        (int256 netC, int256 netF) = hook.pendingNet(id, _pkC());
        // Zero-delta poke collects the fees (remove path; the account is untouched in 2b).
        BalanceDelta d = _addCurated(0, "");
        (uint160 s,) = hook.closeState(id);
        uint256 collected = NetMath.value0(uint128(d.amount0()), s, false) + uint128(d.amount1());
        assertApproxEqAbs(uint256(netC), collected, 2, "netC == collected fees");
        assertGt(netC, 0);
        assertGt(netF, 0, "benchmark earns fees too");
    }

    /// @dev A second deposit crystallises the first segment: pending net is unchanged (up to rounding).
    function test_deposit_checkpointKeepsNet() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0); // past MIN_HOLD: realised LVR + stub
        _step(5, 3e19);
        _step(W, -4e19); // closes a window: LVR booked
        _step(W, 2e19);
        (int256 c0, int256 f0) = hook.pendingNet(id, _pkC());
        NetHook.Account memory a0 = hook.getAccount(id, _pkC());
        _addCurated(2e19, ""); // same block: no new touch, so the stub per L is unchanged
        (int256 c1, int256 f1) = hook.pendingNet(id, _pkC());
        NetHook.Account memory a1 = hook.getAccount(id, _pkC());
        // Entry gets no credit (spec §2.4): the new liquidity also pays the open stub span.
        (uint256 stub, bool inRange) = _stubNow(CLO, CHI);
        assertTrue(inRange);
        assertGt(stub, 0);
        assertApproxEqAbs(c1, c0 - _stubCost(3e19, stub) + _stubCost(1e19, stub), 3, "netC");
        assertApproxEqAbs(f1, f0 - _stubCost(a1.lF, stub) + _stubCost(a0.lF, stub), 3, "netF");
        assertGt(a1.lF, a0.lF);
        assertGt(a1.x0Dep + a1.y0Dep, a0.x0Dep + a0.y0Dep);
        assertGt(a1.accLvrC, 0, "realised LVR crystallised");
        assertEq(a1.entryTs, a0.entryTs, "entry kept");
    }

    /// @dev With no swaps between two touches, pending net moves by exactly the change in the stub
    ///      (curator only while the mean is in range; benchmark always).
    function test_stub_wiredIntoPendingNet() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0); // past MIN_HOLD: realised LVR + stub
        _step(5, 5e19);
        _step(W, -8e19); // windows close: rate > 0
        _step(W, 3e19);
        (, uint96 rate) = hook.closeState(id);
        assertGt(rate, 0);
        vm.roll(block.number + 1);
        vm.warp((block.timestamp / W + 1) * W + 1);
        _step(0, 0);
        (int256 c1, int256 f1) = hook.pendingNet(id, _pkC());
        (uint256 s1, bool in1) = _stubNow(CLO, CHI);
        _step(W - 10, 0);
        (int256 c2, int256 f2) = hook.pendingNet(id, _pkC());
        (uint256 s2,) = _stubNow(CLO, CHI);
        assertTrue(in1);
        assertTrue(s1 != s2);
        uint128 lF = hook.getAccount(id, _pkC()).lF;
        assertApproxEqAbs(c2 - c1, _stubCost(1e19, s1) - _stubCost(1e19, s2), 1, "curator");
        assertApproxEqAbs(f2 - f1, _stubCost(lF, s1) - _stubCost(lF, s2), 1, "benchmark");
    }

    /// @dev Mean out of the curator's range: only the benchmark pays the stub.
    function test_stub_outOfRange_curatorPaysNone() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0); // past MIN_HOLD: realised LVR + stub
        _step(5, -1e21); // price far above CHI
        _step(2 * W, 0);
        _step(W, 0);
        (uint256 st, bool inR) = _stubNow(CLO, CHI);
        assertFalse(inR);
        (int256 c1, int256 f1) = hook.pendingNet(id, _pkC());
        _step(W / 2, 0);
        (int256 c2, int256 f2) = hook.pendingNet(id, _pkC());
        assertEq(c2, c1, "out of range: no curator stub");
        assertTrue(f2 != f1 || st == 0);
    }

    // ---------------------------------------------------------------- short-hold rule (spec §2.6)

    /// @dev Swaps across a few windows so the EWMA rate is positive.
    function _buildRate() internal {
        _step(5, 5e19);
        _step(W, -8e19);
        _step(W, 6e19);
        _step(W, -3e19);
        (, uint96 rate) = hook.closeState(id);
        assertGt(rate, 0);
    }

    function test_shortHold_boundary() public {
        _buildRate();
        vm.roll(block.number + 1);
        _addCurated(1e19, _curatorData(2000));
        NetHook.Account memory a = hook.getAccount(id, _pkC());
        uint256 mh = hook.minHold(W);
        assertEq(mh, 3600);

        // hold = MIN_HOLD − 1: benchmark books rate × hold seconds
        _step(uint32(mh - 1), 0);
        (,,, uint256 lvrF) = hook.pendingTotals(id, _pkC());
        (uint160 s, uint96 rate) = hook.closeState(id);
        assertEq(lvrF, FullMath.mulDivRoundingUp(a.lF, NetMath.expectedPerL(rate, mh - 1, s), 1 << 128), "short");

        // hold = MIN_HOLD: realised Λ_G since entry + stub
        _step(1, 0);
        (,,, lvrF) = hook.pendingTotals(id, _pkC());
        (uint256 lvrG,) = hook.growth(id);
        (uint256 st,) = _stubNow(CLO, CHI);
        uint256 realised = FullMath.mulDivRoundingUp(a.lF, lvrG - a.lvrGlobalSnapX128, 1 << 128);
        assertEq(lvrF, realised + uint256(_stubCost(a.lF, st)), "realised");
    }

    /// @dev JIT right after a window close, out before the next: books expected LVR for its hold, not 0.
    function test_shortHold_intraWindowJIT_booksLvr() public {
        _buildRate();
        vm.roll(block.number + 1);
        vm.warp((block.timestamp / W + 1) * W + 1); // just after a close
        _addCurated(1e19, _curatorData(2000));
        (, uint256 lvrC0,, uint256 lvrF0) = hook.pendingTotals(id, _pkC());
        assertEq(lvrC0, 0, "same block: hold 0");
        assertEq(lvrF0, 0);
        _step(300, 0);
        (, uint256 lvrC,, uint256 lvrF) = hook.pendingTotals(id, _pkC());
        (uint160 s, uint96 rate) = hook.closeState(id);
        assertEq(lvrC, FullMath.mulDivRoundingUp(1e19, NetMath.expectedPerL(rate, 300, s), 1 << 128), "curator");
        assertGt(lvrC, 0);
        assertGt(lvrF, 0);
    }

    // ---------------------------------------------------------------- exit fee (spec §2.5)

    function _claims() internal view returns (uint256 c0, uint256 c1) {
        c0 = manager.balanceOf(CURATOR, currency0.toId());
        c1 = manager.balanceOf(CURATOR, currency1.toId());
    }

    /// @dev Expected (fee, excess, H) for withdrawing lRem now, from public views. Call in the exit block
    ///      after the meter was touched, so the views match what the exit books.
    function _expected(uint128 lRem) internal view returns (uint256 fee, int256 excess, int256 h) {
        uint256 dep;
        (excess, h, dep) = _excessAndH();
        NetHook.Account memory a = hook.getAccount(id, _pkC());
        fee = NetMath.perfFee(
            excess, h, a.hwmCarry, a.perfBps, lRem, manager.getPositionLiquidity(id, _pkC()), dep / 1e6
        );
    }

    function _excessAndH() internal view returns (int256 excess, int256 h, uint256 dep) {
        (uint256 feeC, uint256 lvrC, uint256 feeF, uint256 lvrF) = hook.pendingTotals(id, _pkC());
        int256 netF = int256(feeF) - int256(lvrF);
        excess = int256(feeC) - int256(lvrC) - (netF > 0 ? netF : int256(0));
        (uint160 s,) = hook.closeState(id);
        NetHook.Account memory a = hook.getAccount(id, _pkC());
        dep = NetMath.value0(a.x0Dep, s, true) + a.y0Dep;
        uint256 v = NetMath.positionValue(manager.getPositionLiquidity(id, _pkC()), CLO, CHI, s);
        h = int256(v + feeC) - int256(dep);
    }

    /// @dev Remove lRem, return what the LP received and what the curator got (both token1-valued at P̂).
    function _remove(uint128 lRem) internal returns (uint256 lpValue, uint256 feeValue) {
        (uint160 s,) = hook.closeState(id);
        (uint256 c0, uint256 c1) = _claims();
        BalanceDelta d = _addCurated(-int256(uint256(lRem)), "");
        (uint256 c0b, uint256 c1b) = _claims();
        lpValue = NetMath.value0(uint128(d.amount0()), s, false) + uint128(d.amount1());
        feeValue = NetMath.value0(c0b - c0, s, false) + (c1b - c1);
    }

    /// @dev Many back-and-forth swaps inside each block: fees with little net price move.
    function _noise(uint256 rounds, uint32 dt) internal {
        for (uint256 i; i < rounds; i++) {
            _step(dt, 4e19);
            swap(key, false, -4e19, "");
        }
    }

    function test_exit_sameBlock_addRemove_paysZero() public {
        _buildRate();
        vm.roll(block.number + 1);
        _addCurated(1e19, _curatorData(3000));
        (uint256 lp, uint256 fee) = _remove(1e19);
        assertEq(fee, 0);
        assertGt(lp, 0);
        assertEq(hook.getAccount(id, _pkC()).curator, address(0), "account closed");
        assertFalse(hook.registered(id, _pkC()));
    }

    function test_exit_neverInRange_paysZero() public {
        bytes32 salt = bytes32(uint256(77));
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: 20000, tickUpper: 22000, liquidityDelta: 1e19, salt: salt}),
            _curatorData(3000)
        );
        _step(3600, 0);
        _noise(20, 30);
        _step(W, 0);
        (uint256 c0, uint256 c1) = _claims();
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: 20000, tickUpper: 22000, liquidityDelta: -1e19, salt: salt}), ""
        );
        (uint256 c0b, uint256 c1b) = _claims();
        assertEq(c0b, c0);
        assertEq(c1b, c1);
    }

    /// @dev Noise flow, no trend: a concentrated range out-earns the full-range benchmark and beats HODL.
    function test_exit_win_chargesWithinBounds() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0); // exit block, meter touched
        (uint256 want, int256 excess, int256 h) = _expected(1e19);
        assertGt(excess, 0, "beats benchmark");
        assertGt(h, 0, "beats HODL");
        assertGt(want, 0);
        (uint256 lp, uint256 fee) = _remove(1e19);
        assertLe(fee, want, "never above the rule");
        assertApproxEqAbs(fee, want, 3, "split loses only rounding");
        assertLe(fee * 10_000, 2000 * uint256(h), "fee <= PERF * H");
        assertGt(lp, 0);
        assertEq(hook.getAccount(id, _pkC()).curator, address(0));
    }

    /// @dev One large move held: LVR and IL dominate, H < 0, so nothing is charged.
    function test_exit_loss_paysZero() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0);
        _step(5, -6e20); // big move up, held
        _step(3 * W, 0);
        _step(1, 0);
        (uint256 want, int256 excess, int256 h) = _expected(1e19);
        assertEq(want, 0);
        assertTrue(excess <= 0 || h <= 0);
        (, uint256 fee) = _remove(1e19);
        assertEq(fee, 0);
    }

    /// @dev Expect ExitFeeCharged for a full exit of the curated position, every field checked. fee0/fee1
    ///      come from a dry-run exit (snapshot + revert); benchmark, excess and H from the public views.
    function _expectExitFeeCharged(uint128 lRem) internal returns (uint256 fee0, uint256 fee1) {
        uint256[2] memory bench;
        (,, bench[0], bench[1]) = hook.pendingTotals(id, _pkC());
        (int256 excess, int256 h,) = _excessAndH();
        (fee0, fee1) = _dryRunFee(lRem);
        vm.expectEmit(true, true, true, true, address(hook));
        emit NetHook.ExitFeeCharged(
            id, address(modifyLiquidityRouter), CLO, CHI, SALT_C, fee0, fee1, bench[0], bench[1], excess, h
        );
    }

    /// @dev Curator claims an exit of lRem would mint, without keeping the exit.
    function _dryRunFee(uint128 lRem) internal returns (uint256 fee0, uint256 fee1) {
        uint256 snap = vm.snapshotState();
        (uint256 c0, uint256 c1) = _claims();
        _remove(lRem);
        (uint256 c0b, uint256 c1b) = _claims();
        vm.revertToState(snap);
        (fee0, fee1) = (c0b - c0, c1b - c1);
    }

    function test_exitFeeCharged_win_emitsAllFields() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0);
        (uint256 fee0, uint256 fee1) = _expectExitFeeCharged(1e19);
        (, uint256 fee) = _remove(1e19);
        assertGt(fee0 + fee1, 0, "fee charged");
        assertGt(fee, 0);
    }

    /// @dev Fee capped to 0 (H < 0): the event still fires, with fee0 = fee1 = 0, so off-chain replay sees
    ///      every exit of a Net account.
    function test_exitFeeCharged_loss_emitsZeroFee() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0);
        _step(5, -6e20);
        _step(3 * W, 0);
        _step(1, 0);
        (uint256 want,,) = _expected(1e19);
        assertEq(want, 0, "capped to 0");
        (uint256 fee0, uint256 fee1) = _expectExitFeeCharged(1e19);
        assertEq(fee0, 0);
        assertEq(fee1, 0);
        _remove(1e19);
    }

    /// @dev Two half withdrawals in one block charge the same as one full withdrawal.
    function test_exit_partialEqualsFull() public {
        _addCurated(1e19, _curatorData(2000));
        _step(3600, 0);
        _noise(30, 60);
        _step(W, 0);
        _step(1, 0);
        uint256 snap = vm.snapshotState();
        (, uint256 full) = _remove(1e19);
        vm.revertToState(snap);
        (, uint256 half1) = _remove(5e18);
        NetHook.Account memory a = hook.getAccount(id, _pkC());
        assertEq(a.curator, CURATOR, "account kept");
        (, uint256 half2) = _remove(5e18);
        assertGt(full, 0);
        assertApproxEqRel(half1 + half2, full, 1e12, "partial == full"); // 1e-6
    }

    /// @dev Random flow and exit fraction: the hook charges exactly the rule (up to split rounding) and
    ///      never more than PERF × φ × max(H, 0) or the withdrawn amounts.
    function testFuzz_exit_rule(uint256 seed, uint128 frac) public {
        _addCurated(1e19, _curatorData(2500));
        uint256 n = bound(seed % 1000, 3, 15);
        for (uint256 i; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            int256 amt = int256((seed >> 32) % 2e20) - 1e20;
            _step(uint32(seed % 1500), amt);
            if ((seed >> 200) % 2 == 0) swap(key, amt < 0, -(amt > 0 ? amt : -amt), "");
        }
        _step(1, 0);
        uint128 lRem = uint128(bound(frac, 1, 1e19));
        (uint256 want,, int256 h) = _expected(lRem);
        (uint256 lp, uint256 fee) = _remove(lRem);
        assertLe(fee, want);
        if (want > 0) assertApproxEqAbs(fee, want, 3);
        if (h <= 0) assertEq(fee, 0);
        else assertLe(fee * 10_000 * 1e19, 2500 * uint256(h) * lRem + 1e19 * 10_000);
        assertGt(lp, 0); // settlement: PoolManager reverts unless hook delta == claims minted
    }

    function _swapGas(bool zfo) internal returns (uint256 used) {
        uint256 g0 = gasleft();
        swap(key, zfo, -1e18, "");
        used = g0 - gasleft();
    }

    /// @dev Run with `forge test --mt test_gas_firstTouch --isolate -vvvv` and read the NetHook::beforeSwap
    ///      frames: isolated mode gives each swap its own transaction, so storage is cold as on chain.
    function test_gas_firstTouch() public {
        _step(1, 1e18);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        uint256 first = _swapGas(true); // first touch, same window
        uint256 second = _swapGas(true); // same block: guard returns early
        vm.roll(block.number + 1);
        vm.warp(((block.timestamp / W) + 1) * W + 3);
        uint256 closing = _swapGas(true); // first touch that closes a window (first close: 0 -> nonzero writes)
        vm.roll(block.number + 1);
        vm.warp(((block.timestamp / W) + 1) * W + 3);
        _swapGas(true); // steady-state window close (storage already nonzero)
        emit log_named_uint("swap, first touch in block", first);
        emit log_named_uint("swap, later in same block", second);
        emit log_named_uint("swap, first touch closing a window", closing);
        emit log_named_int("first-touch overhead vs guarded", int256(first) - int256(second));
        emit log_named_int("window-close overhead vs guarded", int256(closing) - int256(second));
    }

    // ---------------------------------------------------------------- 3b: range cap, griefed bitmap

    function _addFor(address cur, int24 lo, int24 hi, bytes32 salt, int256 l) internal {
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: l, salt: salt}),
            abi.encodePacked(bytes1(0x01), abi.encode(cur, uint16(1000)))
        );
    }

    function _pkFor(int24 lo, int24 hi, bytes32 salt) internal view returns (bytes32) {
        return Position.calculatePositionKey(address(modifyLiquidityRouter), lo, hi, salt);
    }

    /// @dev Spec §2.7: at most MAX_RANGES_PER_CURATOR live registered ranges per registrant; the last
    ///      removal frees a slot.
    function test_rangeCap_perCurator() public {
        address cur = address(0xCAFE);
        for (uint256 i; i < 4; i++) {
            int24 lo = int24(int256(i)) * 300 - 3000;
            _addFor(cur, lo, lo + 400, bytes32(i + 100), 1e18);
            assertTrue(hook.registered(id, _pkFor(lo, lo + 400, bytes32(i + 100))));
        }
        assertEq(hook.rangesOf(id, cur), 4);
        // Fifth: not registered, no account.
        _addFor(cur, 3000, 3400, bytes32(uint256(200)), 1e18);
        bytes32 pk5 = _pkFor(3000, 3400, bytes32(uint256(200)));
        assertFalse(hook.registered(id, pk5));
        assertEq(hook.getAccount(id, pk5).curator, address(0));
        // Another curator is unaffected.
        _addFor(address(0xBEEF), 3000, 3400, bytes32(uint256(201)), 1e18);
        assertTrue(hook.registered(id, _pkFor(3000, 3400, bytes32(uint256(201)))));
        // Full removal of one frees a slot.
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -3000, tickUpper: -2600, liquidityDelta: -1e18, salt: bytes32(uint256(100))
            }),
            ""
        );
        assertEq(hook.rangesOf(id, cur), 3);
        _addFor(cur, 3000, 3400, bytes32(uint256(202)), 1e18);
        assertTrue(hook.registered(id, _pkFor(3000, 3400, bytes32(uint256(202)))));
        assertEq(hook.rangesOf(id, cur), 4);
    }

    /// @dev Meter-only registrations count against the position owner.
    function test_rangeCap_meterOnlyCountsOwner() public {
        // setUp registered one meter-only range for the router.
        assertEq(hook.rangesOf(id, address(modifyLiquidityRouter)), 1);
    }

    function _closeGas(int256 amt) internal returns (uint256 used) {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 5);
        swap(key, amt > 0, -(amt > 0 ? amt : -amt), ""); // move the price; mean follows at the next close
        vm.roll(block.number + 1);
        vm.warp((block.timestamp / W + 2) * W + 1); // a whole window held: the next touch closes it
        uint256 g0 = gasleft();
        swap(key, true, -1e15, "");
        used = g0 - gasleft();
    }

    /// @dev Spec §4 item 9: window close with MAX_RANGES_PER_CURATOR × curators registered across the
    ///      mean's path (every tick spacing within ±5%), vs the same close with no extra ranges.
    function test_gas_griefedBitmap() public {
        uint256 snap = vm.snapshotState();
        uint256 clean = _closeGas(-2e20);
        vm.revertToState(snap);
        uint256 n;
        for (int24 lo = -500; lo <= 300; lo += 10) {
            address cur = address(uint160(0x10000 + uint256(n / 4)));
            _addFor(cur, lo, lo + 200, bytes32(n + 1000), 1e15);
            n++;
        }
        assertEq(n, 81);
        int24 m0 = hook.meanTick(id);
        uint256 griefed = _closeGas(-2e20);
        int24 m1 = hook.meanTick(id);
        assertGt(m1, 500, "mean path crosses every griefed tick above the start");
        uint256 crossings;
        for (int24 t = (m0 / 10) * 10 + 10; t <= m1; t += 10) {
            (,, uint32 refs) = hook.ticks(id, t);
            if (refs > 0) crossings++;
        }
        emit log_named_uint("ranges registered", n);
        emit log_named_uint("ticks crossed", crossings);
        emit log_named_uint("close, clean", clean);
        emit log_named_uint("close, griefed", griefed);
        emit log_named_uint("overhead per crossing", (griefed - clean) / crossings);
        // ≈ 2 SLOAD + 2 SSTORE (nonzero → nonzero, thanks to the +1 bias) + bitmap; v4 pays the same order
        // per initialized tick a swap crosses. Run with --isolate for cold-storage numbers.
        assertLt((griefed - clean) / crossings, 15_000, "per crossing");
    }
}
