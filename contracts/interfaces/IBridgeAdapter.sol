// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  IBridgeAdapter
/// @notice Bridge adapter used by a spoke Manager to send product assets to another spoke.
///         One contract per bridge (e.g. LayerZero) per chain, registered by the spoke owner in the Manager's route
///         table (BridgeFacet.setBridgeRoute). The Manager is bridge-agnostic and only passes an amount and `data`.
///
///         Sending: the Manager approves `amount` and calls send. The adapter must pull exactly `amount`, otherwise
///         the Manager reverts. The adapter pays the bridge's native fee from its own balance, because send runs
///         inside a relayer-delivered tx and cannot carry value. It must revert if its balance is insufficient;
///         otherwise the Manager would record the amount as sent when nothing was sent.
///
///         Receiving: after verifying the message came from the peer adapter, the adapter approves the received
///         tokens to the Manager and calls Manager.receiveBridged(source chain, sent amount, received amount, data).
///         The adapter must not deliver the same arrival twice. If receiveBridged reverts (fee limit exceeded,
///         unknown product, etc.), the adapter must keep the tokens and be able to deliver them again later.
interface IBridgeAdapter {
    /// @param dstChainId Destination chain (the chainId used by the Manager)
    /// @param asset      Token sent; the Manager's base asset
    /// @param amount     Amount recorded as sent. If the bridge deducts a fee, the received amount is smaller
    /// @param data       Passed unchanged to the destination Manager (product, target bucket, reference, reserve share)
    function send(uint64 dstChainId, address asset, uint256 amount, bytes calldata data) external;
}

/// @notice Manager entry point (BridgeFacet) called by the adapter on the destination chain.
interface IBridgeReceiver {
    function receiveBridged(uint64 srcChainId, uint256 sent, uint256 received, bytes calldata data) external;
}
