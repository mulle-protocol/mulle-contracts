// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../../MsgCodec.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { ValuationBase } from "../ValuationBase.sol";

/// @title  CollectFacet
/// @notice Starts, re-sends and aborts the collection phase. Two round types: tryUpdateNAV is NAV-only (prices and
///         records; pending requests stay), trySettle also approves, sends FINALIZE and moves funds.
///         Only registered keepers start rounds and re-send. A NAV round can start only navGap (default 1 hour) after
///         the last close, so NAV rounds cannot keep pre-empting settles. The curator may restart or abort the
///         current round from 1 hour after collection start; the guardian and owner may abort without limits.
///         One COLLECT per chain (at most 10 tranches fits one chunk), since each chain has its own sync point.
contract CollectFacet is ValuationBase {
    uint64 internal constant RESTART_DELAY = 1 hours; // min time before a curator abort/restart, so rounds cannot be cut immediately to block exits
    uint8 internal constant MAX_STOPS = 2;            // max curator aborts/restarts per round, so the fee period cannot be extended

    function tryUpdateNAV(uint64 pid) external onlyKeeper nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        _navGapPassed(P);
        _start(pid, P, false);
    }
    function trySettle(uint64 pid) external onlyKeeper nonReentrant { _start(pid, _p(pid), true); }

    function _start(uint64 pid, ValuationStorage.Product storage P, bool settle) internal {
        _live(P);
        if (!P.active) revert NotActive(pid);
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        P.settleRound = settle;
        _startCollect(pid, P);
    }

    /// @notice Restarts collection for the current round with the same sid (curator). Allowed from RESTART_DELAY after
    ///         start, at most MAX_STOPS times per round (rounds held by a pause or with stale reports are not counted).
    ///         Opening a round from idle is only possible via the keeper/owner trySettle and tryUpdateNAV, so the
    ///         curator cannot choose settlement times or generate messages freely.
    ///         A new attempt number makes spokes discard old snapshots and re-evaluate, and the hub discard old responses.
    function forceUpdateNAV(uint64 pid) external onlyCurator(pid) nonReentrant {
        ValuationStorage.Product storage P = _s().products[pid];
        _live(P);
        if (!P.active) revert NotActive(pid);
        if (P.phase != ValuationStorage.PHASE_COLLECTING) revert WrongPhase(P.phase, ValuationStorage.PHASE_COLLECTING);
        _restartAllowed(P);
        // Not counted toward MAX_STOPS: a round with all responses in but no prices because it completed while paused
        // (only the guardian or owner can pause), since its reports may be outdated; and a round with stale reports,
        // which can only be collected again.
        if (!_stale(P) && (P.navHold || P.respDoneCount != P.collectChains.length)) _countStop(P);
        P.phase = ValuationStorage.PHASE_IDLE;
        _startCollect(pid, P);
    }

    /// @notice Discards the collecting round and returns to idle. Curator: from RESTART_DELAY after start, at most
    ///         MAX_STOPS times per round (stale rounds not counted). Guardian and owner: no limits, for when the curator
    ///         has used its quota or is unresponsive.
    function abortCollect(uint64 pid) external {
        ValuationStorage.Product storage P = _p(pid);
        bool admin = _guardianOrOwner();
        if (!admin && msg.sender != P.curator) revert NotCurator();
        if (P.phase != ValuationStorage.PHASE_COLLECTING) revert NotCollecting();
        if (!admin) {
            _restartAllowed(P);
            if (!_stale(P)) _countStop(P);
        }
        P.phase = ValuationStorage.PHASE_IDLE;
        P.navHold = false; // also discards a breaker-held round
        delete P.navValsBuf;
        emit CollectAborted(pid, P.settlementId + 1);
    }

    /// @dev Moves redeems queued less than redeemLead ago from this settle to the end of the next-round queue (order
    ///      preserved). Runs before SettleStarted declares the round, so nothing is removed after declaration.
    ///      Deposits (redeemQueuedAt 0) are unaffected.
    function _deferYoungRedeems(uint64 pid, ValuationStorage.Product storage P) internal {
        uint256 k;
        uint256 n = P.pending.length;
        for (uint256 i = 0; i < n; i++) {
            ValuationStorage.PendingReq memory r = P.pending[i];
            uint64 at = P.redeemQueuedAt[r.requestId];
            if (at != 0 && block.timestamp < uint256(at) + P.redeemLead) {
                P.pendingNext.push(r);
                emit RedeemDeferred(pid, P.settlementId + 1, r.requestId, r.srcChain);
                continue;
            }
            if (k != i) P.pending[k] = r;
            k++;
        }
        while (P.pending.length > k) P.pending.pop();
    }

    function _navGapPassed(ValuationStorage.Product storage P) internal view {
        uint32 gap = _s().navGap;
        uint64 at = P.lastCloseAt + (gap == 0 ? 1 hours : gap);
        if (block.timestamp < at) revert TooEarly(at);
    }

    function _countStop(ValuationStorage.Product storage P) internal {
        uint256 sid = P.settlementId + 1;
        if (++P.stopsOf[sid] > MAX_STOPS) revert TooManyStops(sid);
    }

    function _restartAllowed(ValuationStorage.Product storage P) internal view {
        uint64 at = P.collectStartedAt + RESTART_DELAY;
        if (block.timestamp < at) revert TooEarly(at);
    }

    function _startCollect(uint64 pid, ValuationStorage.Product storage P) internal {
        if (P.settleRound && P.redeemLead != 0) _deferYoungRedeems(pid, P);
        uint64[] memory spokes = _spokeIds(P);
        if (spokes.length == 0) revert NoSpokes();
        delete P.collectChains;
        for (uint256 i = 0; i < spokes.length; i++) {
            P.collectChains.push(spokes[i]);
            delete P.resp[spokes[i]];
            P.navOf[spokes[i]] = 0;
        }
        P.respDoneCount = 0;
        P.navHold = false; // the hold applied to the previous attempt's responses, which are cleared
        delete P.navValsBuf;
        P.collectAttempt++;
        P.collectStartedAt = uint64(block.timestamp);

        for (uint256 i = 0; i < spokes.length; i++) _sendTo(pid, spokes[i], 0, _collectMsg(pid, P, spokes[i]));

        P.phase = ValuationStorage.PHASE_COLLECTING;
        uint64[] memory fin = P.settleRound ? _finalizeTargets(P) : new uint64[](0);
        P.finDeclared[P.settlementId + 1] = fin; // _planFinalize uses this list; every declared leg is closed, with an empty chunk if needed
        emit SettleStarted(pid, P.settlementId + 1, P.settleRound, spokes, fin);
    }

    /// @notice Re-sends COLLECT during collection (keeper), with the same attempt number.
    function retryCollect(uint64 pid, uint64 chainId) external onlyKeeper nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        if (P.phase != ValuationStorage.PHASE_COLLECTING) revert NotCollecting();
        bool ok;
        for (uint256 i = 0; i < P.collectChains.length; i++) if (P.collectChains[i] == chainId) { ok = true; break; }
        if (!ok) revert BadChain(chainId);
        _sendTo(pid, chainId, 0, _collectMsg(pid, P, chainId));
    }

    /// @notice Re-sends a sent ROUTE (keeper), for when a lost delivery blocks the spoke from responding.
    ///         `message` must be the exact bytes from the original RouteSent event (hash checked). The spoke applies
    ///         each sequence number once, so a late original is not applied twice.
    function retryRoute(uint64 pid, uint64 chainId, uint256 seq, bytes calldata message) external onlyKeeper nonReentrant {
        bytes32 h = _p(pid).routeHashOf[chainId][seq];
        if (h == bytes32(0) || h != keccak256(message)) revert UnknownRoute(chainId, seq);
        _sendTo(pid, chainId, 0, message);
        emit RouteRetried(pid, chainId, seq);
    }

    /// @dev COLLECT with deposit limits: flag = JR loss halt, aux = per-chain rated deposit limit
    ///      (JR NAV / buffer - SR NAV, including queued deposits). The limit is split evenly across vault chains, so it
    ///      cannot be exceeded, but capacity unused on one chain is not available to another.
    ///      data = this chain's sync point (ROUTE count, last FINALIZE round and chunk count); requestId = attempt number.
    function _collectMsg(uint64 pid, ValuationStorage.Product storage P, uint64 chainId) internal view returns (bytes memory m) {
        uint256 cap = type(uint256).max;
        if (P.trancheCount > 1 && P.srBufferBps > 0) {
            (uint256 sen, uint256 jv) = _coverage(P, false);
            uint256 lim = jv * BPS / P.srBufferBps;
            uint256 nv;
            for (uint256 i = 0; i < P.chains.length; i++) if (!P.adapterOnly[P.chains[i].chainId]) nv++;
            cap = lim > sen ? (lim - sen) / nv : 0;
        }
        ValuationStorage.SpokeSync storage g = P.syncOf[chainId];
        m = MsgCodec.encodeCollectNav(pid, P.settlementId + 1, _lastPrices(pid, P), P.depositsHalted, cap, P.collectAttempt,
            MsgCodec.CollectGate(g.routes, g.finSid, g.finChunks));
    }

    function _lastPrices(uint64 pid, ValuationStorage.Product storage P) internal view returns (uint256[] memory lp) {
        lp = new uint256[](P.trancheCount);
        for (uint8 t = 0; t < lp.length; t++) lp[t] = lastPriceOf(pid, t);
    }
}
