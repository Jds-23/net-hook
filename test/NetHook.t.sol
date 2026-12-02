// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {BalanceDelta, toBalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {CurrencyLibrary, Currency} from "v4-core/src/types/Currency.sol";

import {NetHook} from "../src/NetHook.sol";
import {HookParams} from "./utils/HookParams.sol";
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
        ) ^ (0x4444 << 144);
        deployCodeTo("NetHook.sol:NetHook", HookParams.args(manager, uint128(1)), address(flags));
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

    // ---------------------------------------------------------------- meter only (#17)

    address constant CURATOR = address(0xC0FFEE);
    int24 constant CLO = -2000;
    int24 constant CHI = 2000;

    function _add(bytes32 salt, int256 l, bytes memory data) internal returns (BalanceDelta d) {
        d = modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: CLO, tickUpper: CHI, liquidityDelta: l, salt: salt}), data
        );
    }

    function _claims() internal view returns (uint256 c0, uint256 c1) {
        c0 = manager.balanceOf(CURATOR, currency0.toId());
        c1 = manager.balanceOf(CURATOR, currency1.toId());
    }

    /// @dev Many back-and-forth swaps inside each block: fees with little net price move.
    function _noise(uint256 rounds, uint32 dt) internal {
        for (uint256 i; i < rounds; i++) {
            _step(dt, 4e19);
            swap(key, false, -4e19, "");
        }
    }

    function test_permissions_noReturnDelta() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertFalse(p.afterRemoveLiquidityReturnDelta, "no remove return delta");
        assertFalse(p.afterAddLiquidityReturnDelta);
        assertFalse(p.beforeSwapReturnDelta);
        assertFalse(p.afterSwapReturnDelta);
        assertTrue(p.afterRemoveLiquidity, "deregistration");
        uint160 a = uint160(address(hook));
        assertEq(a & Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG, 0, "address has no return-delta flag");
        assertEq(a & Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG, 0);
    }

    /// @dev A registered position, opened with the phase-2 curator hookData, and an unregistered twin with
    ///      the same range and liquidity receive exactly the same amounts on a win: the hook takes nothing
    ///      and mints no claims.
    function test_remove_takesNothing_matchesUnregisteredTwin() public {
        bytes32 sReg = bytes32(uint256(7));
        bytes32 sTwin = bytes32(uint256(8));
        _add(sReg, 1e19, abi.encodePacked(bytes1(0x01), abi.encode(CURATOR, uint16(2000))));
        _add(sTwin, 1e19, "");
        assertTrue(hook.registered(id, Position.calculatePositionKey(address(modifyLiquidityRouter), CLO, CHI, sReg)));
        _step(3600, 0);
        _noise(40, 60);
        _step(W, 0);
        _step(1, 0);
        BalanceDelta dReg = _add(sReg, -1e19, "");
        BalanceDelta dTwin = _add(sTwin, -1e19, "");
        assertGt(dReg.amount0() + dReg.amount1(), 0);
        assertEq(dReg.amount0(), dTwin.amount0(), "token0: same as unregistered");
        assertEq(dReg.amount1(), dTwin.amount1(), "token1: same as unregistered");
        (uint256 c0, uint256 c1) = _claims();
        assertEq(c0 + c1, 0, "no ERC6909 fee");
        assertFalse(hook.registered(id, Position.calculatePositionKey(address(modifyLiquidityRouter), CLO, CHI, sReg)));
    }

    /// @dev The remove callback itself returns a zero hook delta, with or without a registration.
    function test_afterRemove_returnsZeroDelta() public {
        ModifyLiquidityParams memory p =
            ModifyLiquidityParams({tickLower: LO, tickUpper: HI, liquidityDelta: -1e18, salt: 0});
        vm.prank(address(manager));
        (bytes4 sel, BalanceDelta d) = hook.afterRemoveLiquidity(
            address(modifyLiquidityRouter), key, p, toBalanceDelta(1e18, 1e18), BalanceDelta.wrap(0), ""
        );
        assertEq(sel, hook.afterRemoveLiquidity.selector);
        assertEq(BalanceDelta.unwrap(d), 0);
    }

    /// @dev No per-position accounting: once a range is registered, a top-up and a partial removal in the
    ///      same block (meter already touched) write no hook storage at all.
    function test_noPerPositionWrites_topUpAndPartialRemove() public {
        bytes32 salt = bytes32(uint256(7));
        _step(1, 0);
        _add(salt, 1e19, abi.encodePacked(bytes1(0x01), abi.encode(CURATOR)));
        vm.record();
        _add(salt, 1e19, abi.encodePacked(bytes1(0x01), abi.encode(CURATOR)));
        _add(salt, -5e18, "");
        (, bytes32[] memory writes) = vm.accesses(address(hook));
        assertEq(writes.length, 0, "no hook storage written");
    }

    /// @dev hookData registrant: `0x01 ++ abi.encode(curator)`; the old `(curator, perfBps)` encoding is
    ///      accepted (perfBps ignored, even above MAX_PERF_BPS: the hook charges nothing).
    function test_register_hookDataRegistrant() public {
        _add(bytes32(uint256(1)), 1e19, abi.encodePacked(bytes1(0x01), abi.encode(CURATOR)));
        assertEq(
            hook.registrant(
                id, Position.calculatePositionKey(address(modifyLiquidityRouter), CLO, CHI, bytes32(uint256(1)))
            ),
            CURATOR
        );
        _add(bytes32(uint256(2)), 1e19, abi.encodePacked(bytes1(0x01), abi.encode(CURATOR, uint16(9999))));
        assertEq(hook.rangesOf(id, CURATOR), 2);
        // A zero registrant falls back to the position owner.
        _add(bytes32(uint256(3)), 1e19, abi.encodePacked(bytes1(0x01), abi.encode(address(0))));
        assertEq(hook.rangesOf(id, address(modifyLiquidityRouter)), 2);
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
            abi.encodePacked(bytes1(0x01), abi.encode(cur))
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
        // Fifth: not registered.
        _addFor(cur, 3000, 3400, bytes32(uint256(200)), 1e18);
        assertFalse(hook.registered(id, _pkFor(3000, 3400, bytes32(uint256(200)))));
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

    // ---------------------------------------------------------------- constructor time parameters

    function test_ctor_badTimeParams_reverts() public {
        vm.expectRevert(NetHook.BadTimeParams.selector);
        new NetHook(manager, 1, 0, 3600, 3600, HookParams.ADMIN); // zero window
        vm.expectRevert(NetHook.BadTimeParams.selector);
        new NetHook(manager, 1, 3601, 3600, 3600, HookParams.ADMIN); // low > high
        vm.expectRevert(NetHook.BadTimeParams.selector);
        new NetHook(manager, 1, 600, uint32(type(uint16).max) + 1, 3600, HookParams.ADMIN); // W does not fit Meter.window
        vm.expectRevert(NetHook.BadTimeParams.selector);
        new NetHook(manager, 1, 600, 3600, 0, HookParams.ADMIN); // zero floor
    }

    function test_ctor_prodTimeParams() public view {
        assertEq(hook.WINDOW_LOW_FEE(), 600);
        assertEq(hook.WINDOW_HIGH_FEE(), 3600);
        assertEq(hook.MIN_HOLD_FLOOR(), 3600);
        assertEq(hook.minHold(600), 3600);
        assertEq(hook.minHold(3600), 7200);
    }

    /// @dev Demo deployment (W = 30s, floor 60s) on a 5bp pool: the meter runs 30s windows.
    function test_demoTimeParams_30sWindow() public {
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
        ) ^ (0x5555 << 144);
        deployCodeTo("NetHook.sol:NetHook", HookParams.args(manager, uint128(1), 30, 30, 60), address(flags));
        NetHook demo = NetHook(address(flags));
        assertEq(demo.minHold(30), 60);
        assertEq(demo.minHold(45), 90);

        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(demo)), 500, SQRT_PRICE_1_1);
        PoolId did = k.toId();
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e21, salt: 0}), ""
        );
        NetHook.Meter memory m = demo.getMeter(did);
        assertEq(m.window, 30);
        uint32 wid = m.windowId;
        assertEq(wid, uint32(block.timestamp) / 30);

        // Last second of the window: no close.
        vm.roll(block.number + 1);
        vm.warp(uint256(wid + 1) * 30 - 1);
        vm.recordLogs();
        swap(k, true, -1e18, "");
        assertEq(_windowCloses(address(demo)), 0, "closed early");
        assertEq(demo.getMeter(did).windowId, wid);

        // First touch at the boundary closes window `wid`.
        vm.roll(block.number + 1);
        vm.warp(uint256(wid + 1) * 30);
        vm.expectEmit(true, false, false, false, address(demo));
        emit NetHook.WindowClosed(did, wid, 0, 0);
        swap(k, false, -1e18, "");
        assertEq(demo.getMeter(did).windowId, wid + 1);
    }

    function test_setFeeWindow_onlyAdmin() public {
        vm.expectRevert(NetHook.NotAdmin.selector);
        hook.setFeeWindow(10000, 120);
    }

    function test_setFeeWindow_rejectsBadFee() public {
        vm.startPrank(HookParams.ADMIN);
        vm.expectRevert(abi.encodeWithSelector(NetHook.UnsupportedFee.selector, uint24(1_000_001)));
        hook.setFeeWindow(1_000_001, 120);
        vm.expectRevert(abi.encodeWithSelector(NetHook.UnsupportedFee.selector, uint24(0x800000)));
        hook.setFeeWindow(0x800000, 120);
        vm.stopPrank();
    }

    function test_setFeeWindow_newTier() public {
        vm.expectEmit(true, false, false, true, address(hook));
        emit NetHook.FeeWindowSet(10000, 120);
        vm.prank(HookParams.ADMIN);
        hook.setFeeWindow(10000, 120);
        assertEq(hook.feeWindow(10000), 120);

        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), 10000, SQRT_PRICE_1_1);
        assertEq(hook.getMeter(k.toId()).window, 120);
    }

    function test_setFeeWindow_overrideLeavesExistingPools() public {
        vm.startPrank(HookParams.ADMIN);
        hook.setFeeWindow(500, 30);
        hook.setFeeWindow(100, 45);
        vm.stopPrank();

        assertEq(hook.getMeter(id).window, 600);
        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), 100, SQRT_PRICE_1_1);
        assertEq(hook.getMeter(k.toId()).window, 45);
    }

    function test_setFeeWindow_overwriteThenClear() public {
        vm.startPrank(HookParams.ADMIN);
        hook.setFeeWindow(3000, 90);
        hook.setFeeWindow(3000, 120);
        assertEq(hook.feeWindow(3000), 120);
        hook.setFeeWindow(3000, 0);
        vm.stopPrank();

        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        assertEq(hook.getMeter(k.toId()).window, 3600);
    }

    function _windowCloses(address emitter) internal returns (uint256 n) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == NetHook.WindowClosed.selector) n++;
        }
    }
}
