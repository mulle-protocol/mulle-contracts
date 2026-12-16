// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @notice Interface of the message gateway the hub Orchestrator uses for GATEWAY-transport chains (non-CCCP chains).
///         The gateway implementation is not part of this repository. The Orchestrator sends; relayers deliver.
interface IMessageGateway {
    /// @dev Data relayers sign and deliver: the gateway's envelope and its encoded form of the message.
    event GatewaySent(uint64 indexed dstChain, uint64 indexed nonce, bytes32 receiver, bytes envelope, bytes payload);
    /// @dev Successful delivery. `kind` and `productId` identify the message so deliveries can be traced from logs.
    event GatewayDelivered(uint64 indexed srcChain, uint64 indexed nonce, bytes32 sender, uint8 kind, uint64 productId);
    event GatewayAbandoned(uint64 indexed srcChain, uint64 indexed nonce);

    /// @notice Orchestrator only. Takes an ABI-encoded `MsgCodec.CccpPayload` message, wraps it in an envelope and
    ///         assigns a nonce.
    function send(uint64 dstChain, bytes32 receiver, bytes calldata abiMessage) external returns (uint64 nonce);

    /// @notice Anyone. Verifies envelope, payload and attester signatures and passes the ABI message to the Orchestrator
    ///         (atomic; replays rejected).
    function deliver(bytes calldata envelope, bytes calldata payload, bytes[] calldata sigs) external;

    function peer(uint64 chain) external view returns (bytes32);
    function outNonce(uint64 dstChain) external view returns (uint64);
    /// @dev Whether (source chain, nonce) was processed for the current peer; the replay key includes the source gateway.
    function isProcessed(uint64 srcChain, uint64 nonce) external view returns (bool);
    function localChain() external view returns (uint64);
    function orchestrator() external view returns (address);
}

/// @notice Receiver surface the gateway calls on delivery; implemented by OrchestratorHub.receiveFromGateway.
interface IGatewayReceiver {
    /// @param srcChain envelope `src_chain`
    /// @param sender   envelope `sender` (32-byte address on non-EVM chains); must be checked against `_spokeManagerOf(pid, srcChain)`
    /// @param message  abi.encode(MsgCodec.CccpPayload)
    function receiveFromGateway(uint64 srcChain, bytes32 sender, bytes calldata message) external;
}
