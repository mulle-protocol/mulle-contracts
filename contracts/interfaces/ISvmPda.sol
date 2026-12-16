// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  ISvmPda
/// @notice Hub chain precompile that derives an SVM program derived address (PDA). View only.
///         Output is byte-identical to `find_program_address`: 0 to 15 seeds of 0 to 32 bytes each; the bump is the
///         first value, counting down from 255, that yields an off-curve address.
interface ISvmPda {
    /// @dev selector 0x9d646a92
    function derive_pda(bytes32 programId, bytes[] calldata seeds) external view returns (bytes32 addr, uint8 bump);
}

/// @dev Precompile address. Tests place a mock here with hardhat_setCode.
address constant SVM_PDA_ADDRESS = 0x0000000000000000000000000000000000000900;
