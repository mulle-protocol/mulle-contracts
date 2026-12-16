// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @dev Test hub Orchestrator; records outgoing messages without sending them.
contract MockOrchestrator {
    struct Sent { uint64 chainId; uint256 amount; bytes message; }
    Sent[] internal sent;

    function sendMessage(uint64, uint64 chainId, uint256 amount, bytes calldata message) external { sent.push(Sent(chainId, amount, message)); }

    // Same shape as OrchestratorHub.routeOf; the hub reads the CCCP minimum transfer amount from it
    struct Route { bytes4 chainIndex; bytes16 method; bytes32 tok0; bytes32 tok1; uint256 minAmount; uint256 maxTxFee; bool set; }
    mapping(uint64 => uint256) public minOf;
    function setMin(uint64 chainId, uint256 minAmount) external { minOf[chainId] = minAmount; }
    function routeOf(uint64 chainId) external view returns (Route memory r) { r.minAmount = minOf[chainId]; r.set = true; }

    function sentCount() external view returns (uint256) { return sent.length; }
    function sentAt(uint256 i) external view returns (uint64, uint256, bytes memory) { Sent storage s = sent[i]; return (s.chainId, s.amount, s.message); }
}
