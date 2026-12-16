// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  Addr32 - chain-agnostic bytes32 address conversion
/// @notice Addresses on other chains are handled as bytes32. An EVM address has its upper 12 bytes zero;
///         a 32-byte non-EVM address is stored as-is. How a value is interpreted depends on the chain id paired with it.
library Addr32 {
    error NotEvmAddress(bytes32 b);

    function from(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    /// @dev Reverts if the value is not an EVM address (upper 12 bytes not zero).
    function toEvm(bytes32 b) internal pure returns (address) {
        if (uint256(b) >> 160 != 0) revert NotEvmAddress(b);
        return address(uint160(uint256(b)));
    }

    function toEvm(bytes32[] memory b) internal pure returns (address[] memory a) {
        a = new address[](b.length);
        for (uint256 i = 0; i < b.length; i++) a[i] = toEvm(b[i]);
    }
}
