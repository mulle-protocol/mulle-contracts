// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../MsgCodec.sol";
import { ValuationStorage } from "../hub/diamond/ValuationStorage.sol";

/// @title  RedeemLib - redeem funding decisions for the hub Valuation (approve, carry over, hold for coverage,
///         plan cross-chain moves)
/// @notice External library to keep ResponseFacet under EIP-170; this is the body of ResponseFacet._fundRedeems.
///         Event and error signatures match the declarations in ValuationBase, so they appear in the diamond ABI.
library RedeemLib {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;

    event RedeemCarried(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint64 chainId, uint256 assetsNeeded);
    event RedeemHeldForCoverage(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint256 assets);
    event PayoutMoveOrdered(uint64 indexed productId, uint256 indexed settlementId, uint64 fromChain, uint64 toChain, uint256 amount);
    event DepositCarried(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint64 chainId, uint256 assets);

    error BadChain(uint64 chainId);

    /// @dev Per-chain working arrays for fund() (grouped to avoid stack-too-deep).
    struct Work {
        uint256[] budget; // funds available for redeems on that chain; reduced by approvals and by amounts moved out
        uint256[] need;   // total payout of redeems carried over for lack of funds
        uint256[] paid;   // total payout approved this round
        uint256[] inc;    // amount arriving on that chain from moves ordered this round
        uint256 floor;    // minimum spoke-to-spoke move (CCCP or route minimum transfer amount, otherwise 0)
    }

    /// @notice Decides pending requests for this settle round. sen / jv = SR total / JR NAV at the finalized prices
    ///         (computed by the caller via _coverage).
    ///         Deposits: approved, unless the tranche price is below MIN_DEPOSIT_PX (wiped out), the minted amount would
    ///         exceed uint64, or a rated tranche is below its target; those are carried to the next settle
    ///         (ValuationStorage.depositOk).
    ///         Redeems: per chain, approved in queue order from that chain's funds; once one does not fit, all later
    ///         redeems on that chain are carried over too.
    ///         First, funds that arrived on behalf of another chain are forwarded to it (_passOn); at the end, payouts are
    ///         recorded and spare funds are sent to chains that are short (_lend).
    function fund(ValuationStorage.Product storage P, uint64 pid, uint256 sen, uint256 jv) public {
        Work memory w = _passOn(P, pid);
        uint8 jr = P.trancheCount - 1;

        // Requests stay in place; only their state is written (no copy or re-push).
        for (uint256 k = 0; k < P.pending.length; k++) {
            ValuationStorage.PendingReq storage q = P.pending[k];
            if (q.orderType == 1) {
                if (!ValuationStorage.depositOk(P.tr[q.tranche], q.tranche < jr, q.amount)) {
                    q.state = ValuationStorage.REQ_CARRIED;
                    emit DepositCarried(pid, P.settlementId, q.requestId, q.srcChain, q.amount);
                } else {
                    q.state = ValuationStorage.REQ_APPROVED;
                }
                continue;
            }
            uint256 ci = _idx(P, q.srcChain);
            uint256 assets = q.amount * P.tr[q.tranche].settlePrice / WAD;
            bool isJr = q.tranche == jr;
            if (isJr && sen > 0 && (jv > assets ? jv - assets : 0) * BPS < sen * P.minJrBps) {
                (q.state, q.carried) = (ValuationStorage.REQ_CARRIED, q.carried | ValuationStorage.HELD_BIT); // same slot; the batch ROUTE at round close does not withdraw funds for it
                emit RedeemHeldForCoverage(pid, P.settlementId, q.requestId, assets);
                continue;
            }
            if (q.carried & ValuationStorage.HELD_BIT != 0) q.carried &= ~ValuationStorage.HELD_BIT;
            if (w.need[ci] == 0 && assets <= w.budget[ci]) {
                w.budget[ci] -= assets;
                w.paid[ci] += assets;
                q.state = ValuationStorage.REQ_APPROVED;
                if (isJr) jv = jv > assets ? jv - assets : 0;
                continue;
            }
            w.need[ci] += assets;
            q.state = ValuationStorage.REQ_CARRIED;
            emit RedeemCarried(pid, P.settlementId, q.requestId, q.srcChain, assets); // funds are withdrawn by the batch ROUTE at round close
        }
        for (uint256 i = 0; i < w.paid.length; i++) if (w.paid[i] != 0) P.outOf[P.chains[i].chainId] += w.paid[i];
        _lend(P, pid, w);
    }

    /// @dev Raises chain c's cumulative ordered-in amount (inOf) to the cumulative arrived amount reported by the spoke
    ///      (reported funds + cumulative out) and returns the arrived amount. If arrived is larger, there are funds not in
    ///      the ledger (e.g. leftover slack); they are counted as that chain's funds.
    ///      Reported funds must already exclude all payouts and moves ordered in earlier rounds, so this is called only at
    ///      price finalization (before this round's payouts and moves are recorded) and at NAV round close.
    function _sync(ValuationStorage.Product storage P, uint64 c) private returns (uint256 landed) {
        uint256 avail = P.payoutAvailOf[c];
        if (avail > type(uint128).max) avail = type(uint128).max; // an absurd report must not overflow the totals and block later closes
        landed = avail + P.outOf[c];
        if (P.inOf[c] < landed) P.inOf[c] = landed;
    }

    /// @dev First step of price finalization. Each chain's reported funds become its budget; from funds withdrawn on behalf
    ///      of another chain (owes), the part that has arrived is deducted and sent to the target chain. An owe covers the
    ///      range [end - left, end) of the source chain's cumulative ordered-in amount; the part of that range reached by the
    ///      chain's cumulative arrived amount has arrived (the chain's own share and owes fill in the order they were
    ///      ordered). Forwarding happens even if the sending chain has carried-over redeems.
    ///      Moves smaller than the minimum transfer amount are not ordered, because the spoke would keep them on the source
    ///      chain. If the arrived part is smaller, it waits for more (and is not used for that chain's redeems); a remainder
    ///      below the minimum is never left behind (at least the minimum is kept back). If a pair's whole owe is below the
    ///      minimum (e.g. the route minimum was raised), it can never be sent and is dropped: the funds become the source
    ///      chain's, leave the target chain's ledger, and the next close provisions them again.
    function _passOn(ValuationStorage.Product storage P, uint64 pid) private returns (Work memory w) {
        uint256 n = P.chains.length;
        (w.budget, w.need, w.paid, w.inc) = (new uint256[](n), new uint256[](n), new uint256[](n), new uint256[](n));
        uint256[] memory landed = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            uint64 c = P.chains[i].chainId;
            (w.budget[i], landed[i]) = (P.payoutAvailOf[c], _sync(P, c));
        }
        if (P.bridge == MsgCodec.BRIDGE_NONE) return w; // no bridge means no owes (setBridge clears them)
        w.floor = minMove(P);
        ValuationStorage.Owe[] memory os = P.owes;
        if (os.length == 0) return w;

        // 1) Arrived amount per owe, limited to that chain's funds (so it cannot go negative if a report decreases).
        uint256[] memory ready = new uint256[](os.length);
        uint256[] memory pair = new uint256[](os.length); // source chain index * n + target chain index
        uint256[] memory rdy = new uint256[](n * n);      // arrived total per pair; step 2 overwrites it with the amount sent now
        uint256[] memory left = new uint256[](n * n);     // remaining owed total per pair
        for (uint256 k = 0; k < os.length; k++) {
            uint256 f = _idx(P, os[k].from);
            pair[k] = f * n + _idx(P, os[k].to);
            uint256 start = os[k].end - os[k].left;
            uint256 r = landed[f] > start ? landed[f] - start : 0;
            if (r > os[k].left) r = os[k].left;
            if (r > w.budget[f]) r = w.budget[f];
            w.budget[f] -= r;
            ready[k] = r;
            rdy[pair[k]] += r;
            left[pair[k]] += os[k].left;
        }
        _send(P, pid, w, rdy, left);
        // 3) Reduce owes by the amount sent, from the front of each range; remove fully sent or dropped owes. Only changed
        //    entries are written. Removal swaps in the last entry (list order has no meaning; each entry stores its own
        //    range). Iterating backwards avoids revisiting a swapped-in entry.
        for (uint256 k = os.length; k > 0; ) {
            k--;
            uint256 x = pair[k];
            if (rdy[x] != DROP) {
                uint256 take = ready[k] < rdy[x] ? ready[k] : rdy[x];
                if (take == 0) continue;
                rdy[x] -= take;
                if (take != os[k].left) { P.owes[k].left = os[k].left - take; continue; }
            }
            uint256 last = P.owes.length - 1;
            if (k != last) P.owes[k] = P.owes[last];
            P.owes.pop();
        }
    }

    /// @dev Amount to record in chain ct's funds ledger. On BRIDGE_ROUTED moves the bridge may deduct a fee. Recording the
    ///      ordered amount would make the ledger exceed actual arrivals, the gap would accumulate per move, and once it
    ///      exceeded the slack that chain's redeems would be carried over without funds (the close would treat them as
    ///      already provisioned). So the owner-set fee limit for that chain (routedFeeBpsOf, >= the spoke route's
    ///      maxFeeBps) is deducted. The spoke rejects arrivals cut by more than that limit, so the actual arrival is always
    ///      at least this value; if more arrives, _sync raises the ledger to it. Any shortfall is provisioned at the next close.
    function _net(ValuationStorage.Product storage P, uint64 ct, uint256 amt) private view returns (uint256) {
        if (P.bridge != MsgCodec.BRIDGE_ROUTED) return amt;
        return amt - amt * ValuationStorage.layout().routedFeeBpsOf[ct] / BPS;
    }

    uint256 private constant DROP = type(uint256).max; // marks the pair's owes for removal

    /// @dev 2) Decides the amount to send now per pair and orders the move. rdy: on entry, arrived total per pair; on exit, amount sent per pair (or DROP).
    function _send(ValuationStorage.Product storage P, uint64 pid, Work memory w, uint256[] memory rdy, uint256[] memory left) private {
        uint256 n = w.budget.length;
        for (uint256 x = 0; x < n * n; x++) {
            if (left[x] == 0) continue;
            uint256 amt = rdy[x];
            if (left[x] < w.floor) { w.budget[x / n] += amt; rdy[x] = DROP; continue; }
            if (amt != left[x] && left[x] - amt < w.floor) amt = left[x] < 2 * w.floor ? 0 : left[x] - w.floor;
            if (amt < w.floor) amt = 0;
            rdy[x] = amt;
            if (amt == 0) continue;
            (uint64 cf, uint64 ct) = (P.chains[x / n].chainId, P.chains[x % n].chainId);
            P.outOf[cf] += amt;
            uint256 net = _net(P, ct, amt);
            P.inOf[ct] += net; // lands on the target chain in the order ordered now
            w.inc[x % n] += net;
            _move(P, pid, cf, ct, amt);
        }
    }

    /// @dev Last step of price finalization (only when a bridge is set). Chains still short after approvals receive spare
    ///      funds from a chain with no carried-over redeems (shortfall + slack). A move is made only if one chain's spare
    ///      funds cover the whole shortfall; a partial move would not get the target's redeems approved and would only cost
    ///      bridging fees. Otherwise the shortfall is withdrawn from adapters by the batch ROUTE at round close.
    ///      Amounts below the minimum transfer are raised to the minimum (the excess stays in the target chain's funds);
    ///      if the sending chain does not have that much, it is skipped.
    ///      The amount is recorded in the sender's cumulative out and the target's cumulative ordered-in, moving the
    ///      funds ledger from sender to target.
    function _lend(ValuationStorage.Product storage P, uint64 pid, Work memory w) private {
        if (P.bridge == MsgCodec.BRIDGE_NONE) return;
        uint256 n = w.budget.length;
        for (uint256 t = 0; t < n; t++) {
            uint256 got = w.budget[t] + w.inc[t];
            uint256 short = w.need[t] > got ? MsgCodec.withSlack(w.need[t] - got) : 0;
            if (short == 0) continue;
            uint256 amt = short < w.floor ? w.floor : short;
            for (uint256 f = 0; f < n; f++) {
                if (f == t || w.need[f] > 0 || w.budget[f] < amt) continue;
                w.budget[f] -= amt;
                (uint64 cf, uint64 ct) = (P.chains[f].chainId, P.chains[t].chainId);
                P.outOf[cf] += amt;
                P.inOf[ct] += _net(P, ct, amt);
                _move(P, pid, cf, ct, amt);
                break;
            }
        }
    }

    function _move(ValuationStorage.Product storage P, uint64 pid, uint64 from, uint64 to, uint256 amt) private {
        P.moves.push(from);
        P.moves.push(to);
        P.moves.push(amt);
        emit PayoutMoveOrdered(pid, P.settlementId, from, to, amt);
    }

    /// @notice Minimum spoke-to-spoke move. CCCP does not send below the route's minimum transfer amount (largest among
    ///         the product's chains); otherwise 0. Reads the hub Orchestrator route config; if a spoke's minimum is larger,
    ///         the spoke keeps the move on the source chain, so the settings must match.
    ///         BRIDGE_ROUTED uses the owner-set per-chain value (routedMinOf) the same way; it must equal the spoke route's minAmount.
    function minMove(ValuationStorage.Product storage P) public view returns (uint256 m) {
        bool routed = P.bridge == MsgCodec.BRIDGE_ROUTED;
        if (P.bridge != MsgCodec.BRIDGE_CCCP && !routed) return 0;
        ValuationStorage.Layout storage L = ValuationStorage.layout();
        for (uint256 i = 0; i < P.chains.length; i++) {
            uint64 c = P.chains[i].chainId;
            uint256 x = routed ? L.routedMinOf[c] : L.orchestrator.routeOf(c).minAmount;
            if (x > m) m = x;
        }
    }

    /// @notice Chain c's redeem funds ledger: amount provisioned for redeems on that chain and not yet used by approvals.
    ///         It is in that chain's funds, in transit to it, or withdrawn from another chain's adapter and owed to it.
    ///         = cumulative ordered-in - cumulative out - (owed from c to other chains) + (owed from other chains to c).
    ///         Internal, so it is inlined into the caller (no linking).
    function provOf(ValuationStorage.Product storage P, uint64 c) internal view returns (uint256) {
        (uint256 a, uint256 b) = (P.inOf[c], P.outOf[c]);
        for (uint256 k = 0; k < P.owes.length; k++) {
            ValuationStorage.Owe storage o = P.owes[k];
            if (o.from == c) b += o.left;
            if (o.to == c) a += o.left;
        }
        return a > b ? a - b : 0;
    }

    /// @notice Total withdrawn from `from`'s adapters for redeems on `to` and not yet forwarded to `to`.
    function oweOf(ValuationStorage.Product storage P, uint64 from, uint64 to) internal view returns (uint256 x) {
        for (uint256 k = 0; k < P.owes.length; k++) if (P.owes[k].from == from && P.owes[k].to == to) x += P.owes[k].left;
    }

    /// @notice Redeem funds the round close must newly provision per chain = total needed for that chain's pending redeems
    ///         (excluding those held for coverage) - that chain's funds ledger (provOf).
    ///         No per-request record is kept: funds are not earmarked, so whichever redeem is approved first uses them, and a
    ///         per-request record would diverge from actual funds (a redeem whose funds were used by another would be
    ///         treated as already withdrawn and carried over forever).
    ///         Needed = last finalized price value + slack. Spare funds on other chains are not subtracted; each chain is
    ///         measured only by its own ledger.
    ///         If the ledger covers the need without slack (at the last finalized price), nothing new is provisioned. Slack
    ///         exists so small price moves do not trigger another withdrawal; topping up the slack every close would cause
    ///         tiny withdrawals every round while the price rises.
    ///         On a NAV round close there were no approvals at price finalization, so the cumulative ordered-in is raised to
    ///         the reported arrived amount here (settle rounds do this at price finalization).
    function needs(ValuationStorage.Product storage P) public returns (uint256[] memory need) {
        uint256 n = P.chains.length;
        need = new uint256[](n);
        uint256[] memory raw = new uint256[](n); // need without slack
        for (uint256 k = 0; k < P.pending.length; k++) {
            ValuationStorage.PendingReq storage r = P.pending[k];
            if (r.orderType != 0 || r.carried & ValuationStorage.HELD_BIT != 0) continue;
            uint256 i = _idx(P, r.srcChain);
            uint256 a = r.amount * P.tr[r.tranche].lastPrice / WAD;
            raw[i] += a;
            need[i] += MsgCodec.withSlack(a);
        }
        for (uint256 i = 0; i < n; i++) {
            uint64 c = P.chains[i].chainId;
            if (!P.settleRound) _sync(P, c);
            uint256 p = provOf(P, c);
            need[i] = raw[i] > p ? need[i] - p : 0;
        }
    }

    function _idx(ValuationStorage.Product storage P, uint64 chainId) private view returns (uint256) {
        for (uint256 i = 0; i < P.chains.length; i++) if (P.chains[i].chainId == chainId) return i;
        revert BadChain(chainId);
    }
}
