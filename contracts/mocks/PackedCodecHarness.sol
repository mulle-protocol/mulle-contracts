// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { PackedCodec } from "../gateway/PackedCodec.sol";

/// @dev Test harness exposing internal library functions.
contract PackedCodecHarness {
    function encode(PackedCodec.Payload calldata p) external pure returns (bytes memory) { return PackedCodec.encode(p); }
    function encodeWith(PackedCodec.Payload calldata p, uint256 trancheCount) external pure returns (bytes memory) { return PackedCodec.encode(p, trancheCount); }
    function decode(bytes calldata packed) external pure returns (PackedCodec.Payload memory) { return PackedCodec.decode(packed); }
    function peek(bytes calldata packed) external pure returns (uint8 kind, uint64 productId) { return PackedCodec.peek(packed); }
    /// @dev packed -> Payload -> abi.encode -> Payload -> packed; checks that the two encodings are inverses.
    function roundTrip(bytes calldata packed) external pure returns (bytes memory) {
        (PackedCodec.Payload memory p, uint256 prices) = PackedCodec.decodeWithPriceCount(packed);
        bytes memory abiMsg = abi.encode(p);
        return PackedCodec.encode(abi.decode(abiMsg, (PackedCodec.Payload)), prices);
    }
    function decodeProductConfigData(bytes calldata data) external pure returns (string[] memory, string[] memory) { return PackedCodec.decodeProductConfigData(data); }
    function decodeCollectGate(bytes calldata data) external pure returns (PackedCodec.CollectGate memory) { return PackedCodec.decodeCollectGate(data); }
    function decodeValuations(bytes calldata data) external pure returns (PackedCodec.AdapterValuation[] memory) { return PackedCodec.decodeValuations(data); }
    function decodeSettleItems(bytes calldata data) external pure returns (PackedCodec.SettleItem[] memory, PackedCodec.SettleItem[] memory) { return PackedCodec.decodeSettleItems(data); }
}
