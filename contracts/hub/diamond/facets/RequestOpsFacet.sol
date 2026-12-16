// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../../MsgCodec.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { ValuationBase } from "../ValuationBase.sol";

/// @title  RequestOpsFacet
/// @notice Receives spoke deposit and redeem requests (Orchestrator callbacks). The product is taken from the
///         message's productId. Requests are accepted even while paused so deliveries do not fail. Requests are only
///         recorded here; asset movements happen in the batched ROUTE at round close (SettleCommon._planBatch).
contract RequestOpsFacet is ValuationBase {
    /// @dev Queue for the next round if a settlement is in progress, the next-round queue is non-empty (to keep order),
    ///      or the round's total capacity (MAX_ROUND_REQUESTS) or this chain's capacity (_chainCap) is full.
    function _toNextRound(ValuationStorage.Product storage P, uint64 srcChain) internal view returns (bool) {
        if (P.phase != ValuationStorage.PHASE_IDLE || P.nextHead < P.pendingNext.length) return true;
        if (P.pending.length >= ValuationStorage.MAX_ROUND_REQUESTS) return true;
        uint256 cap = _chainCap(P, srcChain);
        uint256 c;
        for (uint256 i = 0; i < P.pending.length; i++) if (P.pending[i].srcChain == srcChain) c++;
        return c >= cap;
    }

    function onDepositReq(uint64 srcChain, bytes calldata message) external onlyOrchestrator nonReentrant {
        MsgCodec.CccpPayload memory pl = MsgCodec.decode(message);
        ValuationStorage.Product storage P = _p(pl.productId);
        if (_seen(P, pl.requestId, srcChain)) return;
        (uint256 sidFor, bool toNext) = _queue(P, srcChain, pl, 1);
        if (!toNext) P.pendingDepositAssets += pl.amount;
        else {
            P.pendingDepositAssetsNext += pl.amount;
            if (_trancheOf(P, srcChain, pl.vault) + 1 < P.trancheCount) P.nextSrDep += pl.amount;
        }
        // The source chain holds the deposit. It is added to holdOf only on approval (FinalizeFacet._approveDeposit):
        // if capital were invested before approval, its gains or losses would go to existing holders instead of the
        // depositor.
        (uint64[] memory plan, ) = _depositSplit(P, srcChain, pl.amount);
        emit DepositQueued(pl.requestId, srcChain, pl.vault, pl.account, pl.amount, sidFor, toNext, plan);
    }

    function onRedeemReq(uint64 srcChain, bytes calldata message) external onlyOrchestrator nonReentrant {
        MsgCodec.CccpPayload memory pl = MsgCodec.decode(message);
        ValuationStorage.Product storage P = _p(pl.productId);
        if (_seen(P, pl.requestId, srcChain)) return;
        (uint256 sidFor, bool toNext) = _queue(P, srcChain, pl, 0);
        P.openRedeems++;
        P.redeemQueuedAt[pl.requestId] = uint64(block.timestamp); // for redeemLead
        emit RedeemQueued(pl.requestId, srcChain, pl.vault, pl.account, pl.amount, sidFor, toNext);
    }

    /// @dev Silently ignores a repeated requestId (without failing the delivery); each request is processed once.
    function _seen(ValuationStorage.Product storage P, bytes32 requestId, uint64 srcChain) internal returns (bool) {
        if (P.seenReq[requestId]) { emit RequestIgnored(requestId, srcChain); return true; }
        P.seenReq[requestId] = true;
        return false;
    }

    /// @dev Records the request on the pallet (sid = settlementId + 1), then queues it for this round or the next.
    function _queue(ValuationStorage.Product storage P, uint64 srcChain, MsgCodec.CccpPayload memory pl, uint8 orderType)
        internal returns (uint256 sidFor, bool toNext)
    {
        uint8 tranche = _trancheOf(P, srcChain, pl.vault);
        sidFor = P.settlementId + 1;
        _s().investments.record_investment_request(pl.productId, pl.requestId, sidFor, srcChain, pl.vault, pl.account, pl.amount, orderType);
        ValuationStorage.PendingReq memory r = ValuationStorage.PendingReq(pl.requestId, srcChain, tranche, pl.account, pl.amount, orderType, ValuationStorage.REQ_OPEN, 0);
        toNext = _toNextRound(P, srcChain);
        if (toNext) P.pendingNext.push(r);
        else P.pending.push(r);
    }
}
