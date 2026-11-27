// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  Circle CCTP V2
/// @notice Only the functions used by the spoke Manager.
interface ITokenMessengerV2 {
    function depositForBurnWithHook(
        uint256 amount, uint32 destinationDomain, bytes32 mintRecipient, address burnToken,
        bytes32 destinationCaller, uint256 maxFee, uint32 minFinalityThreshold, bytes calldata hookData
    ) external;
}

interface IMessageTransmitterV2 {
    /// @dev If destinationCaller is set, only that address can call. Reverts on nonce reuse.
    function receiveMessage(bytes calldata message, bytes calldata attestation) external returns (bool);
}
