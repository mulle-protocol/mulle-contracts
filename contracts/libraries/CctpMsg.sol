// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  CctpMsg - reads the CCTP V2 message fields used by the Manager
/// @notice Header (148 bytes): version 4 | sourceDomain 4 | destinationDomain 4 | nonce 32 | sender 32 | recipient 32 |
///         destinationCaller 32 | minFinalityThreshold 4 | finalityThresholdExecuted 4, followed by the BurnMessageV2 body:
///         version 4 | burnToken 32 | mintRecipient 32 | amount 32 | messageSender 32 | maxFee 32 | feeExecuted 32 |
///         expirationBlock 32 | hookData.
library CctpMsg {
    uint256 internal constant BODY = 148;

    error BadCctpMessage();

    struct Burn {
        uint32  sourceDomain;
        bytes32 sender;            // header: contract that created the message; the body is trusted only if this is the TokenMessenger
        bytes32 destinationCaller;
        bytes32 mintRecipient;
        uint256 amount;
        bytes32 messageSender;     // address that called depositForBurn on the source chain (the source Manager)
        uint256 feeExecuted;       // fast-transfer fee; received amount = amount - feeExecuted
        bytes   hookData;
    }

    function parse(bytes calldata m) internal pure returns (Burn memory b) {
        if (m.length < BODY + 228) revert BadCctpMessage();
        b.sourceDomain = uint32(bytes4(m[4:8]));
        b.sender = bytes32(m[44:76]);
        b.destinationCaller = bytes32(m[108:140]);
        b.mintRecipient = bytes32(m[BODY + 36:BODY + 68]);
        b.amount = uint256(bytes32(m[BODY + 68:BODY + 100]));
        b.messageSender = bytes32(m[BODY + 100:BODY + 132]);
        b.feeExecuted = uint256(bytes32(m[BODY + 164:BODY + 196]));
        b.hookData = m[BODY + 228:];
    }
}
