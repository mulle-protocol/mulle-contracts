// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IHook, User_Request, Variants, ChainIndex, ICCCP_Receiver, SocketRequestID, SocketRequestInfo } from "../cccp/CCCPTypes.sol";

/// @dev Test CCCP hook. Queues outgoing requests instead of executing them and records the last call's arguments
///      so tests can check the spoke's _send path. If `token` is set, request pulls the assets and deliver forwards
///      them to the recipient and calls receiveMessage, connecting hub and spoke on a single local chain.
///      No fees, rollback or chain separation.
contract MockHook is IHook {
    uint256 public lastMaxTxFee;
    bytes   public lastVariants; // User_Request.params.variants (abi.encode(Variants)); contains the protocol payload
    uint256 public callCount;

    struct Req { address from; address to; uint256 amount; bytes variants; bool delivered; }
    Req[] public queue;
    IERC20 public token;

    function setToken(address t) external { token = IERC20(t); }

    function request(uint256 _maxTxFee, User_Request memory _req) external payable returns (bool) {
        lastMaxTxFee = _maxTxFee;
        lastVariants = _req.params.variants;
        callCount++;
        if (address(token) != address(0) && _req.params.amount > 0) token.transferFrom(msg.sender, address(this), _req.params.amount);
        queue.push(Req(msg.sender, _req.params.to, _req.params.amount, _req.params.variants, false));
        return true;
    }

    function queueLength() external view returns (uint256) { return queue.length; }

    /// @notice Deliver request i. srcIndex is the source chain's CCCP index (the receiver's chainIdOfIndex key).
    function deliver(uint256 i, bytes4 srcIndex) external {
        Req storage r = queue[i];
        require(!r.delivered, "delivered");
        r.delivered = true;
        if (address(token) != address(0) && r.amount > 0) token.transfer(r.to, r.amount);
        ICCCP_Receiver(payable(r.to)).receiveMessage(ChainIndex.wrap(srcIndex), abi.decode(r.variants, (Variants)).sender, address(token), r.amount, r.variants);
    }

    // Stand-in for recoverMessage: tests set the Socket record (get_request) and the hook's processedRequests flag.
    mapping(bytes32 => SocketRequestInfo) internal _socketReq;
    mapping(bytes32 => bool) public processedRequests;
    function socket() external view returns (address) { return address(this); }
    function setRequest(bytes32 ridPacked, uint8 status, bytes32 msgHash, bool processed) external {
        _socketReq[ridPacked].field[0] = status;
        _socketReq[ridPacked].msg_hash = msgHash;
        processedRequests[ridPacked] = processed;
    }
    function get_request(SocketRequestID calldata rid) external view returns (SocketRequestInfo memory) {
        return _socketReq[bytes32(abi.encodePacked(rid.chain, rid.round_id, rid.sequence))];
    }
}
