// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ValuationBase } from "../ValuationBase.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { RedeemLib } from "../../../libraries/RedeemLib.sol";

/// @title  ValuationViewFacet
/// @notice Read-only views of per-product settlement progress and records.
contract ValuationViewFacet is ValuationBase {
    /// @return phase_ 0 idle, 1 collecting, 2 finalizing
    /// @return sid    while collecting, the round being settled; otherwise the last settled round
    function settlementProgress(uint64 pid)
        external view returns (uint8 phase_, uint256 sid, uint256 collectChains, uint256 respDone, uint256 finSent, uint256 finTotal)
    {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.phase, P.phase == ValuationStorage.PHASE_COLLECTING ? P.settlementId + 1 : P.settlementId,
            P.collectChains.length, P.respDoneCount, P.finSentCount, P.finTotalCount);
    }

    function settlementId(uint64 pid) external view returns (uint256) { return _s().products[pid].settlementId; }
    function unitsOf(uint64 pid, uint8 t) external view returns (uint256) { return _s().products[pid].tr[t].units; }
    function principalOf(uint64 pid, uint8 t) external view returns (uint256) { return _s().products[pid].tr[t].principal; }
    function trancheApr(uint64 pid, uint8 t) external view returns (uint256) { return _s().products[pid].tr[t].apr; }
    function trancheCount(uint64 pid) external view returns (uint8) { return _s().products[pid].trancheCount; }
    /// @notice Rated tranche fees (JR: RegistryFacet.curatorTerms). feeHwm 0 = unset (treated as 1.0).
    function ratedFees(uint64 pid, uint8 t) external view returns (uint16 mgmtFeeBps, uint16 perfFeeBps, uint256 feeHwm) {
        ValuationStorage.Tranche storage R = _s().products[pid].tr[t];
        return (R.mgmtFeeBps, R.perfFeeBps, R.feeHwm);
    }
    function unitsOfVault(uint64 pid, uint64 chainId, bytes32 vault) external view returns (uint256) { return _s().products[pid].unitsOfVault[chainId][vault]; }
    function pendingDepositAssets(uint64 pid) external view returns (uint256) { return _s().products[pid].pendingDepositAssets; }
    /// @notice Chain values from the last RESPONSE: NAV, payout funds, cumulative transfers out and in.
    function chainReport(uint64 pid, uint64 chainId) external view returns (uint256 nav, uint256 payoutAvail, uint256 moveOut, uint256 moveIn) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.navOf[chainId], P.payoutAvailOf[chainId], P.moveOutOf[chainId], P.moveInOf[chainId]);
    }
    /// @notice Cumulative deposits reported by the chain and the approved part; the difference (unapproved deposits) is excluded from NAV.
    function depositCums(uint64 pid, uint64 chainId) external view returns (uint256 reported, uint256 approved) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.depositCumOf[chainId], P.approvedDepOf[chainId]);
    }
    /// @notice Whether a token is allowed as a custom product asset on a chain (setAssetAllowed).
    function assetAllowed(uint64 chainId, bytes32 token) external view returns (bool) { return _s().assetAllowed[chainId][token]; }
    /// @notice Custom asset chosen for a chain at product creation. 0 = default (the chain's CCCP token for CCCP bridge, else the base asset).
    function productAssetOf(uint64 pid, uint64 chainId) external view returns (bytes32) { return _s().products[pid].assetOf[chainId]; }
    /// @notice Unused storage; superseded by provOf. Returns only previously written values.
    function pulledOf(uint64 pid, bytes32 requestId) external view returns (uint256) { return _s().products[pid].pulledOf[requestId]; }
    /// @notice Funds reserved for the chain's redeems and not yet used by approvals (on the chain, in transit, or owed
    ///         from another chain's adapters). As of the last finalization or close; 0 after resetProvision until the
    ///         next round.
    function provOf(uint64 pid, uint64 chainId) external view returns (uint256) { return RedeemLib.provOf(_s().products[pid], chainId); }
    /// @notice Amount withdrawn from fromChain's adapters for toChain's redeems and not yet transferred to toChain.
    function oweOf(uint64 pid, uint64 fromChain, uint64 toChain) external view returns (uint256) { return RedeemLib.oweOf(_s().products[pid], fromChain, toChain); }
    /// @notice Cumulative amounts instructed into (inOf) and out of (outOf: approved payouts + transfers) the chain's
    ///         payout funds. Reported funds + outOf = cumulative arrivals; if lower than inOf, the difference has not
    ///         arrived yet.
    function lineOf(uint64 pid, uint64 chainId) external view returns (uint256 ordered, uint256 out) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.inOf[chainId], P.outOf[chainId]);
    }
    /// @notice Outstanding owes in instruction order. Each entry is the range [end - left, end) of inOf[from].
    function owesOf(uint64 pid) external view returns (ValuationStorage.Owe[] memory) { return _s().products[pid].owes; }
    /// @notice Number of requests deferred from this settle to the next. Non-zero only during FINALIZING; at close they
    ///         are compacted to the front of pending and reset to REQ_OPEN.
    function carriedCount(uint64 pid) external view returns (uint256 n) {
        ValuationStorage.Product storage P = _s().products[pid];
        for (uint256 i = 0; i < P.pending.length; i++) if (P.pending[i].state == ValuationStorage.REQ_CARRIED) n++;
        n += P.carried.length;
    }
    function isSettleRound(uint64 pid) external view returns (bool) { return _s().products[pid].settleRound; }
    function finalizeChunkSize(uint64 pid) external view returns (uint16) { return _finalizeChunkSize(_s().products[pid]); }
    /// @notice Redeem delay and NAV breaker state: redeemLead, effective breaker limit (bps), whether halted by the
    ///         breaker, and the breaker reference NAV.
    function guards(uint64 pid) external view returns (uint32 redeemLead, uint16 maxNavMoveBps, bool navHold, uint256 lastProductNav) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.redeemLead, P.maxNavMoveBps != 0 ? P.maxNavMoveBps : _s().navBreakerDefaultBps, P.navHold, P.lastProductNav);
    }
    function navBreakerParams() external view returns (uint16 defaultBps, uint16 ceilBps) { return (_s().navBreakerDefaultBps, _s().navBreakerCeilBps); }
    function redeemQueuedAt(uint64 pid, bytes32 requestId) external view returns (uint64) { return _s().products[pid].redeemQueuedAt[requestId]; }
    function feeRecipient32(uint64 pid) external view returns (bytes32) { return _s().products[pid].feeRecipient32; }
    /// @notice Partner terms (setPartnerTerms): fee rate and max JR shares paid per round.
    function partnerTerms(uint64 pid, address partner) external view returns (uint16 rateBps, uint256 roundCap) {
        ValuationStorage.Product storage P = _s().products[pid];
        bytes32 k = bytes32(uint256(uint160(partner)));
        return (P.partnerRateBps[k], P.partnerRoundCap[k]);
    }
    /// @notice PartnerShareToken supply per tranche last reported by the chain for a partner.
    function partnerUnitsOf(uint64 pid, uint64 chainId, address partner, uint8 tranche) external view returns (uint256) {
        return _s().products[pid].partnerUnitsOf[chainId][bytes32(uint256(uint160(partner)))][tranche];
    }
    /// @notice Partner payouts (JR shares) fixed for a round.
    function partnerPayouts(uint64 pid, uint256 sid) external view returns (bytes32[] memory partners, uint256[] memory shares) {
        ValuationStorage.FeeMint storage f = _s().products[pid].feeMintOf[sid];
        return (f.payoutPartners, f.payouts);
    }
    function protocolFeeRecipientOf(uint64 chainId) external view returns (bytes32) { return _s().protocolFeeRecipientOf[chainId]; }
    function pendingCounts(uint64 pid) external view returns (uint256 pending, uint256 pendingNext) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.pending.length, P.pendingNext.length - P.nextHead - P.nextHoles);
    }
    function responseState(uint64 pid, uint64 chainId) external view returns (uint32 expected, uint32 received, uint256 bits) {
        ValuationStorage.RespState storage r = _s().products[pid].resp[chainId];
        return (r.expected, r.receivedCount, r.receivedBits);
    }
    function finalizeChunks(uint64 pid, uint256 sid, uint64 chainId) external view returns (bool[] memory sent) {
        ValuationStorage.FinChunk[] storage plan = _s().products[pid].finPlan[sid][chainId];
        sent = new bool[](plan.length);
        for (uint256 i = 0; i < plan.length; i++) sent[i] = plan[i].sent;
    }
    function finalizeChains(uint64 pid, uint256 sid) external view returns (uint64[] memory) { return _s().products[pid].finChains[sid]; }
    /// @notice Per-chain sync point sent in the next COLLECT (ROUTE count, last FINALIZE round and chunk count) and the
    ///         current collection attempt.
    function spokeSync(uint64 pid, uint64 chainId) external view returns (uint256 routes, uint256 finSid, uint32 finChunks, uint64 attempt) {
        ValuationStorage.Product storage P = _s().products[pid];
        ValuationStorage.SpokeSync storage g = P.syncOf[chainId];
        return (g.routes, g.finSid, g.finChunks, P.collectAttempt);
    }
    function orchestrator() external view returns (address) { return address(_s().orchestrator); }
}
