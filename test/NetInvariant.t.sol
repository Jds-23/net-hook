// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

/// @notice Spec §4 item 10 (and 8): random swaps, adds, removes, vault deposits / withdrawals /
///         rebalances and time jumps. Σ vault fees taken ≤ PERF × Σ φ·max(0, H) at each exit; direct
///         removes are never charged (the hook is a meter only); a swap never reverts in the meter; the
///         meter's first-touch state and the range registration stay consistent.
/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 60
/// forge-config: default.invariant.fail-on-revert = false
contract NetInvariantTest is StdInvariant, Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;
    using CurrencyLibrary for Currency;

    NetHook hook;
    NetVault vault;
    PoolId id;
    address constant CURATOR = address(0xC0FFEE);
    uint16 constant PERF = 2500;
    address[2] lps = [address(0xA11CE), address(0xB0B)];

    int24[3] los = [int24(-2000), -600, 1000];
    int24[3] his = [int24(2000), 600, 3000];

    // ghosts
    uint256 public feeTaken; // token1 at P̂ at each exit
    uint256 public feeBound; // Σ PERF·φ·max(0, H) + rounding slack
    uint256 public exits;
    uint256 public removes; // direct (non-vault) removals
    uint256 public claimsMinted; // ERC6909 claims minted to the curator; must stay 0
    uint256 public swapReverts;
    bytes public lastSwapRevert;
    uint256 public calls;
    mapping(address => bool) public merged; // the LP's open account has taken a top-up (#22)
    uint256 public carryGrewOnExit; // a withdrawal raised an LP's hwmCarry; must stay 0
    uint256 public carriesSet; // top-ups that crystallised a hurdle (coverage)
    uint256 public driftBypass; // a guarded deposit / withdraw passed outside MAX_DRIFT_BPS; must stay 0
    uint256 public emergencyExits; // exits through emergencyWithdraw (coverage)
    uint256 public rebalBypass; // a rebalance passed outside MAX_DRIFT_BPS or inside the cooldown; must stay 0
    uint256 public rebalances; // successful rebalances (coverage)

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
        vault = new NetVault(manager, hook, key, CURATOR, PERF, -2000, 2000, 50, 50, 1 days, 200, 1 hours);
        for (uint256 i; i < 2; i++) {
            MockERC20(Currency.unwrap(currency0)).transfer(lps[i], 1e26);
            MockERC20(Currency.unwrap(currency1)).transfer(lps[i], 1e26);
            vm.startPrank(lps[i]);
            MockERC20(Currency.unwrap(currency0)).approve(address(vault), type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }

        bytes4[] memory sel = new bytes4[](8);
        sel[7] = this.h_noise.selector;
        sel[0] = this.h_swap.selector;
        sel[1] = this.h_warp.selector;
        sel[2] = this.h_add.selector;
        sel[3] = this.h_remove.selector;
        sel[4] = this.h_deposit.selector;
        sel[5] = this.h_withdraw.selector;
        sel[6] = this.h_rebalance.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: sel}));
        targetContract(address(this));
    }

    // ---------------------------------------------------------------- helpers

    function _sHat() internal view returns (uint160 s) {
        (s,) = hook.closeState(id);
    }

    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        return NetMath.value0(a0, _sHat(), false) + a1;
    }

    function _newBlock(uint256 dt) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + dt);
    }

    /// @dev Touch the meter in this block without moving the price, so exit views match the exit.
    function _poke() internal {
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 0, salt: 0}), ""
        );
    }

    function _pk(uint256 i) internal view returns (bytes32) {
        return Position.calculatePositionKey(address(modifyLiquidityRouter), los[i], his[i], bytes32(i + 1));
    }

    function _bound(uint256 shares, uint256 all, int256 h) internal pure returns (uint256) {
        if (h <= 0) return 0;
        return uint256(h) * shares / all * PERF / 10_000 + 3; // + split rounding
    }

    // ---------------------------------------------------------------- handlers

    function h_swap(uint256 amt, bool zfo, bool exactOut) external {
        calls++;
        int256 a = int256(bound(amt, 1e15, 1e20));
        try swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zfo,
                amountSpecified: exactOut ? a : -a,
                sqrtPriceLimitX96: zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {} catch (bytes memory r) {
            // Only reverts raised inside a hook call count (v4 wraps them); v4's own price-limit and
            // liquidity reverts are not the meter's.
            if (r.length >= 4 && bytes4(r) == CustomRevert.WrappedError.selector) {
                swapReverts++;
                lastSwapRevert = r;
            }
        }
    }

    /// @dev Round trips inside each block: fees with no block-start price move (a winning flow).
    function h_noise(uint256 rounds, uint256 amt) external {
        calls++;
        rounds = bound(rounds, 1, 20);
        int256 a = int256(bound(amt, 1e18, 5e19));
        PoolSwapTest.TestSettings memory ts = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        for (uint256 k; k < rounds; k++) {
            _newBlock(60);
            swapRouter.swap(key, SwapParams(true, -a, TickMath.MIN_SQRT_PRICE + 1), ts, "");
            swapRouter.swap(key, SwapParams(false, a, TickMath.MAX_SQRT_PRICE - 1), ts, "");
        }
    }

    function h_warp(uint256 dt) external {
        calls++;
        _newBlock(bound(dt, 0, 4000));
    }

    function h_add(uint256 i, uint256 l) external {
        calls++;
        i = i % 3;
        int256 dl = int256(bound(l, 1e16, 1e20));
        bool fresh = manager.getPositionLiquidity(id, _pk(i)) == 0;
        // The test router asserts an add costs tokens; fees owed above a small add's principal fail that.
        try modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: los[i], tickUpper: his[i], liquidityDelta: dl, salt: bytes32(i + 1)}),
            fresh ? abi.encodePacked(bytes1(0x01), abi.encode(CURATOR)) : bytes("")
        ) {} catch {}
    }

    function h_remove(uint256 i, uint256 frac, uint256 dt) external {
        calls++;
        i = i % 3;
        bytes32 pk = _pk(i);
        uint128 l = manager.getPositionLiquidity(id, pk);
        if (l == 0) return;
        _newBlock(bound(dt, 0, 2000));
        _poke();
        uint128 lRem = uint128(bound(frac, 1, l));
        uint256 c0 = manager.balanceOf(CURATOR, currency0.toId());
        uint256 c1 = manager.balanceOf(CURATOR, currency1.toId());
        try modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: los[i],
                tickUpper: his[i],
                liquidityDelta: -int256(uint256(lRem)),
                salt: bytes32(i + 1)
            }),
            ""
        ) {} catch {
            return; // the test router asserts a removal returns tokens; dust removals can return 0
        }
        claimsMinted += manager.balanceOf(CURATOR, currency0.toId()) - c0;
        claimsMinted += manager.balanceOf(CURATOR, currency1.toId()) - c1;
        removes++;
    }

    /// @dev Exact |p/P̂ − 1| ≤ MAX_DRIFT_BPS on the squares (the vault's sqrt-form check is stricter by
    ///      rounding only).
    function _withinDrift() internal view returns (bool) {
        (uint160 s,,,) = manager.getSlot0(id);
        uint160 h = _sHat();
        uint256 p = uint256(s) * s * 10_000;
        uint256 q = uint256(h) * h;
        uint256 b = vault.MAX_DRIFT_BPS();
        return p <= q * (10_000 + b) && p >= q * (10_000 - b);
    }

    /// @dev Swap the live price to exactly P̂ (same block: P̂ does not move).
    function _toPHat() internal {
        (uint160 s,,,) = manager.getSlot0(id);
        uint160 h = _sHat();
        if (s == h) return;
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: s > h, amountSpecified: -1e30, sqrtPriceLimitX96: h}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev #24: outside the drift cap, half the calls bring the live price back to P̂ first (deposits keep
    ///      happening), the other half check the guard reverts.
    function h_deposit(uint256 who, uint256 amt) external {
        calls++;
        address lp = lps[who % 2];
        uint256 a = bound(amt, 1e16, 1e21);
        bool topUp = vault.balanceOf(lp) > 0;
        _poke(); // the vault's own poke can close a window and move P̂; read P̂ after it, as the guard does
        bool drifted = !_withinDrift();
        if (drifted && amt % 2 == 0) {
            _toPHat();
            drifted = false;
        }
        vm.prank(lp);
        try vault.deposit(a, a, 0) {
            if (drifted) driftBypass++;
            if (topUp) merged[lp] = true;
            if (topUp && vault.accountant().getLp(lp).hwmCarry > 0) carriesSet++;
        } catch {}
    }

    /// @dev Outside the drift cap the guarded withdraw must revert and the LP exits through
    ///      `emergencyWithdraw`; its fee is bounded by PERF·φ·max(0, H) with H the one it charged (emitted).
    function h_withdraw(uint256 who, uint256 frac, uint256 dt) external {
        calls++;
        address lp = lps[who % 2];
        uint256 sh = vault.balanceOf(lp);
        if (sh == 0) return;
        _newBlock(bound(dt, 0, 2000));
        _poke();
        uint256 shares = bound(frac, 1, sh);
        (,, int256 h) = vault.accountant().previewExitFee(lp, shares);
        uint256 c0 = currency0.balanceOf(CURATOR);
        uint256 c1 = currency1.balanceOf(CURATOR);
        uint256 carry = vault.accountant().getLp(lp).hwmCarry;
        if (_withinDrift()) {
            vm.prank(lp);
            vault.withdraw(shares, lp);
        } else {
            vm.prank(lp);
            try vault.withdraw(shares, lp) {
                driftBypass++;
            } catch {
                vm.recordLogs();
                vm.prank(lp);
                vault.emergencyWithdraw(shares, lp);
                h = _chargedH();
                emergencyExits++;
            }
        }
        if (vault.accountant().getLp(lp).hwmCarry > carry) carryGrewOnExit++;
        if (shares == sh) merged[lp] = false;
        uint256 fee = _value(currency0.balanceOf(CURATOR) - c0, currency1.balanceOf(CURATOR) - c1);
        feeTaken += fee;
        feeBound += _bound(shares, sh, h);
        exits++;
    }

    /// @dev H of the last recorded `ExitFee`.
    function _chargedH() internal returns (int256 h) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].emitter == address(vault) && logs[i - 1].topics[0] == NetVault.ExitFee.selector) {
                (,,, h) = abi.decode(logs[i - 1].data, (uint256, uint256, int256, int256));
                return h;
            }
        }
        revert("no ExitFee");
    }

    /// @dev Outside the drift cap, even amounts bring the live price back to P̂ first; a rebalance that passes
    ///      outside the cap or inside the cooldown is counted as a bypass.
    function h_rebalance(int256 center, uint256 width, uint256 amt, bool zfo) external {
        calls++;
        if (vault.totalSupply() == 0) return;
        int24 c = int24(bound(center, -3000, 3000) / 10 * 10);
        int24 w = int24(int256(bound(width, 30, 300))) * 10;
        int256 a = -int256(bound(amt, 0, 1e18));
        _poke(); // as in h_deposit: read P̂ after the poke that can close a window
        if (!_withinDrift() && amt % 2 == 0) _toPHat();
        bool drifted = !_withinDrift();
        uint256 last = vault.lastRebalTs();
        bool tooSoon = last != 0 && block.timestamp < last + vault.MIN_REBAL_INTERVAL();
        vm.prank(CURATOR);
        try vault.rebalance(
            c - w,
            c + w,
            SwapParams({
                zeroForOne: zfo,
                amountSpecified: a,
                sqrtPriceLimitX96: zfo ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            })
        ) {
            if (drifted || tooSoon) rebalBypass++;
            rebalances++;
        } catch {}
    }

    /// @dev Coverage, visible with -vv.
    function afterInvariant() external {
        emit log_named_uint("exits", exits);
        emit log_named_uint("top-ups with carry", carriesSet);
        emit log_named_uint("emergency exits", emergencyExits);
        emit log_named_uint("rebalances", rebalances);
        emit log_named_uint("fees taken (token1)", feeTaken);
        emit log_named_uint("fee bound (token1)", feeBound);
    }

    /// @dev The handlers reach the fee path: a winning hold charges a vault LP within the bound the
    ///      invariant checks, while the same win on a direct registered position is charged nothing.
    function test_handlers_chargeWithinBound() public {
        this.h_deposit(0, 1e20);
        this.h_add(0, 1e20);
        this.h_warp(3600);
        this.h_noise(20, 4e19);
        this.h_noise(20, 4e19);
        this.h_warp(700);
        this.h_withdraw(0, type(uint256).max, 1);
        uint256 afterVault = feeTaken;
        assertGt(afterVault, 0, "vault LP charged");
        this.h_remove(0, type(uint256).max, 1);
        assertEq(feeTaken, afterVault, "direct position not charged");
        assertEq(removes, 1);
        assertEq(claimsMinted, 0);
        assertEq(exits, 1);
        assertLe(feeTaken, feeBound);
    }

    /// @dev The handlers reach the drift paths (#24): after a one-sided move an odd-amount deposit is refused,
    ///      an even one aligns the price first, and a withdraw goes through `emergencyWithdraw` within the bound.
    function test_handlers_driftPaths() public {
        this.h_deposit(0, 1e20);
        this.h_warp(3600);
        this.h_noise(20, 4e19);
        this.h_swap(5e19, true, false); // one-sided: ≈ 10% in p
        assertFalse(_withinDrift());
        uint256 sh = vault.balanceOf(lps[1]);
        this.h_deposit(1, 1e20 + 1); // odd: no align, refused
        assertEq(vault.balanceOf(lps[1]), sh, "refused outside the cap");
        this.h_withdraw(0, type(uint256).max, 0);
        assertEq(emergencyExits, 1, "emergency exit");
        assertEq(exits, 1);
        this.h_deposit(1, 1e20); // even: align, then deposit
        assertGt(vault.balanceOf(lps[1]), sh, "deposited after aligning");
        assertEq(driftBypass, 0);
        assertLe(feeTaken, feeBound);
    }

    /// @dev The rebalance handler reaches its paths: a drifted odd-amount call is refused, an even one aligns
    ///      and passes, the next is refused by the cooldown, and one an interval later passes.
    function test_handlers_rebalancePaths() public {
        this.h_deposit(0, 1e20);
        this.h_warp(60);
        this.h_swap(5e19, true, false); // one-sided: ≈ 10% in p
        this.h_rebalance(0, 100, 1e18 + 1, true); // odd: no align, Drift
        assertEq(rebalances, 0, "refused outside the cap");
        this.h_rebalance(0, 100, 1e18, true); // even: align, then rebalance
        assertEq(rebalances, 1, "rebalanced after aligning");
        this.h_rebalance(0, 100, 2e18, false);
        assertEq(rebalances, 1, "cooldown");
        this.h_warp(vault.MIN_REBAL_INTERVAL());
        this.h_rebalance(0, 100, 2e18, false);
        assertEq(rebalances, 2, "after the interval");
        assertEq(rebalBypass, 0);
        assertGt(vault.windowCostBps(), 0);
        assertLe(vault.windowCostBps(), vault.MAX_REBAL_WINDOW_BPS());
    }

    // ---------------------------------------------------------------- invariants

    function invariant_feeBoundedByPerfTimesH() public view {
        assertLe(feeTaken, feeBound, "sum fees <= PERF * sum phi * max(0, H)");
    }

    /// @dev #22 carry rules: only a top-up merge sets hwmCarry; a withdrawal only scales it down, and a full
    ///      exit clears it with the account.
    function invariant_carryOnlyFromMerges() public view {
        assertEq(carryGrewOnExit, 0, "an exit never raises the carry");
        for (uint256 i; i < 2; i++) {
            NetAccountant.Lp memory p = vault.accountant().getLp(lps[i]);
            if (!merged[lps[i]]) assertEq(p.hwmCarry, 0, "no carry without a top-up");
            if (p.entryTs == 0) assertEq(p.hwmCarry, 0, "closed account holds no carry");
        }
    }

    /// @dev #24: deposit and withdraw never pass with the live price outside MAX_DRIFT_BPS of P̂.
    function invariant_driftGuard() public view {
        assertEq(driftBypass, 0, "guarded vault action outside the drift cap");
    }

    /// @dev Rebalance guards: no rebalance outside the drift cap or the cooldown, and the window's summed
    ///      cost never passes its cap.
    function invariant_rebalGuards() public view {
        assertEq(rebalBypass, 0, "rebalance outside the drift cap or the cooldown");
        assertLe(vault.windowCostBps(), vault.MAX_REBAL_WINDOW_BPS(), "window cost <= cap");
    }

    function invariant_meterNeverRevertsASwap() public view {
        assertEq(swapReverts, 0, vm.toString(lastSwapRevert));
    }

    function invariant_meterConsistent() public view {
        NetHook.Meter memory m = hook.getMeter(id);
        assertLe(m.lastBlock, block.number);
        assertLe(m.lastTs, block.timestamp);
        assertEq(m.windowId, m.lastTs / m.window, "window id follows the last touch");
    }

    function invariant_vaultSolvent() public view {
        assertGe(currency0.balanceOf(address(vault)), vault.idle0());
        assertGe(currency1.balanceOf(address(vault)), vault.idle1());
        assertEq(vault.balanceOf(lps[0]) + vault.balanceOf(lps[1]), vault.totalSupply());
        if (vault.totalSupply() == 0) assertEq(vault.liquidity(), 0);
    }

    function invariant_hookTakesNothing() public view {
        assertEq(claimsMinted, 0, "no ERC6909 fee on a direct remove");
        for (uint256 c; c < 2; c++) {
            Currency cur = c == 0 ? currency0 : currency1;
            assertEq(cur.balanceOf(address(hook)), 0, "hook holds no tokens");
            assertEq(manager.balanceOf(address(hook), cur.toId()), 0, "hook holds no claims");
        }
    }

    function invariant_registrationTracksPositions() public view {
        uint256 live;
        for (uint256 i; i < 3; i++) {
            bytes32 pk = _pk(i);
            if (manager.getPositionLiquidity(id, pk) == 0) assertFalse(hook.registered(id, pk), "deregistered");
            if (hook.registered(id, pk)) {
                assertEq(hook.registrant(id, pk), CURATOR, "hookData registrant");
                live++;
            }
        }
        assertEq(hook.rangesOf(id, CURATOR), live, "cap counts live ranges");
        bytes32 vpk = vault.positionKey();
        if (vault.liquidity() == 0) assertFalse(hook.registered(id, vpk), "empty vault deregistered");
        assertEq(hook.rangesOf(id, address(vault)), hook.registered(id, vpk) ? 1 : 0, "vault uses one slot");
    }
}
