// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";

import {NetHook} from "../src/NetHook.sol";
import {NetVault} from "../src/NetVault.sol";
import {NetAccountant} from "../src/NetAccountant.sol";
import {NetVaultFactory} from "../src/NetVaultFactory.sol";
import {LibClone} from "solady/utils/LibClone.sol";
import {BatchExecutor} from "./BatchExecutor.sol";

/// @notice Same deployment as Deploy.s.sol, sent as EIP-7702 batches from an EOA delegated to
///         BatchExecutor. Every contract is created through the CREATE2 factory, so all addresses are
///         known up front; calls that need msg.sender = EOA (mint, approve, initialize, liquidity,
///         deposit) run inside the batch, where the EOA calls itself.
/// @dev This script never broadcasts. forge simulates under cancun (solc 0.8.26), which cannot run a
///      7702-delegated EOA, so it dry-runs the batches with vm.etch(EOA, executor runtime) and writes
///      the calldata to broadcast/7702/ for `cast send`:
///        EOA=<addr> forge script script/Deploy7702.s.sol --rpc-url https://sepolia.unichain.org
///        cast send 0x4e59b44847b379578588920cA78FbF26c0B4956C $(cat broadcast/7702/executor.hex) --account <acct>
///        cast send $EOA $(cat broadcast/7702/batchA.hex) --auth <executor> --account <acct>   # delegate + A
///        cast send $EOA $(cat broadcast/7702/batchB.hex) --account <acct>
///        cast send $EOA $(cat broadcast/7702/smoke.hex) --account <acct>   # optional register/deregister smoke
///      To add a vault to a deployment built from other bytecode (CREATE2 addresses no longer match), pin it
///      with HOOK, TOKEN0, TOKEN1, LP_ROUTER and SWAP_ROUTER: batch A is then empty, and on a live pool
///      batch B leaves out the pool init and background liquidity. An already delegated EOA keeps its
///      executor.
contract Deploy7702 is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant UNICHAIN_SEPOLIA_POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    string constant OUT = "broadcast/7702/";
    uint16 constant VAULT_PERF = 2000;
    uint16 constant VAULT_CAP = 50;

    struct Plan {
        address eoa;
        IPoolManager pm;
        uint128 minL;
        uint32 wLow; // NetHook time parameters (seconds)
        uint32 wHigh;
        uint32 holdFloor;
        address admin;
        address executor;
        bytes32 hookSalt;
        address hook;
        address t0;
        address t1;
        address lpRouter;
        address swapRouter;
        address accountantImpl;
        address vaultImpl;
        address factory;
        address vault; // clone made by the factory (CREATE2, salt scoped to the EOA)
        address accountant; // clone made by the vault at initialize (CREATE, nonce 1)
        PoolKey key;
        bool pinned;
        bool poolLive;
    }

    function run() external {
        Plan memory p;
        p.eoa = vm.envAddress("EOA");
        p.pm = IPoolManager(vm.envOr("POOL_MANAGER", UNICHAIN_SEPOLIA_POOL_MANAGER));
        p.minL = uint128(vm.envOr("MIN_REGISTER_L", uint256(1e15)));
        p.wLow = uint32(vm.envOr("WINDOW_LOW", uint256(600)));
        p.wHigh = uint32(vm.envOr("WINDOW_HIGH", uint256(3600)));
        p.holdFloor = uint32(vm.envOr("MIN_HOLD_FLOOR", uint256(3600)));
        p.admin = vm.envOr("ADMIN", p.eoa);
        require(address(p.pm).code.length > 0, "no PoolManager at POOL_MANAGER");
        require(CREATE2_DEPLOYER.code.length > 0, "no CREATE2 factory");
        _addresses(p);
        (uint160 liveSqrtPrice,,,) = p.pm.getSlot0(p.key.toId());
        p.poolLive = liveSqrtPrice != 0;

        BatchExecutor.Call[] memory a = _batchA(p);
        BatchExecutor.Call[] memory b = _batchB(p);
        BatchExecutor.Call[] memory smoke = _smoke(p);

        vm.createDir(OUT, true);
        vm.writeFile(
            string.concat(OUT, "executor.hex"),
            vm.toString(abi.encodePacked(bytes32(0), type(BatchExecutor).creationCode))
        );
        vm.writeFile(string.concat(OUT, "batchA.hex"), vm.toString(abi.encodeCall(BatchExecutor.execute, (a))));
        vm.writeFile(string.concat(OUT, "batchB.hex"), vm.toString(abi.encodeCall(BatchExecutor.execute, (b))));
        vm.writeFile(string.concat(OUT, "smoke.hex"), vm.toString(abi.encodeCall(BatchExecutor.execute, (smoke))));

        _dryRun(p, a, b, smoke);
        _log(p);
    }

    // ------------------------------------------------------------------ addresses

    function _addresses(Plan memory p) internal view {
        p.executor = _delegate(p.eoa);
        if (p.executor == address(0)) p.executor = _c2(bytes32(0), type(BatchExecutor).creationCode);
        p.pinned = vm.envOr("HOOK", address(0)) != address(0);
        if (p.pinned) _pinned(p);
        else _predicted(p);
        p.key = PoolKey({
            currency0: Currency.wrap(p.t0),
            currency1: Currency.wrap(p.t1),
            fee: 500,
            tickSpacing: 10,
            hooks: IHooks(p.hook)
        });
        p.accountantImpl = _c2(_salt(p, "accountantImpl"), _accountantImplCode(p));
        p.vaultImpl = _c2(_salt(p, "vaultImpl"), _vaultImplCode(p));
        p.factory = _c2(_salt(p, "factory"), _factoryCode(p));
        p.vault = LibClone.predictDeterministicAddress(
            p.vaultImpl, _vaultArgs(p), keccak256(abi.encode(p.eoa, _salt(p, "vault"))), p.factory
        );
        p.accountant = vm.computeCreateAddress(p.vault, 1);
    }

    function _pinned(Plan memory p) internal view {
        p.hook = vm.envAddress("HOOK");
        address tokenA = vm.envAddress("TOKEN0");
        address tokenB = vm.envAddress("TOKEN1");
        (p.t0, p.t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        p.lpRouter = vm.envAddress("LP_ROUTER");
        p.swapRouter = vm.envAddress("SWAP_ROUTER");
        require(p.hook.code.length > 0, "no code at HOOK");
        require(p.t0.code.length > 0 && p.t1.code.length > 0, "no code at TOKEN0/TOKEN1");
        require(p.lpRouter.code.length > 0 && p.swapRouter.code.length > 0, "no code at LP_ROUTER/SWAP_ROUTER");
    }

    function _predicted(Plan memory p) internal pure {
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
        );
        (p.hook, p.hookSalt) = _mine(flags, _hookCode(p));
        address ta = _c2(_salt(p, "NTA"), _tokenCode("Net Test A", "NTA"));
        address tb = _c2(_salt(p, "NTB"), _tokenCode("Net Test B", "NTB"));
        (p.t0, p.t1) = ta < tb ? (ta, tb) : (tb, ta);
        p.lpRouter = _c2(_salt(p, "lpRouter"), _lpRouterCode(p));
        p.swapRouter = _c2(_salt(p, "swapRouter"), _swapRouterCode(p));
    }

    function _delegate(address eoa) internal view returns (address) {
        bytes memory code = eoa.code;
        if (code.length != 23 || bytes3(bytes32(code)) != 0xef0100) return address(0);
        return address(uint160(uint256(bytes32(code)) >> 72));
    }

    /// @dev HookMiner.find, minus its "no code yet" filter: the first matching salt is stable across
    ///      reruns, so a resumed run finds the hook it already deployed instead of mining a new one.
    function _mine(uint160 flags, bytes memory initCode) internal pure returns (address hook, bytes32 salt) {
        bytes32 h = keccak256(initCode);
        for (uint256 i; i < 160_444; i++) {
            hook = vm.computeCreate2Address(bytes32(i), h, CREATE2_DEPLOYER);
            if (uint160(hook) & Hooks.ALL_HOOK_MASK == flags) return (hook, bytes32(i));
        }
        revert("could not mine hook salt");
    }

    /// @dev EOA-scoped salts: a rerun from another EOA never collides with this deployment. Non-default
    ///      time parameters (a demo pool) are part of the salt, so they get their own tokens, routers and
    ///      vault; the defaults keep the original prod salts. The hook salt is mined from its init code,
    ///      which already holds the parameters.
    function _salt(Plan memory p, string memory tag) internal pure returns (bytes32) {
        if (_defaultTime(p)) return keccak256(abi.encode(p.eoa, tag));
        return keccak256(abi.encode(p.eoa, tag, p.wLow, p.wHigh, p.holdFloor));
    }

    function _defaultTime(Plan memory p) internal pure returns (bool) {
        return p.wLow == 600 && p.wHigh == 3600 && p.holdFloor == 3600;
    }

    function _hookCode(Plan memory p) internal pure returns (bytes memory) {
        return
            abi.encodePacked(
                type(NetHook).creationCode, abi.encode(p.pm, p.minL, p.wLow, p.wHigh, p.holdFloor, p.admin)
            );
    }

    function _c2(bytes32 salt, bytes memory initCode) internal pure returns (address) {
        return vm.computeCreate2Address(salt, keccak256(initCode), CREATE2_DEPLOYER);
    }

    function _tokenCode(string memory name, string memory sym) internal pure returns (bytes memory) {
        return abi.encodePacked(type(MockERC20).creationCode, abi.encode(name, sym, uint8(18)));
    }

    function _lpRouterCode(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodePacked(type(PoolModifyLiquidityTest).creationCode, abi.encode(p.pm));
    }

    function _swapRouterCode(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodePacked(type(PoolSwapTest).creationCode, abi.encode(p.pm));
    }

    function _accountantImplCode(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodePacked(type(NetAccountant).creationCode, abi.encode(p.pm, p.hook));
    }

    function _vaultImplCode(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodePacked(type(NetVault).creationCode, abi.encode(p.pm, p.hook, p.accountantImpl));
    }

    function _factoryCode(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodePacked(type(NetVaultFactory).creationCode, abi.encode(p.vaultImpl));
    }

    /// @dev The vault's clone args, as NetVaultFactory packs them for `_createVault`.
    function _vaultArgs(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodePacked(
            p.eoa,
            PoolId.unwrap(p.key.toId()),
            p.t0,
            p.t1,
            p.key.fee,
            p.key.tickSpacing,
            VAULT_PERF,
            VAULT_CAP,
            VAULT_CAP
        );
    }

    function _createVault(Plan memory p) internal pure returns (bytes memory) {
        return abi.encodeCall(
            NetVaultFactory.createVault,
            (p.key, p.eoa, VAULT_PERF, -2000, 2000, VAULT_CAP, VAULT_CAP, _salt(p, "vault"))
        );
    }

    // ------------------------------------------------------------------ batches

    function _create(bytes32 salt, bytes memory initCode) internal pure returns (BatchExecutor.Call memory) {
        return BatchExecutor.Call(CREATE2_DEPLOYER, 0, abi.encodePacked(salt, initCode));
    }

    function _call(address target, bytes memory data) internal pure returns (BatchExecutor.Call memory) {
        return BatchExecutor.Call(target, 0, data);
    }

    /// @dev Deploys: hook, tokens, routers. Tokens and routers use EOA-scoped salts and do not depend on
    ///      the hook, so a redeploy from the same EOA (new hook bits, #18) reuses them: any of those
    ///      already on-chain is left out (the factory reverts on an occupied address).
    function _batchA(Plan memory p) internal view returns (BatchExecutor.Call[] memory c) {
        if (p.pinned) return c;
        BatchExecutor.Call[5] memory all = [
            _create(p.hookSalt, _hookCode(p)),
            _create(_salt(p, "NTA"), _tokenCode("Net Test A", "NTA")),
            _create(_salt(p, "NTB"), _tokenCode("Net Test B", "NTB")),
            _create(_salt(p, "lpRouter"), _lpRouterCode(p)),
            _create(_salt(p, "swapRouter"), _swapRouterCode(p))
        ];
        address ta = _c2(_salt(p, "NTA"), _tokenCode("Net Test A", "NTA"));
        address tb = _c2(_salt(p, "NTB"), _tokenCode("Net Test B", "NTB"));
        address[5] memory at = [p.hook, ta, tb, p.lpRouter, p.swapRouter];
        uint256 n;
        for (uint256 i; i < 5; i++) {
            if (at[i].code.length == 0) n++;
        }
        c = new BatchExecutor.Call[](n);
        n = 0;
        for (uint256 i; i < 5; i++) {
            if (at[i].code.length == 0) c[n++] = all[i];
        }
    }

    /// @dev Vault, then the EOA's setup: mint, approvals, pool init, background liquidity, first deposit.
    function _batchB(Plan memory p) internal view returns (BatchExecutor.Call[] memory c) {
        BatchExecutor.Call[15] memory all;
        bool[15] memory include;
        uint256 i;
        include[i] = p.accountantImpl.code.length == 0;
        all[i++] = _create(_salt(p, "accountantImpl"), _accountantImplCode(p));
        include[i] = p.vaultImpl.code.length == 0;
        all[i++] = _create(_salt(p, "vaultImpl"), _vaultImplCode(p));
        include[i] = p.factory.code.length == 0;
        all[i++] = _create(_salt(p, "factory"), _factoryCode(p));
        include[i] = true;
        all[i++] = _call(p.factory, _createVault(p));
        include[i] = true;
        all[i++] = _call(p.t0, abi.encodeCall(MockERC20.mint, (p.eoa, 1e30)));
        include[i] = true;
        all[i++] = _call(p.t1, abi.encodeCall(MockERC20.mint, (p.eoa, 1e30)));
        address[3] memory spenders = [p.lpRouter, p.swapRouter, p.vault];
        for (uint256 j; j < 3; j++) {
            include[i] = true;
            all[i++] = _call(p.t0, abi.encodeCall(ERC20.approve, (spenders[j], type(uint256).max)));
            include[i] = true;
            all[i++] = _call(p.t1, abi.encodeCall(ERC20.approve, (spenders[j], type(uint256).max)));
        }
        include[i] = !p.poolLive;
        all[i++] =
            _call(address(p.pm), abi.encodeCall(IPoolManager.initialize, (p.key, TickMath.getSqrtPriceAtTick(0))));
        include[i] = !p.poolLive;
        all[i++] = _call(
            p.lpRouter,
            abi.encodeWithSignature(
                "modifyLiquidity((address,address,uint24,int24,address),(int24,int24,int256,bytes32),bytes)",
                p.key,
                ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e21, salt: 0}),
                bytes("")
            )
        );
        include[i] = true;
        all[i++] = _call(p.vault, abi.encodeCall(NetVault.deposit, (1e20, 1e20, 0)));
        assert(i == all.length);
        uint256 n;
        for (uint256 k; k < all.length; k++) {
            if (include[k]) n++;
        }
        c = new BatchExecutor.Call[](n);
        n = 0;
        for (uint256 k; k < all.length; k++) {
            if (include[k]) c[n++] = all[k];
        }
    }

    /// @dev Registered add then full remove in one tx: the meter must register and deregister the range.
    function _smoke(Plan memory p) internal pure returns (BatchExecutor.Call[] memory c) {
        c = new BatchExecutor.Call[](2);
        bytes32 salt = bytes32(uint256(0x5307e));
        string memory sig = "modifyLiquidity((address,address,uint24,int24,address),(int24,int24,int256,bytes32),bytes)";
        c[0] = _call(
            p.lpRouter,
            abi.encodeWithSignature(
                sig,
                p.key,
                ModifyLiquidityParams({tickLower: -1000, tickUpper: 1000, liquidityDelta: 1e18, salt: salt}),
                abi.encodePacked(bytes1(0x01), abi.encode(p.eoa))
            )
        );
        c[1] = _call(
            p.lpRouter,
            abi.encodeWithSignature(
                sig,
                p.key,
                ModifyLiquidityParams({tickLower: -1000, tickUpper: 1000, liquidityDelta: -1e18, salt: salt}),
                bytes("")
            )
        );
    }

    // ------------------------------------------------------------------ dry run

    function _dryRun(
        Plan memory p,
        BatchExecutor.Call[] memory a,
        BatchExecutor.Call[] memory b,
        BatchExecutor.Call[] memory smoke
    ) internal {
        require(p.eoa.code.length == 0 || p.eoa.code.length == 23, "EOA has unexpected code");
        vm.etch(p.eoa, type(BatchExecutor).runtimeCode);
        if (p.hook.code.length == 0) console.log("gas batch A  ", _exec(p.eoa, a));
        else console.log("batch A      already on-chain, skipped");
        require(p.hook.code.length > 0 && p.lpRouter.code.length > 0 && p.swapRouter.code.length > 0, "A");
        if (p.poolLive) console.log("pool live, batch B leaves out init and background liquidity");
        if (p.vault.code.length == 0) console.log("gas batch B  ", _exec(p.eoa, b));
        else console.log("batch B      already on-chain, skipped");
        console.log("batch B calls", b.length);
        (uint160 sqrtP,,,) = p.pm.getSlot0(p.key.toId());
        require(sqrtP != 0, "pool not initialised");
        require(NetVault(p.vault).balanceOf(p.eoa) > 0, "no vault shares");
        require(NetVault(p.vault).curator() == p.eoa, "curator");
        require(address(NetVault(p.vault).accountant()) == p.accountant, "accountant address");
        require(p.accountant.code.length > 0, "no accountant code");
        vm.recordLogs();
        console.log("gas smoke    ", _exec(p.eoa, smoke));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool reg;
        bool dereg;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != p.hook) continue;
            if (logs[i].topics[0] == NetHook.RangeRegistered.selector) reg = true;
            if (logs[i].topics[0] == NetHook.RangeDeregistered.selector) dereg = true;
        }
        require(reg && dereg, "smoke: range not registered and deregistered");
    }

    function _exec(address eoa, BatchExecutor.Call[] memory c) internal returns (uint256 used) {
        uint256 g = gasleft();
        vm.prank(eoa);
        BatchExecutor(payable(eoa)).execute(c);
        used = g - gasleft();
    }

    function _log(Plan memory p) internal pure {
        console.log("EOA          ", p.eoa);
        console.log("executor     ", p.executor);
        console.log("PoolManager  ", address(p.pm));
        console.log("NetHook      ", p.hook);
        console.log("token0       ", p.t0);
        console.log("token1       ", p.t1);
        console.log("lpRouter     ", p.lpRouter);
        console.log("swapRouter   ", p.swapRouter);
        console.log("NetAccountant impl", p.accountantImpl);
        console.log("NetVault impl", p.vaultImpl);
        console.log("NetVaultFactory", p.factory);
        console.log("NetVault     ", p.vault);
        console.log("NetAccountant", p.accountant);
        console.log("W low/high, min hold floor", p.wLow, p.wHigh, p.holdFloor);
        console.log("hook admin   ", p.admin);
        console.log("poolId");
        console.logBytes32(PoolId.unwrap(p.key.toId()));
    }
}
