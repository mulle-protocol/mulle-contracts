// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { SocketMessage, SocketUserRequest, SocketRequestInfo, ISocketView, IHookSocket, IHookProcessed, IFeeSponsor, Variants } from "../cccp/CCCPTypes.sol";

/// @title  CccpRetryLib - verification and unwrapping for recovery of stuck CCCP messages (external library)
/// @notice Split out of the Orchestrator and spoke Manager to stay under EIP-170 (SocketMessage decoding, hashing
///         and double unwrapping generate a lot of code). Runs via delegatecall, so address(this) is the calling
///         contract and the sender/receiver checks hold as written.
///         Two recovery cases are distinguished from the Socket state:
///           - Rollbacked: the outbound leg failed. Re-send the same payload with the refunded assets (MODE_RESEND).
///           - Executed or later, with the hook marking the request processed: our receive handler failed on the
///             delivery leg. The hook's manual execute uses try/catch, so the assets were already transferred to us
///             and processedRequests is set, meaning the hook cannot deliver again. We re-run only the message
///             handling on our side (MODE_HANDLE).
library CccpRetryLib {
    error BadSocketMessage();
    error NotRecoverable();
    error NotOurRequest();
    error AlreadyRetried();
    error AlreadyHandled();

    uint8 internal constant MODE_RESEND = 0;
    uint8 internal constant MODE_HANDLE = 1;
    uint8 internal constant TASK_EXECUTED = 3;   // Socket_Struct.Task_Status
    uint8 internal constant TASK_ROLLBACKED = 8;
    // Fixed namespaces of the retried and handled marks.
    bytes32 internal constant RETRY_NS = keccak256(hex"6f6d6e6966692e636363702e726574726965642e7631");
    bytes32 internal constant HANDLED_NS = keccak256(hex"6f6d6e6966692e636363702e68616e646c65642e7631");

    /// @notice Whether the receive handler already processed this message. Prevents a normally delivered message
    ///         from being processed a second time through recovery.
    ///         The key is derived from the delivery arguments: (source ChainIndex, sender contract, declared amount,
    ///         payload hash). The inner payload carries requestId/settlementId, so real messages do not collide
    ///         (BRIDGE messages carry the source spoke's cumulative sent amount in the settlementId field).
    function handled(bytes4 srcIdx, address sender, uint256 declared, bytes32 payloadHash) public view returns (bool v) {
        bytes32 slot = keccak256(abi.encode(HANDLED_NS, srcIdx, sender, declared, payloadHash));
        assembly { v := sload(slot) }
    }
    /// @notice Marks a message as processed. Called by receiveMessage right before running the handler
    ///         (delegatecall: writes the calling contract's storage).
    function markHandled(bytes4 srcIdx, address sender, uint256 declared, bytes32 payloadHash) external {
        bytes32 slot = keccak256(abi.encode(HANDLED_NS, srcIdx, sender, declared, payloadHash));
        assembly { sstore(slot, 1) }
    }

    /// @notice Whether the packed req_id has already been recovered. Reads a hashed slot of the calling contract.
    function retried(bytes32 reqId) public view returns (bool done) {
        bytes32 slot = keccak256(abi.encode(RETRY_NS, reqId));
        assembly { done := sload(slot) }
    }

    /// @param  hook CCCP hook; the Socket is resolved through hook.socket()
    /// @param  sponsor FeeSponsorHook (zero skips fee compensation)
    /// @return mode 0 = re-send (our outbound request was rolled back), 1 = re-handle (our handler failed on an inbound message)
    /// @return chainIdx destination ChainIndex for re-send, source ChainIndex for re-handle (caller maps it back via chainIdOfIndex)
    /// @return peer receiving contract for re-send, sending contract for re-handle
    /// @return amt original attached amount (declared amount, including the minimum transfer amount)
    /// @return message our original payload
    /// @return reqId packed RequestID (chain|round|sequence), used as the idempotency key
    function verifyAndUnwrap(address hook, address sponsor, SocketMessage calldata m)
        external
        returns (uint8 mode, bytes4 chainIdx, address peer, uint256 amt, bytes memory message, bytes32 reqId)
    {
        // 1. Check against the Socket record: m must be the genuine message registered under its req_id.
        reqId = bytes32(abi.encodePacked(m.req_id.chain, m.req_id.round_id, m.req_id.sequence));
        SocketRequestInfo memory ri = ISocketView(IHookSocket(hook).socket()).get_request(m.req_id);
        if (ri.msg_hash != keccak256(abi.encode(SocketUserRequest(m.ins_code, m.params)))) revert BadSocketMessage();

        // 2. Unwrap the hook envelope: (sender, to, refund, maxTxFee, our Variants).
        (address sender_,,,, bytes memory ourVariants) = abi.decode(m.params.variants, (address, address, address, uint256, bytes));
        Variants memory v = abi.decode(ourVariants, (Variants));
        (amt, message) = abi.decode(v.message, (uint256, bytes));

        // 3. Determine the case from the current state recorded in the Socket.
        if (ri.field[0] == TASK_ROLLBACKED) {
            if (sender_ != address(this)) revert NotOurRequest();   // only re-send requests we issued
            (mode, chainIdx, peer) = (MODE_RESEND, m.ins_code.chain, v.receiver);
        } else if (ri.field[0] >= TASK_EXECUTED && IHookProcessed(hook).processedRequests(reqId)) {
            // The hook marked it processed: verification and asset transfer are done; only our handler must re-run.
            if (v.receiver != address(this)) revert NotOurRequest(); // only re-handle messages addressed to us
            // The sender is taken from the requester recorded by the hook (sender_). Variants.sender is set freely by
            // the requester; trusting it would let anyone deliver a message posing as the hub Orchestrator (rejected
            // by the handler, swallowed by the hook) and then get it executed through this recovery path.
            if (sender_ != v.sender) revert NotOurRequest();
            // Reject messages already processed by normal delivery: processedRequests alone does not tell whether
            // the handler succeeded or failed.
            if (handled(m.req_id.chain, v.sender, amt, keccak256(message))) revert AlreadyHandled();
            (mode, chainIdx, peer) = (MODE_HANDLE, m.req_id.chain, v.sender);
        } else revert NotRecoverable();

        // 4. Fee compensation: the refunded or delivered amount (m.params.amount) is net of the fee taken by the
        //    vault, so it is less than the declared amount (amt). Without compensation each recovery would reduce
        //    principal. The sponsor covers the difference. With a zero bridge fee the difference is zero and this is
        //    a no-op. If the sponsor is unset or empty, recovery proceeds anyway.
        if (amt > m.params.amount && sponsor != address(0)) {
            try IFeeSponsor(sponsor).sponsor(amt - m.params.amount) {} catch {}
        }
        // 5. Once per req_id: mark a hashed slot (delegatecall: calling contract's storage; no sequential slots used).
        if (retried(reqId)) revert AlreadyRetried();
        bytes32 slot = keccak256(abi.encode(RETRY_NS, reqId));
        assembly { sstore(slot, 1) }
    }
}
