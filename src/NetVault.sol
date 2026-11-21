// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

import {NetHook} from "./NetHook.sol";
import {NetMath} from "./libraries/NetMath.sol";

/// @title NetVault (phase 3: per-LP accounts)
/// @notice A curated vault holding one v4 range on a Net pool. LPs hold non-transferable shares. Each LP
///         has its own benchmark, HODL cap and high-water mark (spec §2.5: "per LP account, never per
///         position"), so a curator cannot harvest a fee on one range while losing on the next.
/// @dev The vault's position is registered with the hook meter-only (hookData `0x01`): the hook keeps
///      no account and takes no exit fee for it; the vault does the accounting with the hook's views.
contract NetVault is ERC20, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using SafeTransferLib for ERC20;

    error NotPoolManager();
    error NotCurator();
    error NonTransferable();
    error NativeUnsupported();
    error NotRegistered();
    error ZeroLiquidity();
    error ZeroShares();
    error Slippage();
    error InsufficientShares();

    event Deposited(address indexed lp, uint256 amount0, uint256 amount1, uint256 shares);
    event Withdrawn(address indexed lp, uint256 shares, uint256 amount0, uint256 amount1);

    uint8 internal constant DEPOSIT = 0;
    uint8 internal constant WITHDRAW = 1;
    bytes internal constant REGISTER = hex"01"; // meter-only registration

    IPoolManager public immutable poolManager;
    NetHook public immutable hook;
    address public immutable curator;
    uint16 public immutable perfBps;
    PoolId public immutable id;
    Currency internal immutable c0;
    Currency internal immutable c1;
    uint24 internal immutable fee;
    int24 internal immutable tickSpacing;

    int24 public tickLower;
    int24 public tickUpper;
    uint256 public idle0; // tokens held by the vault outside the position (collected fees, leftovers)
    uint256 public idle1;

    constructor(
        IPoolManager _poolManager,
        NetHook _hook,
        PoolKey memory key_,
        address _curator,
        uint16 _perfBps,
        int24 _tickLower,
        int24 _tickUpper
    ) ERC20("Net vault share", "NETV", 18) {
        if (key_.currency0.isAddressZero()) revert NativeUnsupported();
        if (_perfBps > _hook.MAX_PERF_BPS()) revert NetHook.PerfTooHigh(_perfBps);
        poolManager = _poolManager;
        hook = _hook;
        curator = _curator;
        perfBps = _perfBps;
        id = key_.toId();
        c0 = key_.currency0;
        c1 = key_.currency1;
        fee = key_.fee;
        tickSpacing = key_.tickSpacing;
        tickLower = _tickLower;
        tickUpper = _tickUpper;
    }

    // ================================================================== shares are not transferable

    function transfer(address, uint256) public pure override returns (bool) {
        revert NonTransferable();
    }

    function transferFrom(address, address, uint256) public pure override returns (bool) {
        revert NonTransferable();
    }

    // ================================================================== entry points

    /// @notice Deposit up to the given amounts at the current range (pulled from the caller).
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares) external returns (uint256 shares) {
        shares = abi.decode(
            poolManager.unlock(abi.encode(DEPOSIT, abi.encode(msg.sender, amount0Max, amount1Max, minShares))),
            (uint256)
        );
    }

    /// @notice Redeem `shares` for the caller's pro-rata part of the position and idle balances.
    function withdraw(uint256 shares, address to) external returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(WITHDRAW, abi.encode(msg.sender, shares, to))), (uint256, uint256)
        );
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (uint8 action, bytes memory args) = abi.decode(data, (uint8, bytes));
        _sync();
        if (action == DEPOSIT) {
            (address lp, uint256 a0, uint256 a1, uint256 minShares) =
                abi.decode(args, (address, uint256, uint256, uint256));
            return abi.encode(_deposit(lp, a0, a1, minShares));
        }
        (address lp_, uint256 shares, address to) = abi.decode(args, (address, uint256, address));
        (uint256 o0, uint256 o1) = _withdraw(lp_, shares, to);
        return abi.encode(o0, o1);
    }

    // ================================================================== internals

    function _key() internal view returns (PoolKey memory) {
        return PoolKey(c0, c1, fee, tickSpacing, IHooks(address(hook)));
    }

    function positionKey() public view returns (bytes32) {
        return Position.calculatePositionKey(address(this), tickLower, tickUpper, 0);
    }

    function liquidity() public view returns (uint128) {
        return poolManager.getPositionLiquidity(id, positionKey());
    }

    function _modify(int256 delta) internal returns (BalanceDelta callerDelta, BalanceDelta fees) {
        (callerDelta, fees) = poolManager.modifyLiquidity(
            _key(),
            ModifyLiquidityParams({tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: delta, salt: 0}),
            REGISTER
        );
    }

    /// @dev Touch the meter and collect the position's fees into idle (zero-delta poke).
    function _sync() internal {
        if (liquidity() == 0) return;
        (BalanceDelta d,) = _modify(0);
        _takeToIdle(d);
    }

    function _takeToIdle(BalanceDelta d) internal {
        if (d.amount0() > 0) {
            uint256 a = uint256(int256(d.amount0()));
            poolManager.take(c0, address(this), a);
            idle0 += a;
        }
        if (d.amount1() > 0) {
            uint256 a = uint256(int256(d.amount1()));
            poolManager.take(c1, address(this), a);
            idle1 += a;
        }
    }

    function _pay(Currency c, address from, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.sync(c);
        if (from == address(this)) ERC20(Currency.unwrap(c)).safeTransfer(address(poolManager), amount);
        else ERC20(Currency.unwrap(c)).safeTransferFrom(from, address(poolManager), amount);
        poolManager.settle();
    }

    /// @dev Token1 value of the whole vault at √P̂.
    function _vaultValue(uint160 s) internal view returns (uint256) {
        return NetMath.positionValue(liquidity(), tickLower, tickUpper, s) + NetMath.value0(idle0, s, false) + idle1;
    }

    function _sHat() internal view returns (uint160 s) {
        (s,) = hook.closeState(id);
    }

    function _deposit(address lp, uint256 a0Max, uint256 a1Max, uint256 minShares) internal returns (uint256 shares) {
        uint160 s = _sHat();
        uint256 vBefore = _vaultValue(s);
        uint256 supply = totalSupply;

        (uint160 sqrtP,,,) = poolManager.getSlot0(id);
        uint128 l = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), a0Max, a1Max
        );
        if (l == 0) revert ZeroLiquidity();
        (BalanceDelta d, BalanceDelta f) = _modify(int256(uint256(l)));
        if (!hook.registered(id, positionKey())) revert NotRegistered();
        // Principal paid in = −(callerDelta − fees). Fees are 0 here (just poked); any are kept as idle.
        uint256 x0 = uint256(-int256(d.amount0() - f.amount0()));
        uint256 y0 = uint256(-int256(d.amount1() - f.amount1()));
        _pay(c0, lp, x0);
        _pay(c1, lp, y0);
        _takeToIdle(f);

        uint256 v = NetMath.value0(x0, s, false) + y0;
        shares = supply == 0 ? v : FullMath.mulDiv(v, supply, vBefore);
        if (shares == 0) revert ZeroShares();
        if (shares < minShares) revert Slippage();
        _mint(lp, shares);
        emit Deposited(lp, x0, y0, shares);
    }

    function _withdraw(address lp, uint256 shares, address to) internal returns (uint256 out0, uint256 out1) {
        if (shares == 0 || shares > balanceOf[lp]) revert InsufficientShares();
        uint256 supply = totalSupply;
        uint128 lRem = uint128(FullMath.mulDiv(liquidity(), shares, supply));
        uint256 i0 = FullMath.mulDiv(idle0, shares, supply);
        uint256 i1 = FullMath.mulDiv(idle1, shares, supply);
        if (lRem > 0) {
            (BalanceDelta d,) = _modify(-int256(uint256(lRem)));
            _takeToIdle(d);
            i0 += uint256(int256(d.amount0()));
            i1 += uint256(int256(d.amount1()));
        }
        idle0 -= i0;
        idle1 -= i1;
        out0 = i0;
        out1 = i1;
        _burn(lp, shares);
        if (out0 > 0) ERC20(Currency.unwrap(c0)).safeTransfer(to, out0);
        if (out1 > 0) ERC20(Currency.unwrap(c1)).safeTransfer(to, out1);
        emit Withdrawn(lp, shares, out0, out1);
    }

    function totalValue() external view returns (uint256) {
        return _vaultValue(_sHat());
    }
}
