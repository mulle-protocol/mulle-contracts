// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../MsgCodec.sol";

/// @title  SettleApplyLib - applies SETTLEMENT_FINALIZE on the spoke Manager (external library)
/// @notice Split out to stay under EIP-170. There is a single call site, so the size saving outweighs the delegatecall overhead.
library SettleApplyLib {
    struct Req { uint8 status; uint8 kind; uint8 tranche; address controller; uint256 inAmt; uint256 outAmt; }

    uint8 internal constant PENDING = 1;
    uint8 internal constant CLAIMABLE = 2;
    uint8 internal constant REFUNDABLE = 3; // returned by the hub instead of approved; outAmt = the amount to return (less than inAmt for a deposit if the hold was short) (ClaimFacet.claimRefund)

    /// @dev SettleApplied (with chunk fields) is emitted by MsgFacet; this returns only counts and applied requestIds.
    ///      The share price cache is updated by the caller (MsgFacet) based on round order, so a late older chunk cannot overwrite it.
    function applySettle(
        mapping(bytes32 => Req) storage reqOf,
        MsgCodec.CccpPayload memory p
    ) public returns (uint256 owedDelta, uint256 depositCount, uint256 redeemCount, bytes32[] memory applied) {
        (MsgCodec.SettleItem[] memory deposits, MsgCodec.SettleItem[] memory redeems) = MsgCodec.decodeSettleItems(p.data);
        applied = new bytes32[](deposits.length + redeems.length);
        uint256 n;

        // Upper 64 bits of requestId = productId. Items for another product are skipped (the request ledger is global, so bind to the message's product).
        for (uint256 i = 0; i < deposits.length; i++) {
            Req storage r = reqOf[deposits[i].requestId];
            if (uint64(uint256(deposits[i].requestId) >> 192) != p.productId) continue;
            if (r.kind != 1 || r.status != PENDING) continue; // idempotent: skip items already processed
            r.status = CLAIMABLE;
            r.outAmt = deposits[i].amount; // shares minted
            applied[n++] = deposits[i].requestId;
        }
        for (uint256 i = 0; i < redeems.length; i++) {
            Req storage r = reqOf[redeems[i].requestId];
            if (uint64(uint256(redeems[i].requestId) >> 192) != p.productId) continue;
            if (r.kind != 0 || r.status != PENDING) continue; // kind 0 = redeem; empty slots fail the status check
            r.status = CLAIMABLE;
            r.outAmt = redeems[i].amount; // assets paid out
            owedDelta += redeems[i].amount;
            applied[n++] = redeems[i].requestId;
        }
        assembly { mstore(applied, n) } // truncate to applied items only
        depositCount = deposits.length;
        redeemCount = redeems.length;
    }
}
