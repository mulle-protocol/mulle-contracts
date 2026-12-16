// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../MsgCodec.sol";
import { IInvestmentsV2 } from "../../interfaces/IInvestmentsV2.sol";
import { ValuationStorage } from "./ValuationStorage.sol";
import { ValuationBase } from "./ValuationBase.sol";
import { RedeemLib } from "../../libraries/RedeemLib.sol";

/// @title  SettleCommon
/// @notice Round close logic. NAV rounds close in the price finalization tx; settle rounds close in the close stage of
///         continueFinalize.
abstract contract SettleCommon is ValuationBase {
    /// @dev NAV round close. It runs inside the relayer tx that delivers the last response, so it moves at most
    ///      NAV_CLOSE_MOVES requests from the next-round queue (there are no approvals, so pending is unchanged).
    ///      A settle round close is split across calls by FinalizeFacet._closeStep, which then calls _finishRound.
    function _closeNavRound(uint64 pid, ValuationStorage.Product storage P) internal {
        _pullNext(P, ValuationStorage.NAV_CLOSE_MOVES, P.nextHead, _missCap(P));
        _finishRound(pid, P);
    }

    /// @dev Apply settled prices -> record tranche settlement on the pallet -> send fund move instructions ->
    ///      batched ROUTE at close -> Settled.
    function _finishRound(uint64 pid, ValuationStorage.Product storage P) internal {
        uint8 tc = P.trancheCount;
        for (uint8 t = 0; t < tc; t++) P.tr[t].lastPrice = P.tr[t].settlePrice;
        uint256 productNavPost = _recordTrancheSettlement(pid, P);
        _sendMoves(pid, P);
        _planBatch(pid, P);
        P.finSentCount = 0;
        P.finTotalCount = 0;
        P.phase = ValuationStorage.PHASE_IDLE;
        P.lastCloseAt = uint64(block.timestamp);
        uint8 jr = tc - 1;
        emit Settled(pid, P.settlementId, productNavPost,
            (P.tr[0].settlePrice * P.tr[0].units) / WAD,
            tc > 1 ? (P.tr[jr].settlePrice * P.tr[jr].units) / WAD : 0);
    }

    /// @dev Moves the next-round queue into pending from nextHead: up to per-chain capacity (_chainCap), up to
    ///      MAX_ROUND_REQUESTS in total, and up to maxMoves requests in this call. Requests from a full chain are
    ///      skipped (they stay and lead the next round) while later requests from other chains are moved, so one chain
    ///      cannot block another. Entries moved from behind a skipped one are cleared to srcChain = 0 (holes, counted
    ///      in nextHoles). When the total cap is reached the loop stops for every chain; if the per-chain caps add up
    ///      to more than the total cap, one chain can fill the round and push other chains' requests to the next round.
    ///      nextHead advances only over leading moved entries and holes.
    ///      Resuming (split close): pass from = the entry where the previous call stopped and misses = the skips still
    ///      allowed, and the scan continues from there. Rescanning from head would count the earlier skips and holes
    ///      again and use up the allowance early. from > head means some entries before it were already skipped.
    ///      Cost bound: at most chunk size x MAX_CHUNKS unmoved entries (skips and holes, _missCap) are visited per
    ///      close, and the loop stops once every chain is full.
    ///      cut = the call stopped at maxMoves (more requests may still fit); pass next and missLeft to the next call.
    ///      Requests behind a long backlog from one chain move closer each round until the backlog shrinks.
    function _pullNext(ValuationStorage.Product storage P, uint256 maxMoves, uint256 from, uint256 misses)
        internal returns (bool cut, uint256 next, uint256 missLeft)
    {
        uint256[] memory room = _chainRoom(P); // remaining capacity per chain
        uint256 full;
        for (uint256 j = 0; j < room.length; j++) if (room[j] == 0) full++;
        uint256 h = P.nextHead;
        uint256 holes = P.nextHoles;
        // An entry was skipped earlier exactly when the current entry is past head; while nothing is skipped, head follows the scan
        for (next = from < h ? h : from; next < P.pendingNext.length && full < room.length && misses > 0 && P.pending.length < ValuationStorage.MAX_ROUND_REQUESTS; next++) {
            ValuationStorage.PendingReq storage r = P.pendingNext[next];
            if (r.srcChain == 0) { misses--; if (h == next) { h = next + 1; holes--; } continue; } // hole
            uint256 j = _idx(P, r.srcChain);
            if (room[j] == 0) { misses--; continue; } // skip; head stops here
            if (maxMoves == 0) { cut = true; break; }
            maxMoves--;
            if (--room[j] == 0) full++;
            P.pending.push(r);
            if (h < next) { r.srcChain = 0; holes++; } else h = next + 1;
            if (r.orderType != 1) continue;
            P.pendingDepositAssets += r.amount;
            P.pendingDepositAssetsNext -= r.amount;
            if (r.tranche < P.trancheCount - 1) P.nextSrDep = P.nextSrDep > r.amount ? P.nextSrDep - r.amount : 0; // clamp: older entries may not be included in the total
        }
        (P.nextHead, P.nextHoles) = (h, holes);
        missLeft = misses;
    }

    /// @dev Remaining capacity of each chain in this round: _chainCap minus that chain's requests in pending, never below 0.
    function _chainRoom(ValuationStorage.Product storage P) internal view returns (uint256[] memory room) {
        uint256 n = P.chains.length;
        room = new uint256[](n);
        uint256[] memory cnt = new uint256[](n);
        for (uint256 i = 0; i < P.pending.length; i++) cnt[_idx(P, P.pending[i].srcChain)]++;
        for (uint256 j = 0; j < n; j++) { uint256 c = _chainCap(P, P.chains[j].chainId); room[j] = cnt[j] < c ? c - cnt[j] : 0; }
    }

    /// @dev Number of skipped entries and holes one close may visit (for a split close, across all its calls).
    function _missCap(ValuationStorage.Product storage P) internal view returns (uint256) {
        return uint256(_finalizeChunkSize(P)) * ValuationStorage.MAX_CHUNKS;
    }

    /// @dev Sends this settle's payout fund moves ([from, to, amount, ...] collected by _fundRedeems) as one ROUTE per
    ///      source chain (payout funds -> other chains' payout funds).
    function _sendMoves(uint64 pid, ValuationStorage.Product storage P) internal {
        uint256[] memory mv = P.moves;
        if (mv.length == 0) return;
        delete P.moves;
        for (uint256 c = 0; c < P.chains.length; c++) {
            uint64 from = P.chains[c].chainId;
            uint256[] memory legs = new uint256[](mv.length);
            uint256 m;
            for (uint256 i = 0; i < mv.length; i += 3)
                if (mv[i] == from) (legs[m], legs[m + 1], legs[m + 2], m) = (mv[i + 1], mv[i + 2], MsgCodec.BUCKET_PAYOUT, m + 3);
            if (m == 0) continue;
            assembly { mstore(legs, m) }
            _sendRoute(pid, from, bytes32(P.settlementId), MsgCodec.BUCKET_PAYOUT, legs, P.bridge);
        }
    }

    struct Batch {
        uint256[] hold;   // per chain: held deposits awaiting placement
        uint256[] need;   // per chain: payout funds still to be provided
        uint256[] free;   // per chain: amount withdrawable from adapters
        uint256[] pull;   // per chain: adapter withdrawal into that chain's payout funds
        uint256[][] legs; // per chain: ROUTE legs from held deposits [chain index, amount, bucket, ...]
        uint256[] nl;     // used length of each legs array
        uint256[] credit; // per chain: amount instructed directly into its payout funds this close (held deposits from any chain, own adapters)
        uint256[] owe;    // [from * n + to]: amount withdrawn from `from`'s adapters for `to`; lands in `from`'s payout funds first
        uint256 floor;    // min cross-spoke transfer amount (0 if none)
        uint256 slots;    // remaining capacity in owes
    }

    /// @dev Batched ROUTE at round close: groups deposit placement and redeem withdrawals per chain.
    ///      1) Payout funds: each chain's need is the sum of its pending redeems (last settled price plus margin)
    ///         minus funds already reserved for it (RedeemLib.needs). It is filled in order from: own held deposits,
    ///         other chains' held deposits (if a bridge exists), own adapters, other chains' adapters. Filled amounts
    ///         are credited to the receiving chain; unfilled need is retried at the next close. Withdrawals from
    ///         another chain's adapters land in that chain's payout funds, so they are recorded in owes and
    ///         transferred, in instruction order, as they arrive at the next settle's finalization
    ///         (RedeemLib._passOn). Amounts below the minimum transfer amount cannot cross chains: such held deposits
    ///         are not used, and other chains' adapters are withdrawn by at least the minimum.
    ///      2) Remaining held deposits are placed to fill chains whose invested assets are furthest below their
    ///         weight; chains above target send to chains below. With no bridge, each chain keeps its own.
    ///      At most two ROUTEs per chain (from held deposits, from adapters).
    ///      Greedy matching; not a minimum-transfer optimum.
    function _planBatch(uint64 pid, ValuationStorage.Product storage P) internal {
        uint256 n = P.chains.length;
        Batch memory b = _batchInit(P, n);
        bool br = P.bridge != MsgCodec.BRIDGE_NONE;
        b.need = RedeemLib.needs(P);
        if (br) (b.floor, b.slots) = (RedeemLib.minMove(P), ValuationStorage.MAX_OWES - P.owes.length);
        for (uint256 t = 0; t < n; t++) _fill(b, t, t, true);
        if (br) for (uint256 t = 0; t < n; t++) for (uint256 f = 0; f < n; f++) if (f != t) _fill(b, f, t, true);
        // Every chain uses its own adapters before any chain uses another chain's adapters. Otherwise an earlier chain
        // could drain a later chain's adapters, forcing the later chain to withdraw elsewhere and creating mutual owes.
        for (uint256 t = 0; t < n; t++) _fill(b, t, t, false);
        // Rotate the starting receiving chain each round so limited owes capacity is not always taken by the first chain.
        if (br) for (uint256 i = 0; i < n; i++) { uint256 t = (i + P.settlementId) % n; for (uint256 f = 0; f < n; f++) if (f != t) _fill(b, f, t, false); }
        _bookPulls(P, b);
        _place(P, b, br);
        _sendBatch(pid, P, b);
    }

    function _batchInit(ValuationStorage.Product storage P, uint256 n) internal returns (Batch memory b) {
        (b.hold, b.free, b.pull, b.nl, b.credit) = (new uint256[](n), new uint256[](n), new uint256[](n), new uint256[](n), new uint256[](n));
        b.owe = new uint256[](n * n);
        b.legs = new uint256[][](n);
        for (uint256 i = 0; i < n; i++) {
            uint64 c = P.chains[i].chainId;
            (b.hold[i], b.free[i]) = (P.holdOf[c], P.freeOf[c]);
            P.holdOf[c] = 0;
            b.legs[i] = new uint256[](6 * n); // destination chains x 2 buckets (payout, adapter) x 3 words
        }
    }

    /// @dev Fills chain t's need from chain f: from f's held deposits (a leg to t's payout funds) if fromHold, else from
    ///      f's adapters (withdrawal into f's payout funds).
    ///      When f != t, amounts below the minimum transfer cannot cross: held deposits are skipped, and adapters are
    ///      withdrawn by the minimum (or skipped if that much is unavailable; any excess stays in t's payout funds for
    ///      later redeems). Cross-chain adapter withdrawals are recorded as owes and skipped if owes is full.
    function _fill(Batch memory b, uint256 f, uint256 t, bool fromHold) internal pure {
        uint256 have = fromHold ? b.hold[f] : b.free[f];
        uint256 x = b.need[t] < have ? b.need[t] : have;
        if (x == 0) return;
        if (f != t && x < b.floor) {
            if (fromHold || have < b.floor) return;
            x = b.floor;
        }
        if (f != t && !fromHold) {
            if (b.slots == 0) return;
            b.slots--;
            b.owe[f * b.hold.length + t] += x;
        } else {
            b.credit[t] += x;
        }
        b.need[t] = b.need[t] > x ? b.need[t] - x : 0;
        if (fromHold) { b.hold[f] -= x; _leg(b, f, t, x, MsgCodec.BUCKET_PAYOUT); return; }
        b.free[f] -= x;
        b.pull[f] += x;
    }

    /// @dev Adds this close's instructed amounts to each chain's inOf: first the amount credited directly, then each
    ///      amount owed to another chain, recording its range (end = cumulative total after adding) in owes. An entry
    ///      for the same pair whose range ends exactly here is extended instead. Unfilled need is not recorded, so the
    ///      next close picks it up. Also stores the remaining adapter withdrawable amount (freeOf).
    function _bookPulls(ValuationStorage.Product storage P, Batch memory b) internal {
        uint256 n = b.hold.length;
        for (uint256 i = 0; i < n; i++) {
            uint64 c = P.chains[i].chainId;
            P.freeOf[c] = b.free[i];
            uint256 line = P.inOf[c] + b.credit[i];
            for (uint256 j = 0; j < n; j++) {
                uint256 x = b.owe[i * n + j];
                if (x == 0) continue;
                uint64 to = P.chains[j].chainId;
                uint256 k = P.owes.length;
                while (k > 0 && !(P.owes[k - 1].end == line && P.owes[k - 1].from == c && P.owes[k - 1].to == to)) k--;
                if (k != 0) {
                    P.owes[k - 1].left += x;
                    P.owes[k - 1].end = line + x;
                } else {
                    P.owes.push(ValuationStorage.Owe(c, to, x, line + x));
                }
                line += x;
            }
            P.inOf[c] = line;
        }
    }

    /// @dev Places remaining held deposits: each chain keeps up to its target (proportional to its shortfall against
    ///      its weight of total invested assets) for its own adapters, and the excess goes to chains below target.
    function _place(ValuationStorage.Product storage P, Batch memory b, bool br) internal view {
        uint256 n = b.hold.length;
        if (!br) { for (uint256 i = 0; i < n; i++) _leg(b, i, i, b.hold[i], MsgCodec.BUCKET_ADAPTER); return; }
        uint256 h;
        uint256 inv;
        for (uint256 i = 0; i < n; i++) (h, inv) = (h + b.hold[i], inv + b.free[i]);
        if (h == 0) return;
        // Rebalance using deposits only: fill chains below their weight target of invested assets (adapter
        // withdrawable + these deposits). If weights are already balanced this equals a weight split. No other
        // transfers are made. In-flight transfers are not counted per destination, so a close before they arrive may
        // slightly overfill the receiving chain.
        uint256[] memory want = new uint256[](n);
        uint256 dsum;
        uint256 last;
        for (uint256 i = 0; i < n; i++) if (P.chains[i].weightBps > 0) last = i; // fallback recipient if no chain is below target (rounding)
        for (uint256 i = 0; i < n; i++) {
            uint256 goal = (inv + h) * P.chains[i].weightBps / BPS;
            want[i] = goal > b.free[i] ? goal - b.free[i] : 0;
            dsum += want[i];
            if (want[i] > 0) last = i;
        }
        uint256[] memory deficit = new uint256[](n);
        uint256 rest = h;
        for (uint256 i = 0; i < n; i++) {
            uint256 target = i == last ? rest : (dsum == 0 ? 0 : h * want[i] / dsum); // rounding remainder to the last chain below target
            rest -= target;
            uint256 keep = b.hold[i] < target ? b.hold[i] : target;
            _leg(b, i, i, keep, MsgCodec.BUCKET_ADAPTER);
            b.hold[i] -= keep;
            deficit[i] = target - keep;
        }
        for (uint256 f = 0; f < n; f++)
            for (uint256 t = 0; t < n && b.hold[f] > 0; t++) {
                uint256 x = b.hold[f] < deficit[t] ? b.hold[f] : deficit[t];
                if (x == 0) continue;
                (b.hold[f], deficit[t]) = (b.hold[f] - x, deficit[t] - x);
                _leg(b, f, t, x, MsgCodec.BUCKET_ADAPTER);
            }
    }

    /// @dev Adds an amount to chain f's held-deposit legs for (chain t, bucket); the same destination and bucket share one leg.
    function _leg(Batch memory b, uint256 f, uint256 t, uint256 amt, uint8 bucket) internal pure {
        if (amt == 0) return;
        uint256[] memory l = b.legs[f];
        uint256 tc = t; // chain index; replaced by chainId when sending
        for (uint256 j = 0; j < b.nl[f]; j += 3)
            if (l[j] == tc && l[j + 2] == bucket) { l[j + 1] += amt; return; }
        (l[b.nl[f]], l[b.nl[f] + 1], l[b.nl[f] + 2]) = (tc, amt, bucket);
        b.nl[f] += 3;
    }

    function _sendBatch(uint64 pid, ValuationStorage.Product storage P, Batch memory b) internal {
        bytes32 ref = bytes32(P.settlementId);
        for (uint256 i = 0; i < b.hold.length; i++) {
            uint64 c = P.chains[i].chainId;
            uint256[] memory l = b.legs[i];
            uint256 m = b.nl[i];
            uint256 out;
            for (uint256 j = 0; j < m; j += 3) { out += l[j + 1]; l[j] = P.chains[l[j]].chainId; }
            assembly { mstore(l, m) }
            if (m > 0) _sendRoute(pid, c, ref, MsgCodec.BUCKET_HOLD, l, P.bridge);
            if (b.pull[i] > 0) _sendRoute(pid, c, ref, MsgCodec.BUCKET_ADAPTER, MsgCodec.leg(c, b.pull[i], MsgCodec.BUCKET_PAYOUT), 0);
            if (m > 0 || b.pull[i] > 0) emit BatchRouted(pid, P.settlementId, c, out, b.pull[i]);
        }
    }

    function _idx(ValuationStorage.Product storage P, uint64 chainId) internal view returns (uint256) {
        for (uint256 i = 0; i < P.chains.length; i++) if (P.chains[i].chainId == chainId) return i;
        revert BadChain(chainId);
    }

    /// @dev Records tranche settlement on the pallet per vault (chain x tranche). Vaults of the same tranche share one price.
    function _recordTrancheSettlement(uint64 pid, ValuationStorage.Product storage P) internal returns (uint256 productNavPost) {
        uint8 n = P.trancheCount;
        uint8 jr = n - 1;
        uint256 m;
        for (uint256 i = 0; i < P.chains.length; i++) if (!P.adapterOnly[P.chains[i].chainId]) m++;
        IInvestmentsV2.TrancheSettle[] memory ts = new IInvestmentsV2.TrancheSettle[](m * n);
        uint256 k;
        for (uint256 i = 0; i < P.chains.length; i++) {
            if (P.adapterOnly[P.chains[i].chainId]) continue; // adapter-only chain: no tranche vaults
            uint64 c = P.chains[i].chainId;
            for (uint8 t = 0; t < n; t++) {
                ValuationStorage.Tranche storage tr = P.tr[t];
                bytes32 va = P.vaultOf[c][t];
                uint256 u = P.unitsOfVault[c][va];
                uint256 tnav = (tr.settlePrice * u) / WAD;
                productNavPost += tnav;
                ts[k++] = IInvestmentsV2.TrancheSettle(c, va, tnav, tr.settlePrice, u,
                    (t < jr && tr.units > 0) ? tr.principal * u / tr.units : 0);
            }
        }
        // Revert if the pallet rejects the record, so the round never closes out of sync with the pallet (pallet
        // writes roll back with the EVM revert). This fails the incoming delivery; recover by reprocessing the same
        // response with recoverMessage.
        _s().investments.record_settlement(pid, P.settlementId, ts, P.pendingDepositAssets, productNavPost);
    }
}
