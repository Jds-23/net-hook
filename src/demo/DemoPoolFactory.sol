// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @title DemoPoolFactory
/// @notice Demo helper: deploys a named mock token pair, funds the LP and curator, creates a v4 pool on
///         a given hook at tick 0 and adds full-range background liquidity owned by `lpRouter`.
contract DemoPoolFactory {
    using PoolIdLibrary for PoolKey;

    uint24 constant FEE = 3000;
    int24 constant SPACING = 60;
    int24 constant FULL = 887220;
    uint256 constant LP_MINT = 1000e18;
    uint256 constant CURATOR_MINT = 100_000e18;
    uint256 constant SELF_MINT = 2e21;
    int256 constant BACKGROUND_L = 1e21;

    /// @notice The name is empty, longer than 5 characters, or not only A-Z and 0-9.
    error BadName();

    /// @notice A pair and its pool were created by `sender`.
    event PairCreated(address indexed sender, string name, address token0, address token1, bytes32 poolId);

    IPoolManager public immutable pm;
    PoolModifyLiquidityTest public immutable lpRouter;

    constructor(IPoolManager _pm, PoolModifyLiquidityTest _lpRouter) {
        pm = _pm;
        lpRouter = _lpRouter;
    }

    /// @notice Deploy "<name> Token"/"<name>" and "<name> X Token"/"x<name>", mint 1000 of each to `lp` and
    ///         100k to `curator`, create the 0.30% pool on `hook` at tick 0 and add full-range liquidity.
    function createPairAndPool(string calldata name, IHooks hook, address lp, address curator)
        external
        returns (PoolKey memory key)
    {
        _checkName(name);
        MockERC20 ta = new MockERC20(string.concat(name, " Token"), name, 18);
        MockERC20 tb = new MockERC20(string.concat(name, " X Token"), string.concat("x", name), 18);
        (MockERC20 t0, MockERC20 t1) = address(ta) < address(tb) ? (ta, tb) : (tb, ta);
        key = PoolKey({
            currency0: Currency.wrap(address(t0)),
            currency1: Currency.wrap(address(t1)),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: hook
        });
        _fund(t0, lp, curator);
        _fund(t1, lp, curator);
        pm.initialize(key, TickMath.getSqrtPriceAtTick(0));
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -FULL, tickUpper: FULL, liquidityDelta: BACKGROUND_L, salt: 0}), ""
        );
        emit PairCreated(msg.sender, name, address(t0), address(t1), PoolId.unwrap(key.toId()));
    }

    function _fund(MockERC20 t, address lp, address curator) internal {
        t.mint(lp, LP_MINT);
        t.mint(curator, CURATOR_MINT);
        t.mint(address(this), SELF_MINT);
        t.approve(address(lpRouter), type(uint256).max);
    }

    function _checkName(string calldata name) internal pure {
        bytes memory b = bytes(name);
        if (b.length == 0 || b.length > 5) revert BadName();
        for (uint256 i; i < b.length; i++) {
            bytes1 c = b[i];
            if (!((c >= "A" && c <= "Z") || (c >= "0" && c <= "9"))) revert BadName();
        }
    }
}
