// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IMessageGateway, IGatewayReceiver } from "./IMessageGateway.sol";
import { PackedCodec } from "./PackedCodec.sol";

/// @title  MockHubOrchestrator - hub stand-in for testing
/// @notice Minimal contract for exercising a non-EVM spoke and relayers through the gateway without the real hub
///         (OrchestratorHub + Valuation). Has no settlement logic: the owner issues messages with `send`, and messages
///         from the spoke (RESPONSE, DEPOSIT_REQUEST, REDEEM_REQUEST, PRODUCT_DEPLOYED) are stored as-is so the next
///         message's values can be chosen manually.
///         - `send`: owner only. The gateway produces what attesters sign, so sending must not be open to anyone.
///         - `receiveFromGateway`: gateway only.
///         - `valuation()` = this, `trancheCount(pid)`: read by the gateway when packing a FINALIZE fee chunk.
///           Recorded automatically from `flag` (tranche count) when sending PRODUCT_CONFIG.
contract MockHubOrchestrator is IGatewayReceiver {
    struct Received { uint64 srcChain; bytes32 sender; uint8 kind; uint64 productId; bytes message; }

    address public owner;
    IMessageGateway public gateway;
    Received[] public received;
    mapping(uint64 => uint8) public trancheCount;

    event Sent(uint64 indexed dstChain, uint64 indexed nonce, uint8 kind, uint64 indexed productId);
    event ReceivedFromSpoke(uint256 indexed index, uint64 indexed srcChain, bytes32 sender, uint8 kind, uint64 indexed productId);
    event GatewaySet(address gateway);

    error NotOwner();
    error NotGateway();
    error ZeroAddress();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { owner = msg.sender; }

    /// @dev The gateway takes the orchestrator address at initialization, so deploy this first, then the gateway, then bind it here.
    function setGateway(address g) external onlyOwner {
        if (g == address(0)) revert ZeroAddress();
        gateway = IMessageGateway(g);
        emit GatewaySet(g);
    }

    function transferOwnership(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        owner = to;
    }

    function setTrancheCount(uint64 pid, uint8 n) external onlyOwner { trancheCount[pid] = n; }

    // Send (owner)

    /// @notice Sends an ABI `PackedCodec.Payload` through the gateway. `receiver` = spoke address (bytes32).
    function send(uint64 dstChain, bytes32 receiver, PackedCodec.Payload calldata p) external onlyOwner returns (uint64 nonce) {
        if (p.kind == PackedCodec.PRODUCT_CONFIG) trancheCount[p.productId] = p.flag;
        nonce = gateway.send(dstChain, receiver, abi.encode(p));
        emit Sent(dstChain, nonce, p.kind, p.productId);
    }

    // Receive (gateway)

    function receiveFromGateway(uint64 srcChain, bytes32 sender, bytes calldata message) external override {
        if (msg.sender != address(gateway)) revert NotGateway();
        (uint8 kind, uint64 pid) = _peek(message);
        received.push(Received(srcChain, sender, kind, pid, message));
        emit ReceivedFromSpoke(received.length - 1, srcChain, sender, kind, pid);
    }

    function _peek(bytes calldata message) internal pure returns (uint8 kind, uint64 pid) {
        PackedCodec.Payload memory p = abi.decode(message, (PackedCodec.Payload));
        return (p.kind, p.productId);
    }

    // Views (`valuation()` is required by the gateway)

    function valuation() external view returns (address) { return address(this); }
    function receivedCount() external view returns (uint256) { return received.length; }

    /// @notice Returns a stored message decoded as ABI `Payload`.
    function receivedPayload(uint256 i) external view returns (uint64 srcChain, bytes32 sender, PackedCodec.Payload memory p) {
        Received storage r = received[i];
        return (r.srcChain, r.sender, abi.decode(r.message, (PackedCodec.Payload)));
    }

    /// @notice Index of the last message with `kind` and `pid` (reverts if none).
    function lastIndex(uint8 kind, uint64 pid) external view returns (uint256) {
        for (uint256 i = received.length; i > 0; i--) {
            if (received[i - 1].kind == kind && received[i - 1].productId == pid) return i - 1;
        }
        revert("none");
    }
}
