// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

/// @title  BridgeFacet
/// @notice Spoke route table (BRIDGE_ROUTED) settings and receipt from bridge adapters.
///         For products whose bridge mode is BRIDGE_ROUTED, the spoke sends to each destination chain with the method
///         registered here: built-in CCTP or an IBridgeAdapter. Sending goes through ManagerBase._move and
///         BridgeRouteLib; receiving through receiveBridged.
///         Adapters are contracts registered by the owner; verifying the remote adapter and preventing reuse of the
///         same arrival are the adapter's job. The Manager accepts calls only from registered adapters, counts only
///         tokens actually transferred as cash, and checks that the shortfall versus the sent amount is within the route limit.
contract BridgeFacet is ManagerBase {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    /// @notice Asset transfer route to a remote chain. kind: 0 = none (ROUTED transfers to that chain revert),
    ///         BRIDGE_CCTP = built-in CCTP (setCctpChain must also be set), BRIDGE_ROUTED = adapter. maxFeeBps and
    ///         minAmount apply only to adapter routes. Keep minAmount equal to the hub's Valuation.routedMinOf for that chain.
    ///         maxFeeBps may be set up to 10_000 with no lower cap: an arrival short by more than the limit can only be accepted after the
    ///         owner raises the limit for it, and until then the hub keeps counting the amount as in transit. Normally set
    ///         it slightly above the bridge fee.
    function setBridgeRoute(uint64 chainId, uint8 kind, address adapter, uint16 maxFeeBps, uint256 minAmount) external onlyOwner {
        bool isAdapter = kind == MsgCodec.BRIDGE_ROUTED;
        if (kind != 0 && kind != MsgCodec.BRIDGE_CCTP && !isAdapter) revert BadBridge(kind);
        if (isAdapter != (adapter != address(0))) revert ZeroAddress();
        if (maxFeeBps > BPS || (!isAdapter && (maxFeeBps != 0 || minAmount != 0))) revert BadBridge(kind);
        _s().bridgeRouteOf[chainId] = ManagerStorage.BridgeRoute(kind, maxFeeBps, adapter, minAmount);
        emit BridgeRouteSet(chainId, kind, adapter, maxFeeBps, minAmount);
    }

    function bridgeRouteOf(uint64 chainId) external view returns (ManagerStorage.BridgeRoute memory) { return _s().bridgeRouteOf[chainId]; }

    /// @notice Called by a bridge adapter to deliver product assets from another spoke. The caller must be the adapter
    ///         registered for srcChainId. sent = amount the source spoke sent (recorded in totals); received = amount the
    ///         adapter transfers now (must be approved). Cash increases only by the amount actually received (measured from
    ///         the balance). Reverts if the shortfall exceeds the route limit; the tokens then stay in the adapter.
    function receiveBridged(uint64 srcChainId, uint256 sent, uint256 received, bytes calldata data) external nonReentrant {
        ManagerStorage.BridgeRoute storage r = _s().bridgeRouteOf[srcChainId];
        if (r.kind != MsgCodec.BRIDGE_ROUTED || msg.sender != r.adapter) revert NotBridgeAdapter();
        uint256 got = _pull(received);
        if (got > sent || (sent - got) * BPS > sent * r.maxFeeBps) revert BridgeFeeTooHigh(sent, got);
        _credit(srcChainId, sent, got, data);
    }

    function _credit(uint64 srcChainId, uint256 sent, uint256 got, bytes calldata data) internal {
        (uint64 pid, uint8 purpose, bytes32 ref, uint256 payoutPart) = MsgCodec.decodeCctpHook(data);
        ManagerStorage.Product storage P = _deployed(pid);
        if (_assetOf(P) != _s().asset) revert BridgeUnsupported(MsgCodec.BRIDGE_ROUTED); // adapters carry only the base asset; do not mix it into CCCP-asset products
        _bridgeIn(pid, P, purpose, ref, sent, got, payoutPart);
        emit BridgeReceived(pid, srcChainId, purpose, ref, sent, got, msg.sender);
    }

    /// @dev Amount pulled from the adapter, measured from the balance.
    function _pull(uint256 amount) internal returns (uint256 got) {
        IERC20 asset = IERC20(_s().asset);
        uint256 before = asset.balanceOf(address(this));
        asset.safeTransferFrom(msg.sender, address(this), amount);
        got = asset.balanceOf(address(this)) - before;
    }
}
