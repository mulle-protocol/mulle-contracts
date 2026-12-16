// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IBridgeAdapter } from "../interfaces/IBridgeAdapter.sol";
import { ManagerStorage } from "../spoke/diamond/ManagerStorage.sol";
import { MsgCodec } from "../MsgCodec.sol";

/// @title  BridgeRouteLib - sends assets through the spoke bridge route table (BRIDGE_ROUTED)
/// @notice External library to keep the Manager under the EIP-170 size limit. Called by the Manager via
///         delegatecall, so storage, balances and events belong to the Manager.
library BridgeRouteLib {
    using SafeERC20 for IERC20;

    uint8 internal constant SENT = 0;       // sent through the adapter (ledger and event done)
    uint8 internal constant USE_CCTP = 1;   // route uses built-in CCTP; the caller sends via CCTP
    uint8 internal constant KEEP_LOCAL = 2; // below the minimum transfer amount; the caller keeps it on this chain

    event BridgeSent(uint64 indexed productId, uint64 indexed dstChainId, uint8 purpose, bytes32 ref, uint256 amount, address adapter);

    error NoBridgeRoute(uint64 chainId);
    error BridgeSendMismatch(uint256 amount, uint256 taken);
    error BridgeUnsupported(uint8 bridge);

    /// @dev The caller (ManagerBase._move) has already deducted `amount` from the product ledger. The balance check
    ///      confirms the adapter took exactly `amount`: taking less would leave the ledger out of sync, taking more
    ///      would spend another product's cash.
    function send(ManagerStorage.Product storage P, uint64 pid, uint64 chainId, uint256 amount, uint8 purpose, bytes32 ref, uint256 payoutPart)
        public returns (uint8)
    {
        ManagerStorage.Layout storage s = ManagerStorage.layout();
        ManagerStorage.BridgeRoute storage r = s.bridgeRouteOf[chainId];
        if (r.kind == MsgCodec.BRIDGE_CCTP) return USE_CCTP;
        if (r.kind != MsgCodec.BRIDGE_ROUTED) revert NoBridgeRoute(chainId);
        if (P.asset != address(0) && P.asset != s.asset) revert BridgeUnsupported(MsgCodec.BRIDGE_ROUTED); // adapters carry only the default asset
        if (amount < r.minAmount) return KEEP_LOCAL;
        _push(IERC20(s.asset), r.adapter, chainId, amount, MsgCodec.encodeCctpHook(pid, purpose, ref, payoutPart));
        P.moveOutCum += amount;
        emit BridgeSent(pid, chainId, purpose, ref, amount, r.adapter);
        return SENT;
    }

    function _push(IERC20 asset, address adapter, uint64 chainId, uint256 amount, bytes memory data) private {
        uint256 before = asset.balanceOf(address(this));
        asset.forceApprove(adapter, amount);
        IBridgeAdapter(adapter).send(chainId, address(asset), amount, data);
        uint256 afterBal = asset.balanceOf(address(this));
        if (before < afterBal || before - afterBal != amount) revert BridgeSendMismatch(amount, before < afterBal ? 0 : before - afterBal);
    }
}
