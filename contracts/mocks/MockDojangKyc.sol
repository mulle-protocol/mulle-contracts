// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @dev Test Dojang KYC registry; implements only isVerified(addr, attesterId).
contract MockDojangKyc {
    mapping(address => mapping(bytes32 => bool)) public verified;
    function set(address addr, bytes32 attesterId, bool ok) external { verified[addr][attesterId] = ok; }
    function isVerified(address addr, bytes32 attesterId) external view returns (bool) { return verified[addr][attesterId]; }
}
