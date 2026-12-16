// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../../MsgCodec.sol";
import { IInvestmentsV2 } from "../../../interfaces/IInvestmentsV2.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { SettleCommon } from "../SettleCommon.sol";

/// @title  FinalizeFacet
/// @notice Approves, records and sends FINALIZE chunks, then closes the round. Per chunk: pallet approval record ->
///         approval events -> send; the last chunk closes the round. Redeems reaching this point were already funded
///         within their chain's payout funds at price finalization (_fundRedeems), so there is no funding revert here.
///         FINALIZE carries no assets, only the chunk's payout total; the spoke moves that amount from its payout
///         funds (payoutAvail) to its payout reserve (payoutReserve).
contract FinalizeFacet is SettleCommon {
    function continueFinalize(uint64 pid, uint256 maxChunks) external nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        _live(P);
        if (P.phase != ValuationStorage.PHASE_FINALIZING) revert NotFinalizing();
        uint256 done;
        uint256 sid = P.settlementId;
        uint64[] memory chains = P.finChains[sid];
        for (uint256 ci = 0; ci < chains.length && done < maxChunks; ci++) {
            ValuationStorage.FinChunk[] storage plan = P.finPlan[sid][chains[ci]];
            for (uint256 k = 0; k < plan.length && done < maxChunks; k++) {
                if (plan[k].sent) continue;
                _processChunk(pid, P, chains[ci], k, uint32(plan.length));
                done++;
            }
        }
        // Close only after every chunk is sent, and only in a call that did not use all of maxChunks, so the last chunk
        // and the close need not share one tx. The close can span several calls (_closeStep); meanwhile the phase stays
        // FINALIZING and the caller keeps sending the same call.
        if (P.finSentCount == P.finTotalCount && (done == 0 || done < maxChunks)) _closeStep(pid, P);
    }

    /// @dev One step of a settle round close: continues the next stage within the CLOSE_BUDGET work units and calls
    ///      _finishRound when all stages are done.
    ///      1) Compacts the carried requests (REQ_CARRIED) to the front in place, resets them to REQ_OPEN and sets
    ///         CARRIED_BIT (the owner can refund them). The carried deposit total is counted again into
    ///         pendingDepositAssets. Carried requests are redeems and deposits not approved (depositOk: floor price, mint
    ///         limit, rated tranche below target, or an unsent chunk of a force-closed FINALIZE). Requests absorbed from
    ///         the old `carried` array have no carried mark and cannot be refunded until carried once more (NotRefundable).
    ///      2) Clears the approved entries from the back. Any entries left in the unused `carried` array are drained here once.
    ///      3) Promotes the next-round queue (_pullNext).
    ///      No assets move here: the batched ROUTE at close (_planBatch) handles held deposits and redeem withdrawals together.
    ///      During stages 1 and 2 pending is in an intermediate state; the other functions that change pending (request
    ///      intake, refunds, chunk size) run only in IDLE.
    function _closeStep(uint64 pid, ValuationStorage.Product storage P) internal {
        uint256 u = ValuationStorage.CLOSE_BUDGET;
        if (P.closeStage == 0) (P.closeStage, P.closeRead, P.closeWrite, P.pendingDepositAssets) = (1, 0, 0, 0);
        if (P.closeStage == 1) {
            uint256 n = P.pending.length;
            uint256 i = P.closeRead;
            uint256 w = P.closeWrite;
            uint256 dep = P.pendingDepositAssets;
            for (; i < n && u > 0; i++) {
                if (P.pending[i].state != ValuationStorage.REQ_CARRIED) continue; // approved entries are only read (about 2k gas, up to MAX_ROUND_REQUESTS per round)
                u--;
                if (w != i) P.pending[w] = P.pending[i];
                ValuationStorage.PendingReq storage q = P.pending[w];
                (q.state, q.carried) = (ValuationStorage.REQ_OPEN, q.carried | ValuationStorage.CARRIED_BIT); // same slot; HELD_BIT is kept
                if (q.orderType == 1) dep += q.amount;
                w++;
            }
            (P.closeRead, P.closeWrite, P.pendingDepositAssets) = (uint32(i), uint32(w), dep);
            if (i < n) return _closing(pid, P);
            P.closeStage = 2;
        }
        if (P.closeStage == 2) {
            uint256 w = P.closeWrite;
            while (P.pending.length > w && u > 0) { P.pending.pop(); u--; }
            if (P.pending.length > w) return _closing(pid, P);
            for (uint256 i = 0; i < P.carried.length; i++) P.pending.push(P.carried[i]);
            if (P.carried.length > 0) delete P.carried;
            (P.closeStage, P.closeRead, P.closeWrite) = (3, uint32(P.nextHead), uint32(_missCap(P)));
        }
        // Stage 3: closeRead = next next-round queue entry to scan, closeWrite = skips still allowed (the scan resumes across calls)
        (bool cut, uint256 next, uint256 missLeft) = _pullNext(P, u / ValuationStorage.CLOSE_MOVE_COST, P.closeRead, P.closeWrite);
        if (cut) { (P.closeRead, P.closeWrite) = (uint32(next), uint32(missLeft)); return _closing(pid, P); }
        P.closeStage = 0;
        _finishRound(pid, P);
    }

    function _closing(uint64 pid, ValuationStorage.Product storage P) internal {
        emit RoundClosing(pid, P.settlementId, P.closeStage, P.pending.length, P.pendingNext.length - P.nextHead - P.nextHoles);
    }

    /// @notice Emergency exit from FINALIZING (owner), for when chunk processing keeps failing and the round cannot close.
    ///         Requests in unprocessed chunks are not approved and are deferred to the next settle (REQ_CARRIED);
    ///         deferred redeems have their amount removed from the chain's outOf. Those chunks are rewritten as empty
    ///         (no requests, zero payout), marked sent, and the round closes. Approvals in processed chunks stand.
    ///         No chunks are sent here (sending may be what fails). Spokes respond to the next round only after
    ///         receiving every chunk of this round, so after closing a keeper sends each skipped chunk as an empty
    ///         chunk via retryFinalize. Fee minting in the fee chain's chunk 0 is included in that re-send. If the
    ///         close does not finish in one call, continueFinalize carries on with the rest.
    function forceCloseFinalize(uint64 pid) external onlyOwner nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        if (P.phase != ValuationStorage.PHASE_FINALIZING) revert NotFinalizing();
        if (P.finSentCount == P.finTotalCount) return _closeStep(pid, P); // every chunk is sent and the close is in progress; nothing to defer, just continue the close
        uint256 sid = P.settlementId;
        uint64[] memory chains = P.finChains[sid];
        uint256 skipped;
        uint256 carried;
        for (uint256 ci = 0; ci < chains.length; ci++) {
            uint64 c = chains[ci];
            ValuationStorage.FinChunk[] storage plan = P.finPlan[sid][c];
            carried += _carryUnsent(pid, P, sid, c, plan);
            (uint32 nd, uint32 nr) = (uint32(P.finDeps[sid][c].length), uint32(P.finReds[sid][c].length));
            for (uint256 k = 0; k < plan.length; k++) {
                ValuationStorage.FinChunk storage fc = plan[k];
                if (fc.sent) continue;
                (fc.depStart, fc.depEnd, fc.redStart, fc.redEnd) = (nd, nd, nr, nr); // empty ranges for the re-send
                fc.sent = true;
                skipped++;
            }
        }
        P.finSentCount = P.finTotalCount;
        emit FinalizeForceClosed(pid, sid, skipped, carried);
        _closeStep(pid, P);
    }

    /// @dev Defers requests in chain c's unsent chunks to the next settle. A request's chunk is found by the same index
    ///      as _approveRange (count of that chain's non-deferred requests in pending order). The index is taken before
    ///      the state is changed, so later requests keep their index.
    function _carryUnsent(uint64 pid, ValuationStorage.Product storage P, uint256 sid, uint64 c, ValuationStorage.FinChunk[] storage plan) internal returns (uint256 carried) {
        uint256 idx;
        uint256 back; // total payout of deferred redeems
        for (uint256 i = 0; i < P.pending.length; i++) {
            ValuationStorage.PendingReq storage q = P.pending[i];
            if (q.srcChain != c || q.state == ValuationStorage.REQ_CARRIED) continue;
            uint256 at = idx++;
            bool unsent;
            for (uint256 k = 0; k < plan.length; k++) if (at >= plan[k].start && at < plan[k].end) { unsent = !plan[k].sent; break; }
            if (!unsent) continue;
            q.state = ValuationStorage.REQ_CARRIED;
            carried++;
            if (q.orderType == 1) { emit DepositCarried(pid, sid, q.requestId, c, q.amount); continue; }
            uint256 assets = (q.amount * P.tr[q.tranche].settlePrice) / WAD;
            back += assets;
            emit RedeemCarried(pid, sid, q.requestId, c, assets);
        }
        if (back != 0) P.outOf[c] = P.outOf[c] > back ? P.outOf[c] - back : 0;
    }

    struct Buf {
        MsgCodec.SettleItem[] deps; uint256 nd;
        MsgCodec.SettleItem[] reds; uint256 nr;
        IInvestmentsV2.InvestmentApprovalInput[] items; uint256 ni;
        uint256 payout;
        ApprovedItem[] aDeps;
        ApprovedItem[] aReds;
    }

    function _processChunk(uint64 pid, ValuationStorage.Product storage P, uint64 chain, uint256 k, uint32 planLen) internal {
        uint256 sid = P.settlementId;
        ValuationStorage.FinChunk storage fc = P.finPlan[sid][chain][k];
        uint256 cap = fc.end - fc.start;
        fc.depStart = uint32(P.finDeps[sid][chain].length);
        fc.redStart = uint32(P.finReds[sid][chain].length);
        Buf memory b;
        b.deps = new MsgCodec.SettleItem[](cap);
        b.reds = new MsgCodec.SettleItem[](cap);
        b.items = new IInvestmentsV2.InvestmentApprovalInput[](cap);
        b.aDeps = new ApprovedItem[](cap);
        b.aReds = new ApprovedItem[](cap);
        _approveRange(P, chain, fc.start, fc.end, b);
        fc.depEnd = uint32(P.finDeps[sid][chain].length);
        fc.redEnd = uint32(P.finReds[sid][chain].length);

        _trim(b);
        // Revert if the pallet rejects the approval record, so state never diverges from the pallet (this is a keeper
        // tx and can be retried). Chunks with no requests (fee-only) have nothing to record.
        if (b.ni != 0) _s().investments.record_investment_approvals(pid, sid, b.items);
        _emitChunkApprovals(pid, sid, b);
        fc.payout = b.payout;
        _sendChunk(pid, P, sid, chain, abi.encode(b.deps, b.reds), k, planLen);
        fc.sent = true;
        P.finSentCount++;
    }

    /// @dev Shrinks arrays to their filled length (Buf field offsets: deps 0x00, nd 0x20, reds 0x40, nr 0x60, items 0x80, ni 0xa0).
    function _trim(Buf memory b) internal pure {
        MsgCodec.SettleItem[] memory deps = b.deps;
        MsgCodec.SettleItem[] memory reds = b.reds;
        IInvestmentsV2.InvestmentApprovalInput[] memory items = b.items;
        assembly {
            mstore(deps, mload(add(b, 0x20)))
            mstore(reds, mload(add(b, 0x60)))
            mstore(items, mload(add(b, 0xa0)))
        }
    }

    function _approveRange(ValuationStorage.Product storage P, uint64 chain, uint32 start, uint32 end, Buf memory b) internal {
        uint8 jr = P.trancheCount - 1;
        uint256 idx;
        for (uint256 i = 0; i < P.pending.length; i++) {
            ValuationStorage.PendingReq storage q = P.pending[i];
            if (q.srcChain != chain || q.state == ValuationStorage.REQ_CARRIED) continue; // deferred to the next settle
            if (idx >= end) break;
            if (idx >= start) {
                if (q.orderType == 1) _approveDeposit(P, q, jr, chain, b);
                else _approveRedeem(P, q, jr, chain, b);
            }
            idx++;
        }
    }

    /// @dev Chunk 0 on the fee chain (first chain with vaults) also carries the round's fee share minting (JR in
    ///      addrs/aux; rated tranches as per-tranche amounts appended after the prices in nums). Prices are the
    ///      round's settled prices (finPrices), so a re-send of a past round has the same bytes (the spoke
    ///      deduplicates by chunk bit).
    function _sendChunk(uint64 pid, ValuationStorage.Product storage P, uint256 sid, uint64 chain, bytes memory items, uint256 k, uint32 planLen) internal {
        MsgCodec.CccpPayload memory m;
        (m.productId, m.settlementId, m.data, m.nums) = (pid, sid, items, P.finPrices[sid]);
        (m.amount, m.chunkIndex, m.chunkCount) = (P.finPlan[sid][chain][k].payout, uint32(k), planLen);
        if (k == 0 && chain == _feeChain(P)) {
            ValuationStorage.FeeMint storage f = P.feeMintOf[sid];
            (m.addrs, m.aux) = (f.to, f.packed);
            // Rated fees are appended after the prices in tranche order: nums = [price x trancheCount, rated mint x (trancheCount - 1)].
            // If fees were minted this round (f.to non-empty), a partner tail is always appended: all rated slots
            // (including zeros) followed by per-partner payout amounts in nums, partners appended to addrs, and
            // flag = number of fee recipients. If any partner is paid, requestId = FINALIZE_PAYOUT_TAIL. Re-sends of
            // rounds that stored partner volumes (f.partners) reproduce those bytes without the marker; spokes ignore
            // an unmarked tail.
            // No tail for an SVM fee chain: its packed encoding accepts only nums of length tc or 2tc - 1.
            (bool svm, ) = _svmFeeChain(P);
            bool tail = !svm && f.to.length > 0;
            bool pay = f.payoutPartners.length > 0;
            bytes32[] storage ps = pay ? f.payoutPartners : f.partners;
            uint256[] storage pv = pay ? f.payouts : f.partnerVolume;
            if (tail && pay) m.requestId = MsgCodec.FINALIZE_PAYOUT_TAIL;
            uint256 np = tail ? ps.length : 0;
            uint256 nr = tail ? uint256(P.trancheCount) - 1 : f.rated.length;
            if (nr > 0 || tail) {
                uint256[] memory px = m.nums;
                m.nums = new uint256[](px.length + nr + np);
                for (uint256 i = 0; i < px.length; i++) m.nums[i] = px[i];
                for (uint256 i = 0; i < f.rated.length; i++) m.nums[px.length + i] = f.rated[i];
                for (uint256 i = 0; i < np; i++) m.nums[px.length + nr + i] = pv[i];
            }
            if (tail) {
                m.flag = uint8(f.to.length);
                bytes32[] memory a = new bytes32[](f.to.length + np);
                for (uint256 i = 0; i < f.to.length; i++) a[i] = f.to[i];
                for (uint256 i = 0; i < np; i++) a[f.to.length + i] = ps[i];
                m.addrs = a;
            }
        }
        _sendTo(pid, chain, 0, MsgCodec.encodeSettleDistribute(m));
        emit FinalizeStarted(pid, sid, chain, uint32(k), planLen);
    }

    function _approveDeposit(ValuationStorage.Product storage P, ValuationStorage.PendingReq storage p, uint8 jr, uint64 chain, Buf memory b) internal {
        ValuationStorage.Tranche storage tr = P.tr[p.tranche];
        uint256 shares = (p.amount * WAD) / tr.settlePrice;
        tr.units += shares;
        P.unitsOfVault[p.srcChain][P.vaultOf[p.srcChain][p.tranche]] += shares;
        P.approvedDepOf[p.srcChain] += p.amount;
        P.holdOf[p.srcChain] += p.amount; // only approved deposits are placed by the batched ROUTE at close
        P.lastProductNav += p.amount; // breaker reference: approved deposits add to next round's NAV
        if (p.tranche < jr) { tr.principal += p.amount; tr.target += p.amount; }
        MsgCodec.SettleItem memory it = MsgCodec.SettleItem(p.requestId, p.controller, shares);
        b.deps[b.nd++] = it;
        b.items[b.ni++] = IInvestmentsV2.InvestmentApprovalInput(p.requestId, _depositAlloc(P, p.srcChain, p.amount), shares);
        P.finDeps[P.settlementId][chain].push(it);
        b.aDeps[b.nd - 1] = ApprovedItem(p.requestId, p.amount, shares, tr.settlePrice);
    }

    function _approveRedeem(ValuationStorage.Product storage P, ValuationStorage.PendingReq storage p, uint8 jr, uint64 chain, Buf memory b) internal {
        ValuationStorage.Tranche storage tr = P.tr[p.tranche];
        uint256 priceUsed = tr.settlePrice;
        uint256 assets = (p.amount * priceUsed) / WAD;
        if (p.tranche < jr && tr.units > 0) {
            uint256 cut = tr.principal * p.amount / tr.units;
            tr.principal = tr.principal > cut ? tr.principal - cut : 0;
            uint256 tcut = tr.target * p.amount / tr.units;
            tr.target = tr.target > tcut ? tr.target - tcut : 0;
        }
        tr.units -= p.amount;
        bytes32 rv = P.vaultOf[p.srcChain][p.tranche];
        mapping(bytes32 => uint256) storage uv = P.unitsOfVault[p.srcChain];
        uv[rv] = uv[rv] > p.amount ? uv[rv] - p.amount : 0;
        if (P.openRedeems > 0) P.openRedeems--; // guard: some older requests were not counted
        MsgCodec.SettleItem memory it = MsgCodec.SettleItem(p.requestId, p.controller, assets);
        b.reds[b.nr++] = it;
        b.items[b.ni++] = IInvestmentsV2.InvestmentApprovalInput(p.requestId, _redeemAlloc(P, p.srcChain, p.amount), assets);
        b.payout += assets;
        P.lastProductNav = P.lastProductNav > assets ? P.lastProductNav - assets : 0; // breaker reference: paid redeems leave next round's NAV
        P.finReds[P.settlementId][chain].push(it);
        b.aReds[b.nr - 1] = ApprovedItem(p.requestId, p.amount, assets, priceUsed);
    }

    /// @dev Redeem approval allocation: the source chain's MultichainAdapter (pallet rule: allocations sum to the
    ///      requested shares). For a vault-only source chain, whose MultichainAdapter is not on the pallet, split
    ///      across adapter chains by weight.
    function _redeemAlloc(ValuationStorage.Product storage P, uint64 srcChain, uint256 amount) internal view returns (IInvestmentsV2.Allocation[] memory alloc) {
        if (_vaultOnlyChain(P, srcChain)) return _depositAlloc(P, srcChain, amount);
        alloc = new IInvestmentsV2.Allocation[](1);
        alloc[0] = IInvestmentsV2.Allocation(_mcOf(P, srcChain), srcChain, amount);
    }

    /// @dev Deposit approval allocation: per-chain MultichainAdapter by chain weight.
    function _depositAlloc(ValuationStorage.Product storage P, uint64 srcChain, uint256 amount) internal view returns (IInvestmentsV2.Allocation[] memory alloc) {
        (uint64[] memory cs, uint256[] memory amts) = _depositSplit(P, srcChain, amount);
        alloc = new IInvestmentsV2.Allocation[](cs.length);
        for (uint256 i = 0; i < cs.length; i++) alloc[i] = IInvestmentsV2.Allocation(_mcOf(P, cs[i]), cs[i], amts[i]);
    }

    function _mcOf(ValuationStorage.Product storage P, uint64 chainId) internal view returns (bytes32) {
        for (uint256 i = 0; i < P.chains.length; i++) if (P.chains[i].chainId == chainId) return P.chains[i].mcAdapter;
        return bytes32(0);
    }

    function _emitChunkApprovals(uint64 pid, uint256 sid, Buf memory b) internal {
        ApprovedItem[] memory d = b.aDeps;
        ApprovedItem[] memory r = b.aReds;
        uint256 nd = b.nd;
        uint256 nr = b.nr;
        assembly { mstore(d, nd) mstore(r, nr) }
        if (nd > 0) emit DepositsApproved(pid, sid, d);
        if (nr > 0) emit RedeemsApproved(pid, sid, r);
    }

    /// @notice Re-sends a sent FINALIZE chunk (keeper), including chunks of past rounds: a spoke does not respond to the
    ///         next round until it has applied every FINALIZE of the previous one, so a lost chunk must remain
    ///         re-sendable after the next round opens.
    function retryFinalize(uint64 pid, uint256 sid, uint64 chainId, uint32 chunkIndex) external onlyKeeper nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        ValuationStorage.FinChunk[] storage plan = P.finPlan[sid][chainId];
        if (chunkIndex >= plan.length) revert ChunkOutOfRange(chunkIndex, uint32(plan.length));
        ValuationStorage.FinChunk storage fc = plan[chunkIndex];
        if (!fc.sent) revert ChunkNotSent();
        bytes memory items = abi.encode(_slice(P.finDeps[sid][chainId], fc.depStart, fc.depEnd), _slice(P.finReds[sid][chainId], fc.redStart, fc.redEnd));
        _sendChunk(pid, P, sid, chainId, items, chunkIndex, uint32(plan.length)); // same bytes as the original; the spoke deduplicates by chunk bit
    }

    function _slice(MsgCodec.SettleItem[] storage src, uint32 start, uint32 end) internal view returns (MsgCodec.SettleItem[] memory out) {
        out = new MsgCodec.SettleItem[](end - start);
        for (uint32 i = start; i < end; i++) out[i - start] = src[i];
    }
}
