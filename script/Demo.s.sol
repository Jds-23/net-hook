// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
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

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetVaultFactory} from "../src/NetVaultFactory.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
import {NetAccountant} from "../src/NetAccountant.sol";

/// @notice Step-by-step LP demo on a fast NetHook (W 30 s, min hold 60 s), one phase per forge invocation.
///         `script/demo.sh` drives the phases and waits in real time between them. The LP is PRIVATE_KEY;
///         the curator (vault curator and trader) is CURATOR_PRIVATE_KEY. Phase state lives in DEMO_STATE.
contract Demo is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    address constant SWAP_ROUTER = 0x7d7AC71d302c291C1b9c64f6156Ef87560911375;
    address constant LP_ROUTER = 0x4B19b8933D13710F36E058b656862776a450186B;

    uint24 constant FEE = 3000;
    int24 constant SPACING = 60;
    int24 constant FULL = 887220;
    int24 constant VAULT_LO = -1980;
    int24 constant VAULT_HI = 1980;
    int24 constant REBAL_LO = -960;
    int24 constant REBAL_HI = 960;
    uint16 constant PERF_BPS = 2000;
    uint16 constant CAP_BPS = 50;
    uint256 constant LP_AMOUNT = 1000e18;
    uint256 constant CURATOR_MINT = 100_000e18;
    uint256 constant ROUND_AMOUNT = 150e18;
    uint128 constant BACKGROUND_L = 1e21;

    struct Env {
        IPoolManager pm;
        PoolSwapTest swapRouter;
        PoolModifyLiquidityTest lpRouter;
        NetHook hook;
        uint256 lpKey;
        uint256 curatorKey;
        address lp;
        address curator;
    }

    struct State {
        string name;
        string sym0;
        string sym1;
        PoolKey key;
        NetVault vault;
    }

    struct Result {
        uint256 deposited0;
        uint256 deposited1;
        uint256 out0;
        uint256 out1;
        NetAccountant.PnlSinceEntry pnl;
        int256 netVault;
        int256 netBench;
        uint256 fee;
        int256 excess;
        int256 hodl;
        uint256 cut0;
        uint256 cut1;
    }

    /// @notice Deploys the user's token pair, creates the pool on the demo hook, adds background
    ///         liquidity and deploys a vault run by the curator.
    function prepare(string calldata name) external {
        Env memory e = _env();
        _checkName(name);
        require(e.hook.WINDOW_HIGH_FEE() == 30 && e.hook.MIN_HOLD_FLOOR() == 60, "DEMO_HOOK is not a 30/30/60 hook");
        console.log(string.concat("Hi ", name, "! LP ", vm.toString(e.lp), ", curator ", vm.toString(e.curator)));

        vm.startBroadcast(e.curatorKey);
        MockERC20 ta = new MockERC20(string.concat(name, " Token"), name, 18);
        MockERC20 tb = new MockERC20(string.concat(name, " X Token"), string.concat("x", name), 18);
        console.log(string.concat("deployed ", ta.symbol(), " ", vm.toString(address(ta))));
        console.log(string.concat("deployed ", tb.symbol(), " ", vm.toString(address(tb))));
        (MockERC20 t0, MockERC20 t1) = address(ta) < address(tb) ? (ta, tb) : (tb, ta);
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(t0)),
            currency1: Currency.wrap(address(t1)),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: IHooks(address(e.hook))
        });
        for (uint256 i; i < 2; i++) {
            MockERC20 t = i == 0 ? t0 : t1;
            t.mint(e.lp, LP_AMOUNT);
            t.mint(e.curator, CURATOR_MINT);
            t.approve(address(e.lpRouter), type(uint256).max);
            t.approve(address(e.swapRouter), type(uint256).max);
        }
        console.log(string.concat("minted ", _fmt(LP_AMOUNT), " of each to you, ", _fmt(CURATOR_MINT), " to the curator"));
        e.pm.initialize(key, TickMath.getSqrtPriceAtTick(0));
        console.log(string.concat("created pool ", t0.symbol(), "/", t1.symbol(), " fee 0.30% at tick 0"));
        console.logBytes32(PoolId.unwrap(key.toId()));
        e.lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -FULL, tickUpper: FULL, liquidityDelta: int256(uint256(BACKGROUND_L)), salt: 0}), ""
        );
        console.log("curator added full-range background liquidity");
        NetVault vault = _deployVault(e, key);
        vm.stopBroadcast();
        console.log(string.concat("deployed vault ", vm.toString(address(vault)), " range [-1980, 1980), curator cut 20% of excess"));

        _save(State({name: name, sym0: t0.symbol(), sym1: t1.symbol(), key: key, vault: vault}));
    }

    /// @dev Implementations, factory, then the vault as a clone (stack: kept out of `setup`).
    function _deployVault(Env memory e, PoolKey memory key) internal returns (NetVault) {
        NetVaultFactory factory = new NetVaultFactory(new NetVault(e.pm, e.hook, new NetAccountant(e.pm, e.hook)));
        return factory.createVault(key, e.curator, PERF_BPS, VAULT_LO, VAULT_HI, CAP_BPS, CAP_BPS, bytes32(0));
    }

    /// @notice The LP approves the vault and deposits both tokens.
    function deposit() external {
        Env memory e = _env();
        State memory s = _load();
        vm.startBroadcast(e.lpKey);
        MockERC20(Currency.unwrap(s.key.currency0)).approve(address(s.vault), LP_AMOUNT);
        MockERC20(Currency.unwrap(s.key.currency1)).approve(address(s.vault), LP_AMOUNT);
        uint256 shares = s.vault.deposit(LP_AMOUNT, LP_AMOUNT, 0);
        vm.stopBroadcast();
        console.log(string.concat("deposited up to ", _fmt(LP_AMOUNT), " ", s.sym0, " + ", _fmt(LP_AMOUNT), " ", s.sym1));
        console.log(string.concat("received ", _fmt(shares), " vault shares"));
    }

    /// @notice One market round by the curator: sells token0, then buys the same amount back.
    function round(uint256 i) external {
        Env memory e = _env();
        State memory s = _load();
        int24 before = _tick(e, s);
        vm.startBroadcast(e.curatorKey);
        _swap(e, s, true, -int256(ROUND_AMOUNT));
        int24 low = _tick(e, s);
        _swap(e, s, false, int256(ROUND_AMOUNT));
        vm.stopBroadcast();
        console.log(string.concat("round ", vm.toString(i), ": trader sells then buys back ", _fmt(ROUND_AMOUNT), " ", s.sym0));
        console.log(string.concat("  tick ", vm.toString(before), " -> ", vm.toString(low), " -> ", vm.toString(_tick(e, s))));
        _snapshot(e, s);
    }

    /// @notice The curator narrows the vault range to [-960, 960) without a swap.
    function rebalance() external {
        Env memory e = _env();
        State memory s = _load();
        vm.startBroadcast(e.curatorKey);
        uint256 cost = s.vault.rebalance(REBAL_LO, REBAL_HI, SwapParams({zeroForOne: true, amountSpecified: 0, sqrtPriceLimitX96: 0}));
        vm.stopBroadcast();
        console.log(string.concat("curator rebalanced the vault to [-960, 960), swap cost ", _fmt(cost)));
        _snapshot(e, s);
    }

    /// @notice Zero-liquidity touch of the background position, so the meter closes a due window.
    function poke() external {
        Env memory e = _env();
        State memory s = _load();
        vm.startBroadcast(e.curatorKey);
        e.lpRouter.modifyLiquidity(s.key, ModifyLiquidityParams({tickLower: -FULL, tickUpper: FULL, liquidityDelta: 0, salt: 0}), "");
        vm.stopBroadcast();
        console.log(string.concat("meter poked, mean tick ", vm.toString(e.hook.meanTick(s.key.toId()))));
    }

    /// @notice The LP withdraws every share; the exit fee goes to the curator. Writes the result to DEMO_RESULT.
    function payout() external {
        Env memory e = _env();
        State memory s = _load();
        NetAccountant a = s.vault.accountant();
        Result memory r;
        uint256 shares = s.vault.balanceOf(e.lp);
        NetAccountant.Lp memory account = a.getLp(e.lp);
        (r.deposited0, r.deposited1) = (account.x0Dep, account.y0Dep);
        r.pnl = a.pendingPnlSinceEntry(e.lp);
        (r.netVault, r.netBench) = a.pendingNet(e.lp);
        (r.fee, r.excess, r.hodl) = a.previewExitFee(e.lp, shares);

        (uint256 c0, uint256 c1) = _balances(s, e.curator);
        vm.startBroadcast(e.lpKey);
        (r.out0, r.out1) = s.vault.withdraw(shares, e.lp);
        vm.stopBroadcast();
        (uint256 d0, uint256 d1) = _balances(s, e.curator);
        (r.cut0, r.cut1) = (d0 - c0, d1 - c1);
        console.log(string.concat("withdrew ", _fmt(r.out0), " ", s.sym0, " + ", _fmt(r.out1), " ", s.sym1));
        _writeResult(s, r);
    }

    function _writeResult(State memory s, Result memory r) internal {
        string memory o = "result";
        vm.serializeString(o, "sym0", s.sym0);
        vm.serializeString(o, "sym1", s.sym1);
        vm.serializeString(o, "deposited0", _fmt(r.deposited0));
        vm.serializeString(o, "deposited1", _fmt(r.deposited1));
        vm.serializeString(o, "received0", _fmt(r.out0));
        vm.serializeString(o, "received1", _fmt(r.out1));
        vm.serializeString(o, "vaultFees", _fmt(r.pnl.vaultFees));
        vm.serializeString(o, "vaultLvr", _fmt(r.pnl.vaultLvr));
        vm.serializeString(o, "rebalanceCost", _fmt(r.pnl.rebalanceCost));
        vm.serializeString(o, "netVault", _fmtS(r.netVault));
        vm.serializeString(o, "netBenchmark", _fmtS(r.netBench));
        vm.serializeString(o, "excess", _fmtS(r.excess));
        vm.serializeString(o, "hodlPnl", _fmtS(r.hodl));
        vm.serializeString(o, "curatorFee", _fmt(r.fee));
        vm.serializeString(o, "cut0", _fmt(r.cut0));
        vm.serializeString(o, "cut1", _fmt(r.cut1));
        vm.serializeString(o, "perfPct", vm.toString(uint256(s.vault.perfBps()) / 100));
        string memory json = vm.serializeString(o, "profitAfterCut", _fmtS(r.hodl - int256(r.fee)));
        vm.createDir("broadcast/demo", true);
        vm.writeJson(json, vm.envOr("DEMO_RESULT", string("broadcast/demo/result.json")));
    }

    function _swap(Env memory e, State memory s, bool zeroForOne, int256 amountSpecified) internal {
        e.swapRouter.swap(
            s.key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _snapshot(Env memory e, State memory s) internal view {
        NetAccountant a = s.vault.accountant();
        NetAccountant.PnlSinceEntry memory t = a.pendingPnlSinceEntry(e.lp);
        (int256 netVault, int256 netBench) = a.pendingNet(e.lp);
        uint256 held = block.timestamp - a.getLp(e.lp).entryTs;
        console.log(string.concat("  held ", vm.toString(held), "s | vault fees ", _fmt(t.vaultFees), "  LVR ", _fmt(t.vaultLvr), "  rebalance cost ", _fmt(t.rebalanceCost)));
        console.log(string.concat("  benchmark fees ", _fmt(t.benchmarkFees), "  LVR ", _fmt(t.benchmarkLvr), " | net vault ", _fmtS(netVault), " vs benchmark ", _fmtS(netBench)));
    }

    function _tick(Env memory e, State memory s) internal view returns (int24 tick) {
        (, tick,,) = e.pm.getSlot0(s.key.toId());
    }

    function _balances(State memory s, address who) internal view returns (uint256, uint256) {
        return (
            MockERC20(Currency.unwrap(s.key.currency0)).balanceOf(who),
            MockERC20(Currency.unwrap(s.key.currency1)).balanceOf(who)
        );
    }

    function _env() internal view returns (Env memory e) {
        e.pm = IPoolManager(vm.envOr("POOL_MANAGER", POOL_MANAGER));
        e.swapRouter = PoolSwapTest(payable(vm.envOr("SWAP_ROUTER", SWAP_ROUTER)));
        e.lpRouter = PoolModifyLiquidityTest(payable(vm.envOr("LP_ROUTER", LP_ROUTER)));
        e.hook = NetHook(vm.envAddress("DEMO_HOOK"));
        e.lpKey = vm.envUint("PRIVATE_KEY");
        e.curatorKey = vm.envUint("CURATOR_PRIVATE_KEY");
        e.lp = vm.addr(e.lpKey);
        e.curator = vm.addr(e.curatorKey);
    }

    function _statePath() internal view returns (string memory) {
        return vm.envOr("DEMO_STATE", string("broadcast/demo/state.json"));
    }

    function _save(State memory s) internal {
        string memory o = "demo";
        vm.serializeString(o, "name", s.name);
        vm.serializeString(o, "sym0", s.sym0);
        vm.serializeString(o, "sym1", s.sym1);
        vm.serializeAddress(o, "token0", Currency.unwrap(s.key.currency0));
        vm.serializeAddress(o, "token1", Currency.unwrap(s.key.currency1));
        vm.serializeAddress(o, "hook", address(s.key.hooks));
        vm.serializeBytes32(o, "poolId", PoolId.unwrap(s.key.toId()));
        vm.serializeAddress(o, "accountant", address(s.vault.accountant()));
        string memory json = vm.serializeAddress(o, "vault", address(s.vault));
        vm.createDir("broadcast/demo", true);
        vm.writeJson(json, _statePath());
    }

    function _load() internal view returns (State memory s) {
        string memory json = vm.readFile(_statePath());
        s.name = vm.parseJsonString(json, ".name");
        s.sym0 = vm.parseJsonString(json, ".sym0");
        s.sym1 = vm.parseJsonString(json, ".sym1");
        s.vault = NetVault(vm.parseJsonAddress(json, ".vault"));
        s.key = PoolKey({
            currency0: Currency.wrap(vm.parseJsonAddress(json, ".token0")),
            currency1: Currency.wrap(vm.parseJsonAddress(json, ".token1")),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: IHooks(vm.parseJsonAddress(json, ".hook"))
        });
    }

    function _checkName(string calldata name) internal pure {
        bytes memory b = bytes(name);
        require(b.length > 0 && b.length <= 5, "name must be 1-5 characters");
        for (uint256 i; i < b.length; i++) {
            bytes1 c = b[i];
            require((c >= "A" && c <= "Z") || (c >= "0" && c <= "9"), "name must be A-Z or 0-9");
        }
    }

    function _fmt(uint256 v) internal pure returns (string memory) {
        bytes memory frac = bytes(vm.toString((v % 1e18) / 1e14 + 1e4));
        frac[0] = ".";
        return string.concat(vm.toString(v / 1e18), string(frac));
    }

    function _fmtS(int256 v) internal pure returns (string memory) {
        return v < 0 ? string.concat("-", _fmt(uint256(-v))) : _fmt(uint256(v));
    }
}
