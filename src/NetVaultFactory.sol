// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {LibClone} from "solady/utils/LibClone.sol";

import {NetHook} from "./NetHook.sol";
import {NetVault} from "./NetVault.sol";

/// @title NetVaultFactory
/// @notice Creates NetVaults as Solady clones (with immutable args) of one NetVault implementation, and
///         initialises them in the same call. Permissionless: the caller names the curator.
/// @dev Vault address = CREATE2(factory, keccak256(sender, salt), clone init code with the args), so it is
///      known in advance (`predictVault`) and no one can take another sender's address. Each vault then
///      creates its NetAccountant clone (CREATE from the vault, nonce 1).
contract NetVaultFactory {
    using PoolIdLibrary for PoolKey;

    error WrongHook();

    event VaultCreated(address indexed vault, address indexed accountant, PoolId indexed id, address curator);

    NetVault public immutable vaultImpl;
    NetHook public immutable hook;

    constructor(NetVault _vaultImpl) {
        vaultImpl = _vaultImpl;
        hook = _vaultImpl.hook();
    }

    /// @notice Create and initialise a vault on `key` (a pool of this factory's hook).
    function createVault(
        PoolKey calldata key,
        address curator,
        uint16 perfBps,
        int24 tickLower,
        int24 tickUpper,
        uint16 maxRebalCostBps,
        uint16 maxDriftBps,
        bytes32 salt
    ) external returns (NetVault vault) {
        if (address(key.hooks) != address(hook)) revert WrongHook();
        bytes memory args = _args(key, curator, perfBps, maxRebalCostBps, maxDriftBps);
        vault = NetVault(LibClone.cloneDeterministic(address(vaultImpl), args, _salt(msg.sender, salt)));
        vault.initialize(tickLower, tickUpper);
        emit VaultCreated(address(vault), address(vault.accountant()), key.toId(), curator);
    }

    /// @notice The address `createVault` would give `sender` for these arguments (the range is not part of it).
    function predictVault(
        address sender,
        PoolKey calldata key,
        address curator,
        uint16 perfBps,
        uint16 maxRebalCostBps,
        uint16 maxDriftBps,
        bytes32 salt
    ) external view returns (address) {
        bytes memory args = _args(key, curator, perfBps, maxRebalCostBps, maxDriftBps);
        return LibClone.predictDeterministicAddress(address(vaultImpl), args, _salt(sender, salt), address(this));
    }

    /// @dev Must match the layout read by NetVault (`ARG_*`).
    function _args(PoolKey calldata key, address curator, uint16 perfBps, uint16 maxRebalCostBps, uint16 maxDriftBps)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            curator,
            PoolId.unwrap(key.toId()),
            Currency.unwrap(key.currency0),
            Currency.unwrap(key.currency1),
            key.fee,
            key.tickSpacing,
            perfBps,
            maxRebalCostBps,
            maxDriftBps
        );
    }

    function _salt(address sender, bytes32 salt) internal pure returns (bytes32) {
        return keccak256(abi.encode(sender, salt));
    }
}
