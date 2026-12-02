// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ISvmPda } from "../interfaces/ISvmPda.sol";

/// @dev Test-only stand-in for the SVM PDA precompile, placed at 0x...0900 with hardhat_setCode. Returns the value
///      stored with `set` for a (programId, seeds), and otherwise a deterministic keccak value (not a real PDA; tests
///      only check that the predicted address matches the reply).
contract MockSvmPda is ISvmPda {
    mapping(bytes32 => bytes32) public addrOf;
    mapping(bytes32 => uint8) public bumpOf;

    function key(bytes32 programId, bytes[] calldata seeds) public pure returns (bytes32) { return keccak256(abi.encode(programId, seeds)); }

    function set(bytes32 programId, bytes[] calldata seeds, bytes32 addr, uint8 bump) external {
        bytes32 k = key(programId, seeds);
        addrOf[k] = addr;
        bumpOf[k] = bump;
    }

    function derive_pda(bytes32 programId, bytes[] calldata seeds) external view returns (bytes32 addr, uint8 bump) {
        if (seeds.length > 15) revert("MaxSeedLengthExceeded");
        for (uint256 i = 0; i < seeds.length; i++) if (seeds[i].length > 32) revert("MaxSeedLengthExceeded");
        bytes32 k = key(programId, seeds);
        addr = addrOf[k];
        bump = bumpOf[k];
        if (addr == bytes32(0)) { addr = keccak256(abi.encode("pda", k)); bump = 255; }
    }
}
