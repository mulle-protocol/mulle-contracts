// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

// Subset of Stargate V2 and LayerZero V2 OFT used by StargateBridgeAdapter. Structs and signatures match the originals.
//   IOFT · SendParam · OFTReceipt : LayerZero-Labs/devtools packages/oft-evm/contracts/interfaces/IOFT.sol
//   IStargate · Ticket            : stargate-protocol/stargate-v2 packages/stg-evm-v2/src/interfaces/IStargate.sol
//   ILayerZeroComposer            : LayerZero-Labs/LayerZero-v2 protocol/contracts/interfaces/ILayerZeroComposer.sol

struct SendParam {
    uint32 dstEid;       // LayerZero endpoint id of the destination chain
    bytes32 to;          // recipient
    uint256 amountLD;    // amount sent, in local token decimals
    uint256 minAmountLD; // source side reverts if the received amount would be lower
    bytes extraOptions;  // LayerZero executor options (e.g. lzCompose gas on the destination)
    bytes composeMsg;    // passed to the recipient's lzCompose on arrival
    bytes oftCmd;        // Stargate: empty = send immediately (taxi)
}

struct MessagingFee { uint256 nativeFee; uint256 lzTokenFee; }
struct MessagingReceipt { bytes32 guid; uint64 nonce; MessagingFee fee; }
struct OFTReceipt { uint256 amountSentLD; uint256 amountReceivedLD; }
struct Ticket { uint72 ticketId; bytes passengerBytes; }

interface IStargate {
    function token() external view returns (address);
    function quoteSend(SendParam calldata sendParam, bool payInLzToken) external view returns (MessagingFee memory);
    function sendToken(SendParam calldata sendParam, MessagingFee calldata fee, address refundAddress)
        external payable returns (MessagingReceipt memory, OFTReceipt memory, Ticket memory);
}

interface ILayerZeroComposer {
    /// @param from     OApp that delivered the tokens (the Stargate pool)
    /// @param message  OFTComposeMsgCodec: nonce(8) | srcEid(4) | amountLD(32) | composeFrom(32) | composeMsg
    function lzCompose(address from, bytes32 guid, bytes calldata message, address executor, bytes calldata extraData) external payable;
}
