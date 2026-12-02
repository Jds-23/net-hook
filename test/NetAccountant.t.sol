// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm, console} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {INetVault} from "../src/interfaces/INetVault.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
import {INetAccountant} from "../src/interfaces/INetAccountant.sol";
import {SqrtPriceX96, Shares, Token1} from "../src/types/Units.sol";
import {Valuation} from "../src/accounting/ExitFee.sol";

contract NetAccountantTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;
    using CurrencyLibrary for Currency;

    NetHook hook;
    NetVault vault;
    PoolId id;
    uint32 constant W = 600;
    address constant CURATOR = address(0xC0FFEE);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    bytes32 constant EXIT_FEE = keccak256("ExitFee(address,uint256,uint256,int256,int256)");
    bytes32 constant DEPOSITED = keccak256("Deposited(address,uint256,uint256,uint256,uint128)");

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
        vault = new NetVault(manager, hook, key, CURATOR, 2000, -2000, 2000, 50, 50);
        _fund(ALICE);
        _fund(BOB);
    }

    function _fund(address who) internal {
        MockERC20(Currency.unwrap(currency0)).transfer(who, 1e24);
        MockERC20(Currency.unwrap(currency1)).transfer(who, 1e24);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(vault), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _step(uint32 dt, int256 amount) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + dt);
        if (amount != 0) {
            swap(key, amount > 0, -(amount > 0 ? amount : -amount), "");
        } else {
            modifyLiquidityRouter.modifyLiquidity(
                key, ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 0, salt: 0}), ""
            );
        }
    }

    function _noise(uint256 rounds, uint32 dt) internal {
        for (uint256 i; i < rounds; i++) {
            _step(dt, 4e19);
            swap(key, false, 4e19, "");
        }
    }

    function _sHat() internal view returns (uint160 h) {
        (h,) = hook.closeState(id);
    }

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

    // ---------------------------------------------------------------- fixed scenario

    uint256[] internal rec; // recorded outcomes, in order
    uint256[4] internal gasUsed; // deposit (top-up), withdraw (partial), rebalance, emergencyWithdraw

    function _push(uint256 v) internal {
        rec.push(v);
    }

    /// @dev Record every ExitFee / Deposited emitted by the vault since the last `vm.recordLogs`.
    function _pushLogs() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(vault)) continue;
            bytes32 eventTopic = logs[i].topics[0];
            if (eventTopic == EXIT_FEE) {
                (uint256 feeToken0, uint256 feeToken1, int256 excessOverHurdle, int256 pnlVsHodl) =
                    abi.decode(logs[i].data, (uint256, uint256, int256, int256));
                _push(feeToken0);
                _push(feeToken1);
                _push(uint256(excessOverHurdle)); // E': the event reports the excess after the carry
                _push(uint256(pnlVsHodl));
            } else if (eventTopic == DEPOSITED) {
                (,,, uint128 benchmarkLiquidity) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint128));
                _push(benchmarkLiquidity);
            }
        }
    }

    function _dep(address who, uint256 amount0, uint256 amount1) internal returns (uint256 gasSpent) {
        vm.recordLogs();
        vm.prank(who);
        gasSpent = gasleft();
        uint256 shares = vault.deposit(amount0, amount1, 0);
        gasSpent -= gasleft();
        _push(shares);
        _pushLogs();
    }

    function _exit(address who, uint256 shares, bool emergency) internal returns (uint256 gasSpent) {
        (uint256 curatorToken0Before, uint256 curatorToken1Before) =
            (currency0.balanceOf(CURATOR), currency1.balanceOf(CURATOR));
        vm.recordLogs();
        vm.prank(who);
        gasSpent = gasleft();
        (uint256 out0, uint256 out1) = emergency ? vault.emergencyWithdraw(shares, who) : vault.withdraw(shares, who);
        gasSpent -= gasleft();
        _push(out0);
        _push(out1);
        _push(currency0.balanceOf(CURATOR) - curatorToken0Before);
        _push(currency1.balanceOf(CURATOR) - curatorToken1Before);
        _pushLogs();
    }

    /// @dev Two LPs, a top-up after the minimum hold (merge + carry), a rebalance with a swap, a guarded partial
    ///      exit, an emergency exit at +2% drift and a full exit.
    function _scenario() internal {
        _dep(ALICE, 1e20, 1e20);
        _dep(BOB, 5e19, 8e19);
        _step(3600, 0);
        _noise(20, 60);
        _step(W, 0);
        _step(1, 0);
        gasUsed[0] = _dep(ALICE, 3e19, 3e19); // top-up
        _noise(10, 60);
        _step(W, 0);
        _step(1, 0);
        SwapParams memory rebalanceSwap =
            SwapParams({zeroForOne: true, amountSpecified: -2e19, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1});
        vm.prank(CURATOR);
        uint256 gasBefore = gasleft();
        uint256 rebalanceCost = vault.rebalance(-1000, 1400, rebalanceSwap);
        gasUsed[2] = gasBefore - gasleft();
        _push(rebalanceCost);
        _noise(10, 60);
        _step(W, 0);
        _step(1, 0);
        _moveTo(_sHat());
        gasUsed[1] = _exit(ALICE, vault.balanceOf(ALICE) / 2, false);
        int24 hatTick = TickMath.getTickAtSqrtPrice(_sHat());
        _moveTo(TickMath.getSqrtPriceAtTick(hatTick + 200)); // +2% drift: only the emergency exit passes
        gasUsed[3] = _exit(BOB, vault.balanceOf(BOB), true);
        _step(60, 0);
        _moveTo(_sHat());
        _exit(ALICE, vault.balanceOf(ALICE), false);
        _push(vault.totalSupply());
        _push(vault.idleToken0());
        _push(vault.idleToken1());
    }

    /// @dev Outcomes of `_scenario` on the base branch (feat/epic14-18-redeploy, before the split), in the
    ///      order recorded: deposits (shares, ℓ_f), rebalance cost, exits (out0, out1, curator +0, +1, ExitFee
    ///      fee0, fee1, E', H), then supply and idle. The split is a pure move: every value is equal, with
    ///      one deliberate exception. The model change "report E' instead of the pre-carry excess" (user
    ///      approved) re-baselines the reported excess at indices 13, 21 and 29 to E' = excess − hurdleCarry.
    ///      Fees, shares, ℓ_f, tokens and H are unchanged to the wei.
    ///        13: ALICE has a carry of 30825083995117635 (top-up after MIN_HOLD): 13005766643253139 − carry
    ///        21: BOB never topped up, carry 0: unchanged
    ///        29: ALICE's carry after the partial exit is ⌈carry/2⌉ = 15412541997558818:
    ///            −62635974933418375 − 15412541997558818
    function _base() internal pure returns (uint256[34] memory r) {
        r = [
            uint256(200009999999999999999), // ALICE deposit: shares
            100000000124987501173, // ℓ_f
            100005001313538281161, // BOB deposit: shares
            50000000062493750587,
            59808374326168002816, // ALICE top-up: shares
            129951121069338340242, // ℓ_f after the merge
            401055956227051490, // rebalance cost
            57727480131807955310, // ALICE partial withdraw: out0
            72426701417750052584,
            0, // curator token0
            0,
            0, // ExitFee fee0
            0,
            uint256(int256(-17819317351864496)), // E' (was excess 13005766643253139; E' ≤ 0 after the carry: no fee)
            958678942399777478, // H
            39275952944110242855, // BOB emergencyWithdraw at +2%: out0
            60766644235208357099,
            2358064573395691, // curator token0
            3648330855755140,
            2358064573395691, // ExitFee fee0
            3648330855755140,
            29581027767439602, // E' (= excess, no carry)
            408800745783081045, // H
            57730833757329910720, // ALICE full withdraw: out0
            72429959189521186230,
            0,
            0,
            0,
            0,
            uint256(int256(-78048516930977193)), // E' < 0 (was excess −62635974933418375)
            485822600983997079, // H
            0, // totalSupply
            0, // idle0
            0 // idle1
        ];
    }

    function test_scenario_matchesBase() public {
        _scenario();
        uint256[34] memory want = _base();
        assertEq(rec.length, want.length, "outcome count");
        for (uint256 i; i < want.length; i++) {
            assertEq(rec[i], want[i], vm.toString(i));
        }
        console.log("gas deposit(top-up) withdraw(partial) rebalance emergencyWithdraw");
        console.log(gasUsed[0], gasUsed[1], gasUsed[2], gasUsed[3]);
    }

    // ---------------------------------------------------------------- accountant wiring

    function test_accountant_createdByVault() public view {
        NetAccountant acc = NetAccountant(address(vault.accountant()));
        assertEq(address(acc), vm.computeCreateAddress(address(vault), 1), "CREATE from the vault, nonce 1");
        assertEq(address(acc.vault()), address(vault));
        assertEq(address(acc.hook()), address(hook));
        assertEq(address(acc.poolManager()), address(manager));
        assertEq(PoolId.unwrap(acc.poolId()), PoolId.unwrap(id));
        assertEq(acc.perfBps(), vault.perfBps());
    }

    function test_accountant_mutatorsOnlyVault() public {
        _dep(ALICE, 1e20, 1e20);
        NetAccountant acc = NetAccountant(address(vault.accountant()));
        SqrtPriceX96 sqrtPriceHat = SqrtPriceX96.wrap(_sHat());
        Shares lpShares = Shares.wrap(vault.balanceOf(ALICE));
        Valuation memory atHat = Valuation(sqrtPriceHat, Token1.wrap(1));
        address[3] memory callers = [ALICE, CURATOR, address(this)];
        for (uint256 i; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert(INetAccountant.NotVault.selector);
            acc.onDeposit(ALICE, 1e18, 1e18, sqrtPriceHat, Shares.wrap(0));
            vm.expectRevert(INetAccountant.NotVault.selector);
            acc.onWithdraw(ALICE, Shares.wrap(1), lpShares, atHat);
            vm.expectRevert(INetAccountant.NotVault.selector);
            acc.onEmergencyWithdraw(ALICE, Shares.wrap(1), lpShares, atHat, atHat);
            vm.stopPrank();
        }
        assertEq(acc.getAccount(ALICE).benchmark.liquidity, rec[1], "account untouched");
    }
}
