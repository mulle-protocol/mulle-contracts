// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../../MsgCodec.sol";
import { ValRecordsLib } from "../../../libraries/ValRecordsLib.sol";
import { Addr32 } from "../../../libraries/Addr32.sol";
import { PartnerLib } from "../../../libraries/PartnerLib.sol";
import { RedeemLib } from "../../../libraries/RedeemLib.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { SettleCommon } from "../SettleCommon.sol";

interface IProductManagerOwner { function owner() external view returns (address); }

/// @title  ResponseFacet
/// @notice Reassembles RESPONSE chunks, sets prices, decides redeem funding and plans FINALIZE.
///         RESPONSE carries no assets, only reports: chain NAV, payout funds (payoutAvail), cumulative transfers out
///         and in, cumulative deposits.
///         Product NAV = sum(chain NAV) + in transit (sum(out) - sum(in), signed) - deposits without shares yet
///         (sum(deposit totals) - sum(approved totals)).
///         In a settle round, redeems are approved only within the payout funds physically on their chain; the rest
///         are deferred to the next settle and transfers from chains with surplus are planned. Withdrawals are
///         ordered by the batched ROUTE at close. A NAV round only sets prices and records, and closes in this tx.
contract ResponseFacet is SettleCommon {
    function onNavResponse(uint64 srcChain, bytes calldata message) external onlyOrchestrator nonReentrant {
        MsgCodec.CccpPayload memory pl = MsgCodec.decode(message);
        uint64 pid = pl.productId;
        ValuationStorage.Product storage P = _p(pid);
        ValuationStorage.RespState storage rs = P.resp[srcChain];
        // Not collecting, old round, old collection attempt, or chunk metadata mismatch: drop and emit an event instead
        // of reverting, which would fail the delivery.
        bool last = pl.chunkIndex + 1 == pl.chunkCount;
        if (P.phase != ValuationStorage.PHASE_COLLECTING || pl.settlementId != P.settlementId + 1
            || uint256(pl.requestId) != P.collectAttempt || pl.chunkCount == 0 || pl.chunkIndex >= pl.chunkCount
            || pl.chunkCount > ValuationStorage.MAX_CHUNKS || (rs.expected != 0 && rs.expected != pl.chunkCount)
            || (last && (pl.nums.length < 4 || pl.nums.length - 4 != pl.addrs.length))) {
            emit ResponseIgnored(pid, pl.settlementId, srcChain);
            return;
        }
        if (rs.expected == 0) rs.expected = pl.chunkCount;
        uint256 bit = uint256(1) << pl.chunkIndex;
        if (rs.receivedBits & bit != 0) return;
        rs.receivedBits |= bit;
        rs.receivedCount++;
        if (pl.data.length > 64) P.navValsBuf.push(pl.data);

        if (last) { // final values are in the last chunk only
            P.navOf[srcChain] = pl.amount;
            P.payoutAvailOf[srcChain] = pl.aux;
            _storeCums(P, srcChain, pl.nums);
            PartnerLib.store(P, srcChain, pl.addrs, pl.nums); // addrs pairs with nums[4..] (lengths checked above)
        }
        if (rs.receivedCount == rs.expected) {
            P.respDoneCount++;
            emit NavReceived(pid, P.settlementId + 1, srcChain, P.navOf[srcChain], pl.chunkIndex, rs.expected);
        } else {
            emit ResponseChunkApplied(pid, P.settlementId + 1, srcChain, pl.chunkIndex, rs.expected);
        }
        if (P.respDoneCount == P.collectChains.length && !P.navHold) {
            // While paused, prices are not set (NAV round close and ROUTE sends also wait); acceptNav continues after unpausing.
            if (_isPaused(P)) emit NavHeldWhilePaused(pid, P.settlementId + 1);
            // Stale reports are not used. Do not revert (it would fail the delivery); collect again instead.
            else if (_stale(P)) emit NavExpired(pid, P.settlementId + 1);
            else _confirmPrices(pid, P);
        }
    }

    /// @dev Last chunk nums[0..3] = [cumulative out, cumulative in, cumulative deposits, adapter withdrawable amount].
    function _storeCums(ValuationStorage.Product storage P, uint64 c, uint256[] memory nums) internal {
        (P.moveOutOf[c], P.moveInOf[c], P.depositCumOf[c], P.freeOf[c]) = (nums[0], nums[1], nums[2], nums[3]);
    }

    /// @dev Sets prices after the last response. If the NAV breaker trips, stops; acceptNav can continue with the same reports.
    function _confirmPrices(uint64 pid, ValuationStorage.Product storage P) internal {
        uint256 productNav = _productNav(P);
        uint16 bps = P.maxNavMoveBps != 0 ? P.maxNavMoveBps : _s().navBreakerDefaultBps;
        uint256 last = P.lastProductNav;
        if (bps != 0 && last != 0) {
            uint256 diff = productNav > last ? productNav - last : last - productNav;
            if (diff * 10_000 > last * bps) {
                P.navHold = true;
                emit NavBreakerTripped(pid, P.settlementId + 1, last, productNav);
                return;
            }
        }
        _confirm(pid, P, productNav);
    }

    /// @notice Continues a round whose responses are all in but whose prices were not set (curator or guardian; not
    ///         while paused). Use abortCollect to discard it instead.
    ///         Rejected after NAV_MAX_AGE since collection start, so stale prices are never used for approvals.
    ///         A breaker-held round (navHold) is finalized with the reported values. A round held because it completed
    ///         while paused re-runs the breaker check. Rejected if any response is missing (finalizing then would use
    ///         a NAV of 0 for that chain).
    function acceptNav(uint64 pid) external nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        if (msg.sender != P.curator && msg.sender != _s().guardian) revert NotCurator();
        if (_isPaused(P)) revert Paused();
        if (P.phase != ValuationStorage.PHASE_COLLECTING || P.respDoneCount != P.collectChains.length) revert NoNavHold();
        if (_stale(P)) revert SnapshotExpired(P.collectStartedAt + ValuationStorage.NAV_MAX_AGE);
        emit NavAccepted(pid, P.settlementId + 1, msg.sender);
        if (!P.navHold) { _confirmPrices(pid, P); return; }
        P.navHold = false;
        _confirm(pid, P, _productNav(P));
    }

    function _confirm(uint64 pid, ValuationStorage.Product storage P, uint256 productNav) internal {
        P.settlementId += 1;
        P.lastProductNav = productNav;

        _accrueTargets(P);
        _computePrices(P, productNav);
        if (P.settleRound) _takeFees(pid, P); // settle rounds only, since minted fees are sent in FINALIZE
        _checkShortfall(pid, P);

        ValRecordsLib.mergeAndRecord(address(_s().investments), pid, P.settlementId, P.navValsBuf);
        delete P.navValsBuf;

        if (!P.settleRound) { _closeNavRound(pid, P); return; }
        _fundRedeems(pid, P);
        _planFinalize(P);
        P.phase = ValuationStorage.PHASE_FINALIZING;
    }

    /// @dev Sums chain reports. The in-transit term is signed: if the sender reported before sending and the receiver
    ///      after receiving, sum(in) > sum(out) and the amount is counted in both chain NAVs, so it must be subtracted.
    ///      Deposits enter a chain's NAV on arrival, so the unapproved part of reported deposit totals is subtracted;
    ///      this is correct regardless of which round's report includes a late deposit.
    function _productNav(ValuationStorage.Product storage P) internal view returns (uint256) {
        uint256 plus;
        uint256 minus;
        for (uint256 i = 0; i < P.chains.length; i++) {
            uint64 c = P.chains[i].chainId;
            plus += P.navOf[c] + P.moveOutOf[c];
            minus += P.moveInOf[c];
            uint256 dep = P.depositCumOf[c];
            uint256 ok = P.approvedDepOf[c];
            if (dep > ok) minus += dep - ok;
        }
        return plus > minus ? plus - minus : 0;
    }

    /// @dev Sets the deposit halt if the settled JR price (after fees) is at or below shortfallPx; cleared via
    ///      resumeDeposits. SR impairment implies JR NAV 0, so it also trips this. Spokes learn of it in the next COLLECT.
    function _checkShortfall(uint64 pid, ValuationStorage.Product storage P) internal {
        ValuationStorage.Tranche storage J = P.tr[P.trancheCount - 1];
        if (P.depositsHalted || J.units == 0 || J.settlePrice > P.shortfallPx) return;
        P.depositsHalted = true;
        emit DepositsHalted(pid, P.settlementId, J.settlePrice);
    }

    /// @dev Per chain, approves redeems in FIFO order within that chain's payout funds and marks the rest REQ_CARRIED
    ///      for the next settle. Once a chain overflows, all later redeems on it are deferred (strict FIFO), so small
    ///      redeems cannot repeatedly take funds ahead of a large one.
    ///      Two kinds of moves are planned (sent as ROUTE at close): transferring arrived funds owed to another chain
    ///      (even if the sending chain has deferrals), and moving surplus from chains without deferrals to chains
    ///      still short.
    ///      Coverage: JR redeems that would push JR/SR below minJrBps are also deferred (no extra withdrawal).
    function _fundRedeems(uint64 pid, ValuationStorage.Product storage P) internal {
        (uint256 sen, uint256 jv) = _coverage(P, true);
        RedeemLib.fund(P, pid, sen, jv); // in a library to stay under the EIP-170 size limit
    }

    /// @dev Plans chunks per chain, records each chain's last FINALIZE (sid, chunk count) for the next COLLECT, and stores
    ///      prices for re-sends.
    function _planFinalize(ValuationStorage.Product storage P) internal {
        uint256 sid = P.settlementId;
        // Use the chains declared in SettleStarted: a chain left with no requests still gets one empty chunk, so every
        // declared leg completes. Fall back to the current queue if nothing was declared.
        uint64[] memory fin = P.finDeclared[sid];
        if (fin.length == 0) fin = _finalizeTargets(P);
        uint16 size = _finalizeChunkSize(P);
        uint256 total;
        for (uint8 t = 0; t < P.trancheCount; t++) P.finPrices[sid].push(P.tr[t].settlePrice);
        for (uint256 i = 0; i < fin.length; i++) {
            uint64 c = fin[i];
            P.finChains[sid].push(c);
            uint256 reqCount;
            for (uint256 j = 0; j < P.pending.length; j++) if (P.pending[j].srcChain == c && P.pending[j].state != ValuationStorage.REQ_CARRIED) reqCount++; // deferred requests are excluded
            uint32 cc = uint32((reqCount + size - 1) / size);
            if (cc == 0) cc = 1; // fee chain with no requests: one empty chunk carrying only fee minting
            for (uint32 k = 0; k < cc; k++) {
                uint32 start = k * size;
                uint256 endU = uint256(start) + size;
                uint32 end = endU > reqCount ? uint32(reqCount) : uint32(endU);
                P.finPlan[sid][c].push(ValuationStorage.FinChunk(start, end, 0, false, 0, 0, 0, 0));
            }
            (P.syncOf[c].finSid, P.syncOf[c].finChunks) = (sid, cc);
            total += cc;
        }
        P.finTotalCount = total;
        P.finSentCount = 0;
    }

    /// @dev Charges curator fees (annual management + performance above the high-water mark) by minting units: NAV is
    ///      unchanged and the price drops; no assets move.
    ///      Management: each tranche mints its own shares (only that tranche is diluted); JR uses Product.mgmtFeeBps,
    ///      rated tranches Tranche.mgmtFeeBps. Accrued as bps x seconds per rate period since lastFeeAt (mgmtBpsSec).
    ///      Performance: charged on gains of the whole product (rated + JR), all minted as JR shares. For a rated
    ///      tranche, gains above feeHwm x perfFeeBps are computed as an amount and added to the JR fee, so rated
    ///      holders are not diluted. The rated amount is limited to JR gains above its high-water mark minus JR's own
    ///      performance fee; any shortfall is dropped (RatedPerfFee.skipped). Rated high-water marks still advance.
    ///      New units are minted to curator and protocol as shares on the fee chain (FINALIZE chunk 0). Partner
    ///      payouts are fixed here as well. Settle rounds only.
    ///      Per-round charge is capped at 50% of the tranche NAV (for JR, including the added rated amounts).
    function _takeFees(uint64 pid, ValuationStorage.Product storage P) internal {
        _rollMgmt(P); // periods before a mid-round rate change were already accrued at the old rate
        P.lastFeeAt = uint64(block.timestamp);
        uint8 jr = P.trancheCount - 1;
        uint256[] memory px = new uint256[](P.trancheCount); // prices before fee minting; basis for partner value
        for (uint8 t = 0; t <= jr; t++) px[t] = P.tr[t].settlePrice;
        (uint256 extra, bool anyP) = _ratedFees(pid, P);
        ValuationStorage.FeeMint storage m = P.feeMintOf[P.settlementId];
        uint256 fj; uint256 fjP; uint256 feej;
        (fj, fjP, feej, P.jrHwm) = _feeOn(P, P.tr[jr], jr, _takeMgmt(P, jr), P.perfFeeBps, P.jrHwm, extra);
        if (fj > 0) {
            m.packed = (fj - fjP) | (fjP << 128);
            anyP = anyP || fjP > 0;
            emit FeesTaken(pid, P.settlementId, _feeChain(P), fj - fjP, fjP, feej);
        }
        if ((fj > 0 || m.rated.length > 0) && m.to.length == 0) {
            (bytes32 to, bytes32 prot) = _feeRecipients(P);
            m.to.push(to);
            if (anyP) m.to.push(prot);
            if (fj > 0) _partnerPayouts(pid, P, m, px);
        }
    }

    /// @dev Fixes partner payouts. Skipped on an SVM fee chain, where FINALIZE carries no partner tail.
    function _partnerPayouts(uint64 pid, ValuationStorage.Product storage P, ValuationStorage.FeeMint storage m, uint256[] memory px) internal {
        (bool svm, ) = _svmFeeChain(P);
        if (!svm) PartnerLib.payouts(P, m, pid, px);
    }

    /// @dev Rated tranche fees: management fees mint that tranche's shares; performance fees are returned as an amount
    ///      (`extra`, added to the JR fee). anyP = whether any protocol share was minted.
    function _ratedFees(uint64 pid, ValuationStorage.Product storage P) internal returns (uint256 extra, bool anyP) {
        uint8 jr = P.trancheCount - 1;
        // Room for rated performance fees = JR gains above its high-water mark - JR's own performance fee
        uint256 room = P.tr[jr].settlePrice > P.jrHwm ? (P.tr[jr].settlePrice - P.jrHwm) * P.tr[jr].units / WAD : 0;
        room -= room * P.perfFeeBps / BPS;
        for (uint8 t = 0; t < jr; t++) {
            uint256 take = _ratedPerf(pid, P, t, room);
            (room, extra) = (room - take, extra + take);
            anyP = _ratedMgmt(pid, P, t) || anyP;
        }
    }

    /// @dev Portion of rated tranche t's performance fee charged now (within room). The rest is dropped; _ratedMgmt still
    ///      advances the high-water mark.
    function _ratedPerf(uint64 pid, ValuationStorage.Product storage P, uint8 t, uint256 room) internal returns (uint256 take) {
        ValuationStorage.Tranche storage R = P.tr[t];
        uint256 hwm = R.feeHwm == 0 ? WAD : R.feeHwm;
        if (R.settlePrice <= hwm) return 0;
        uint256 perf = (R.settlePrice - hwm) * R.units / WAD * R.perfFeeBps / BPS;
        if (perf == 0) return 0;
        take = perf < room ? perf : room;
        emit RatedPerfFee(pid, P.settlementId, t, take, perf - take);
    }

    /// @dev Mints rated tranche t's management fee and updates its high-water mark. Called even with zero fees, so the
    ///      mark always tracks price and enabling a performance fee later does not charge earlier gains (same as JR).
    ///      Returns whether a protocol share was minted.
    function _ratedMgmt(uint64 pid, ValuationStorage.Product storage P, uint8 t) internal returns (bool) {
        ValuationStorage.Tranche storage R = P.tr[t];
        (uint256 f, uint256 fP, uint256 fee, uint256 hwm) = _feeOn(P, R, t, _takeMgmt(P, t), 0, R.feeHwm == 0 ? WAD : R.feeHwm, 0);
        R.feeHwm = hwm;
        if (f == 0) return false;
        ValuationStorage.FeeMint storage m = P.feeMintOf[P.settlementId];
        if (m.rated.length == 0) m.rated = new uint256[](P.trancheCount - 1);
        m.rated[t] = (f - fP) | (fP << 128);
        emit RatedFeesTaken(pid, P.settlementId, t, _feeChain(P), f - fP, fP, fee);
        return fP > 0;
    }

    /// @dev Returns and clears accrued management fee (bps x seconds).
    function _takeMgmt(ValuationStorage.Product storage P, uint8 t) internal returns (uint256 bpsSec) { bpsSec = P.mgmtBpsSec[t]; delete P.mgmtBpsSec[t]; }

    /// @dev Fee share recipients (curator, protocol) as 32-byte addresses. SVM fee chain: feeRecipient32 and
    ///      protocolFeeRecipientOf[chain] (an EVM address is not valid there; setFees refuses fees without
    ///      feeRecipient32). EVM: feeRecipient, or if unset the ProductManager's owner, since shares minted to
    ///      P.curator (the ProductManager contract) would be stuck. The protocol share applies only if it has a recipient.
    function _feeRecipients(ValuationStorage.Product storage P) internal view returns (bytes32 to, bytes32 prot) {
        prot = _protocolTo(P);
        (bool svm, ) = _svmFeeChain(P);
        if (svm) return (P.feeRecipient32, prot);
        to = Addr32.from(P.feeRecipient == address(0) ? IProductManagerOwner(P.curator).owner() : P.feeRecipient);
    }

    /// @dev Protocol fee recipient: protocolFeeRecipientOf[chain] on an SVM fee chain, else protocolFeeRecipient. 0 = no protocol share.
    function _protocolTo(ValuationStorage.Product storage P) internal view returns (bytes32) {
        (bool svm, uint64 c) = _svmFeeChain(P);
        return svm ? _s().protocolFeeRecipientOf[c] : Addr32.from(_s().protocolFeeRecipient);
    }

    /// @dev Fee for one tranche: minted units f (of which fP is the protocol share), fee value, and new high-water mark.
    ///      An empty tranche resets the mark to 1.0 (new holders start fresh). The protocol share applies only if the
    ///      fee chain has a protocol recipient. `extra` is an additional amount (rated performance fees added to JR).
    function _feeOn(ValuationStorage.Product storage P, ValuationStorage.Tranche storage T, uint8 t, uint256 mgmtBpsSec, uint16 perfBps, uint256 hwm, uint256 extra)
        internal returns (uint256 f, uint256 fP, uint256 fee, uint256 newHwm)
    {
        if (T.units == 0) return (0, 0, 0, WAD);
        uint256 nav = T.settlePrice * T.units / WAD;
        // Management fee is based on the tranche NAV, matching who bears it (that tranche is diluted).
        fee = nav * mgmtBpsSec / (uint256(BPS) * YEAR) + extra;
        if (T.settlePrice > hwm) fee += (T.settlePrice - hwm) * T.units / WAD * perfBps / BPS;
        if (fee * 2 > nav) fee = nav / 2;
        if (fee > 0) {
            f = fee * T.units / (nav - fee);
            T.units += f;
            T.settlePrice = _priceOf(nav, T.units);
            uint64 c = _feeChain(P);
            P.unitsOfVault[c][P.vaultOf[c][t]] += f;
            if (_protocolTo(P) != 0) fP = f * _s().protocolFeeShareBps / BPS;
        }
        newHwm = T.settlePrice > hwm ? T.settlePrice : hwm;
    }

    /// @dev Waterfall: rated tranches in priority order up to their targets; the remainder goes to JR.
    function _computePrices(ValuationStorage.Product storage P, uint256 productNav) internal {
        uint256 rem = productNav;
        uint8 jr = P.trancheCount - 1;
        for (uint8 t = 0; t < jr; t++) {
            ValuationStorage.Tranche storage tr = P.tr[t];
            uint256 nav = tr.target < rem ? tr.target : rem;
            rem -= nav;
            tr.settlePrice = _priceOf(nav, tr.units);
        }
        P.tr[jr].settlePrice = _priceOf(rem, P.tr[jr].units);
    }

    function _priceOf(uint256 nav, uint256 units) internal pure returns (uint256 p) {
        if (units == 0) return WAD;
        p = (nav * WAD) / units;
        if (p == 0) p = 1;
    }
}
