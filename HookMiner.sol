// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @title HookMiner — finds CREATE2 salts that yield hook addresses with the right permission flags.
/// @dev Adapted from Uniswap's reference HookMiner. The deployer pre-computes salts by iterating
///      through possible salt values and checking the resulting CREATE2 address against a flag mask.
library HookMiner {
    /// @notice Bitmask for the lower 14 bits (Hooks.ALL_HOOK_MASK in v4-core).
    uint160 constant FLAG_MASK = uint160((1 << 14) - 1);

    /// @notice Maximum loop iterations to prevent infinite search.
    uint256 constant MAX_LOOP = 200_000;

    /// @notice Compute CREATE2 address for given deployer / salt / initCode.
    function computeAddress(address deployer, uint256 salt, bytes memory initCode)
        internal
        pure
        returns (address)
    {
        bytes32 initCodeHash = keccak256(initCode);
        return address(uint160(uint256(keccak256(
            abi.encodePacked(bytes1(0xff), deployer, bytes32(salt), initCodeHash)
        ))));
    }

    /// @notice Iterate to find a salt that yields an address whose lower 14 bits == flags.
    /// @param deployer  CREATE2 deployer (typically the EOA/contract that will call CREATE2).
    /// @param flags     Required hook permission bits (output of Nexon.HOOK_PERMISSIONS()).
    /// @param creationCode  Contract creation bytecode.
    /// @param constructorArgs  ABI-encoded constructor args.
    /// @return salt   The salt to pass to CREATE2.
    /// @return hookAddress  The resulting deployment address (matches flags).
    function find(
        address deployer,
        uint160 flags,
        bytes memory creationCode,
        bytes memory constructorArgs
    ) internal pure returns (uint256 salt, address hookAddress) {
        return find(deployer, flags, creationCode, constructorArgs, 0);
    }

    /// @notice Same as find() but starts from a given salt. Useful when the previous salt
    ///         is occupied (CREATE2 collision) and you need a fresh address.
    function find(
        address deployer,
        uint160 flags,
        bytes memory creationCode,
        bytes memory constructorArgs,
        uint256 startSalt
    ) internal pure returns (uint256 salt, address hookAddress) {
        bytes memory initCode = abi.encodePacked(creationCode, constructorArgs);

        for (salt = startSalt; salt < startSalt + MAX_LOOP; salt++) {
            hookAddress = computeAddress(deployer, salt, initCode);
            if (uint160(hookAddress) & FLAG_MASK == flags) {
                return (salt, hookAddress);
            }
        }
        revert("HookMiner: no salt found");
    }
}
