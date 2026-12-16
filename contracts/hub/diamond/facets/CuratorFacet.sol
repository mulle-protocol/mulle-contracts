// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../../MsgCodec.sol";
import { ITrancheSystemU } from "../../../interfaces/ITrancheSystemU.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { PalletSync } from "../PalletSync.sol";
import { LibDiamond } from "../../../diamond/libraries/LibDiamond.sol";
import { Addr32 } from "../../../libraries/Addr32.sol";

/// @title  CuratorFacet
/// @notice Curator product operations and timelock. Yield adapters are chosen freely by the curator; the protocol
///         does not validate them. Changes that may harm investors are timelocked instead: the curator passes the
///         exact calldata to queueChange, and the same call succeeds after queue time + effective timelock (the larger
///         of the product timelock and the protocol minTimelock, re-evaluated at execution) and within GRACE.
///         The curator sets the product timelock but cannot go below minTimelock.
///         Immediate: fee decreases, fee recipient changes, raising the SR deposit buffer, raising the timelock.
///         Timelocked: adapter list changes, chain weight increases, rated APR changes, fee increases, JR minimum ratio
///         and loss halt price changes, lowering the SR deposit buffer, FINALIZE chunk size changes, curator
///         transfer, lowering the timelock.
///         The investor whitelist is managed by ProductManager (the pallet ProductAdmin). A revoked investor cannot
///         redeem either: the share transfer hook rejects transfers by revoked holders, including redeem requests.
contract CuratorFacet is PalletSync {
    uint8 internal constant ACTION_UPDATE = 2; // pallet CrudAction
    uint64 internal constant GRACE = 7 days;   // execution window after the timelock; afterwards the change must be queued again
    /// @dev Max FINALIZE chunk size. A chunk is processed in one spoke tx (about 30k gas and 96 bytes per item; a 20KB
    ///      CCCP body holds about 200 items) and one hub continueFinalize chunk (30 items is about 4.2M gas). Round
    ///      close is split across calls (CLOSE_BUDGET), so it does not limit the chunk size or the chain count. The
    ///      chunk count cap per chain is ValuationStorage.MAX_CHUNKS (MAX_SVM_CHUNKS on Solana).
    uint16 internal constant MAX_CHUNK = 30;    // max FINALIZE chunk size

    // ── Timelock ──
    function queueChange(uint64 pid, bytes calldata call) external onlyCurator(pid) returns (bytes32 id) {
        ValuationStorage.Product storage P = _s().products[pid];
        id = keccak256(abi.encode(pid, call));
        P.queued[id] = uint64(block.timestamp);
        emit ChangeQueued(pid, id, uint64(block.timestamp) + _delay(P), call);
    }

    function cancelChange(uint64 pid, bytes32 id) external onlyCurator(pid) {
        if (_s().products[pid].queued[id] == 0) revert NotQueued(id);
        delete _s().products[pid].queued[id];
        emit ChangeCancelled(pid, id);
    }

    /// @dev Effective timelock: max(product timelock, protocol minTimelock).
    function _delay(ValuationStorage.Product storage P) internal view returns (uint32 d) {
        d = _s().minTimelock;
        if (P.timelock > d) d = P.timelock;
    }

    /// @dev For a risky change, requires the current call (msg.data) to be queued and within
    ///      [queue time + effective timelock, + GRACE), then consumes it. No wait if the effective timelock is 0.
    ///      Uses the timelock in force now, so raising it after queueing extends the wait.
    function _gate(uint64 pid, bool risky) internal {
        ValuationStorage.Product storage P = _s().products[pid];
        uint32 d = _delay(P);
        if (!risky || d == 0) return;
        bytes32 id = keccak256(abi.encode(pid, msg.data));
        uint64 at = P.queued[id];
        if (at == 0) revert NotQueued(id);
        uint64 eta = at + d;
        if (block.timestamp < eta) revert TooEarly(eta);
        if (block.timestamp >= eta + GRACE) revert Expired(eta + GRACE);
        delete P.queued[id];
        emit ChangeExecuted(pid, id);
    }

    function setTimelock(uint64 pid, uint32 secs) external onlyCurator(pid) {
        if (secs < _s().minTimelock) revert TimelockTooShort(_s().minTimelock);
        _gate(pid, secs < _s().products[pid].timelock);
        _s().products[pid].timelock = secs;
        emit TimelockSet(pid, secs);
    }

    // ── Allocation ──
    /// @notice Replaces a chain's yield adapters and weights (sum = 10_000, non-empty, no duplicates). Always
    ///         timelocked: with a fixed sum, any change raises some weight, and a call that raises nothing only resends
    ///         the same list; allowing that immediately would let the curator generate unlimited ALLOCATION_SYNC
    ///         messages paid from the shared FeeSponsorHook.
    function setChainAdapters(uint64 pid, uint64 chainId, bytes32[] calldata adapters, uint16[] calldata weights)
        external onlyCurator(pid) nonReentrant
    {
        ValuationStorage.ChainCfg storage cc = _chain(pid, chainId);
        if (_s().products[pid].phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling(); // valuation set must not change during a round
        if (adapters.length == 0 || adapters.length != weights.length) revert BadWeights();
        uint256 sum;
        // Adapters on EVM chains must be 20-byte addresses (same check as createProduct); otherwise the spoke rejects
        // ALLOCATION_SYNC and only the hub and pallet lists change.
        bool evm = _s().spokeChains[chainId].vm != ValuationStorage.VM_SVM;
        for (uint256 i = 0; i < weights.length; i++) { sum += weights[i]; if (evm) Addr32.toEvm(adapters[i]); }
        if (sum != BPS) revert BadWeights();
        _noDuplicates(adapters);
        _gate(pid, true);
        cc.adapters = adapters;
        cc.adapterWeights = weights;
        _sync(pid, cc);
        _s().trancheSystem.set_multichain_adapters(pid, _palletAdapters(pid));
    }

    /// @notice Replaces chain weights (in product chain order, sum = 10_000). Timelocked if any weight increases. Applied
    ///         from the next batched ROUTE at close; no spoke message is sent and per-chain adapter weights are unchanged.
    function setChainWeights(uint64 pid, uint16[] calldata weights) external onlyCurator(pid) nonReentrant {
        ValuationStorage.Product storage P = _s().products[pid];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling(); // one round's approval records must use a single set of weights
        if (!P.active) revert NotActive(pid); // not while a chain add is pending: cancelling it after giving it weight would break the sum
        if (weights.length != P.chains.length) revert BadWeights();
        uint256 sum;
        bool up;
        for (uint256 i = 0; i < weights.length; i++) { sum += weights[i]; if (weights[i] > P.chains[i].weightBps) up = true; }
        if (sum != BPS) revert BadWeights();
        _gate(pid, up);
        for (uint256 i = 0; i < weights.length; i++) P.chains[i].weightBps = weights[i];
        _s().trancheSystem.set_multichain_adapters(pid, _palletAdapters(pid));
        emit ChainWeightsSet(pid, weights);
    }

    /// @notice Changes the cross-spoke bridge (always timelocked, only between settlements). In-flight transfers are
    ///         credited to the destination chain regardless of method, so cumulative totals still reconcile. Held
    ///         deposits are placed by the batched ROUTE using the method in force at close (with NONE, all stay on the
    ///         source chain). Switching to NONE requires no redeems in progress, since amounts owed from other chains
    ///         could no longer be transferred and deferred redeems would never be paid.
    function setBridge(uint64 pid, uint8 bridge) external onlyCurator(pid) nonReentrant {
        ValuationStorage.Product storage P = _s().products[pid];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        _checkBridge(P, bridge);
        // The spoke product asset (CCCP token vs base asset) is fixed at deployment; switching across would make ROUTE
        // revert with BridgeUnsupported and halt settlement.
        if ((bridge == MsgCodec.BRIDGE_CCCP) != (P.bridge == MsgCodec.BRIDGE_CCCP)) revert BridgeUnsupported(0, bridge);
        if (bridge == MsgCodec.BRIDGE_NONE && P.bridge != MsgCodec.BRIDGE_NONE && _redeemsInFlight(P)) revert RedeemsInFlight();
        _gate(pid, true);
        if (bridge == MsgCodec.BRIDGE_NONE) _clearProv(P, false); // no cross-chain owes without a bridge (only reachable with no redeems in progress)
        P.bridge = bridge;
        emit BridgeSet(pid, bridge);
    }

    /// @notice Resets payout funding records (inOf, outOf, owes) to 0. Curator, guardian or owner; only between
    ///         settlements. Records grow by instructed amounts, so if less actually arrived on the spoke (an async
    ///         withdrawal returning less than estimated, CCCP fees, owner skipRoute), recorded funds exceed real funds.
    ///         If the gap exceeds the margin, redeems keep being deferred (RedeemCarried every round) while closes
    ///         order no new withdrawals. After a reset, the next finalization and close rebuild the records from spoke
    ///         reports and withdraw any shortfall. Withdrawals already in transit may be ordered again; the surplus is
    ///         used for later redeems (no value transfer).
    function resetProvision(uint64 pid) external {
        ValuationStorage.Product storage P = _p(pid);
        if (msg.sender != P.curator && msg.sender != _s().guardian && msg.sender != LibDiamond.contractOwner()) revert NotCurator();
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        _clearProv(P, true);
        emit ProvisionReset(pid, msg.sender);
    }

    function _redeemsInFlight(ValuationStorage.Product storage P) internal view returns (bool) {
        if (P.openRedeems > 0 || P.carried.length > 0) return true;
        for (uint256 i = 0; i < P.pending.length; i++) if (P.pending[i].orderType == 0) return true;
        return false;
    }

    // ── Product terms ──
    /// @notice Changes a rated tranche's target annual rate (timelocked, max MAX_APR) and updates the pallet tranches.
    ///         Accrual up to now uses the old rate; the new rate applies only from now.
    function setTrancheApr(uint64 pid, uint8 t, uint256 apr) external onlyCurator(pid) nonReentrant {
        ValuationStorage.Product storage P = _s().products[pid];
        if (t + 1 >= P.trancheCount) revert BadTranche(); // JR (last) is residual and has no target
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling(); // a change between COLLECT and RESPONSE would apply retroactively to the whole round
        if (apr > ValuationStorage.MAX_APR) revert BadFee();
        _gate(pid, apr != P.tr[t].apr);
        if (apr != P.tr[t].apr) _accrueTargets(P); // a no-op call must not split the accrual period
        P.tr[t].apr = apr;
        ITrancheSystemU.TrancheInput[] memory all = _palletTranches(pid);
        for (uint256 i = 0; i < all.length; i++)
            if (all[i].priority == t) _s().trancheSystem.set_tranche(pid, ACTION_UPDATE, all[i]);
        emit TrancheAprSet(pid, t, apr);
    }

    /// @notice Curator fees (annual management and performance, bps). Increases are timelocked; decreases and recipient
    ///         changes are immediate. If the owner locked the recipient (setFeeRecipientLocked), only rates can change.
    function setFees(uint64 pid, uint16 mgmtFeeBps, uint16 perfFeeBps, address recipient) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (mgmtFeeBps > BPS || perfFeeBps > BPS) revert BadFee();
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        _gate(pid, mgmtFeeBps > P.mgmtFeeBps || perfFeeBps > P.perfFeeBps);
        _requireFeeRecipient32(P, mgmtFeeBps | perfFeeBps);
        _rollMgmt(P); // accrue at the old rate up to now. The perf fee high-water mark tracks every settle, so earlier gains are not charged at a new rate
        if (P.feeRecipientLocked && recipient != P.feeRecipient) revert FeeRecipientLocked();
        (P.mgmtFeeBps, P.perfFeeBps, P.feeRecipient) = (mgmtFeeBps, perfFeeBps, recipient);
        emit FeesSet(pid, mgmtFeeBps, perfFeeBps, recipient);
    }

    /// @notice 32-byte fee share recipient for products whose fee chain is SVM (EVM fee chains use setFees' recipient).
    ///         Cannot be set to 0 while fees are on or uncharged management fees remain. Immediate.
    function setFeeRecipient32(uint64 pid, bytes32 to) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        if (P.feeRecipientLocked) revert FeeRecipientLocked();
        P.feeRecipient32 = to;
        _requireFeeRecipient32(P, _hasFees(P) || _mgmtAccrued(P) ? 1 : 0); // accrued fees are still minted after rates drop to 0
        emit FeeRecipient32Set(pid, to);
    }

    /// @dev On an SVM fee chain, fees (on != 0) require feeRecipient32; the EVM address fallback is not a valid account there.
    function _requireFeeRecipient32(ValuationStorage.Product storage P, uint256 on) internal view {
        if (on == 0 || P.feeRecipient32 != 0) return;
        (bool svm, uint64 c) = _svmFeeChain(P);
        if (svm) revert FeeRecipientRequired(c);
    }

    /// @notice Rated tranche fees (annual management and performance, bps), paid by minting that tranche's shares so
    ///         only that tranche is diluted. Uses the setFees recipient. Increases are timelocked, decreases immediate.
    ///         JR (last tranche) uses setFees.
    function setRatedFees(uint64 pid, uint8 t, uint16 mgmtFeeBps, uint16 perfFeeBps) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (t + 1 >= P.trancheCount) revert BadTranche();
        if (mgmtFeeBps > BPS || perfFeeBps > BPS) revert BadFee();
        ValuationStorage.Tranche storage R = P.tr[t];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        _gate(pid, mgmtFeeBps > R.mgmtFeeBps || perfFeeBps > R.perfFeeBps);
        _requireFeeRecipient32(P, mgmtFeeBps | perfFeeBps);
        _rollMgmt(P);
        (R.mgmtFeeBps, R.perfFeeBps) = (mgmtFeeBps, perfFeeBps);
        emit RatedFeesSet(pid, t, mgmtFeeBps, perfFeeBps);
    }

    /// @notice Coverage and loss halt: min JR/SR ratio (defers JR redeems), SR deposit buffer (limits rated deposits),
    ///         JR loss halt price. Changes to the min ratio or halt price are always timelocked (lowering weakens SR
    ///         protection, raising immediately blocks JR exits or deposits); lowering the SR buffer is timelocked.
    ///         0 disables a check.
    function setRiskParams(uint64 pid, uint16 minJrBps, uint16 srBufferBps, uint256 shortfallPx) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (minJrBps > BPS || shortfallPx > WAD) revert BadFee();
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        _gate(pid, minJrBps != P.minJrBps || shortfallPx != P.shortfallPx || srBufferBps < P.srBufferBps);
        (P.minJrBps, P.srBufferBps, P.shortfallPx) = (minJrBps, srBufferBps, shortfallPx);
        emit RiskParamsSet(pid, minJrBps, srBufferBps, shortfallPx);
    }

    /// @notice Clears the JR loss halt (curator, guardian or owner). The last settled JR price must be above
    ///         shortfallPx (otherwise it would trip again at the next finalization). Spokes accept deposits from the
    ///         next COLLECT.
    function resumeDeposits(uint64 pid) external {
        ValuationStorage.Product storage P = _p(pid);
        if (msg.sender != P.curator && msg.sender != _s().guardian && msg.sender != LibDiamond.contractOwner()) revert NotCurator();
        if (!P.depositsHalted) revert NotHalted();
        uint256 px = lastPriceOf(pid, P.trancheCount - 1);
        if (px <= P.shortfallPx) revert StillShortfall(px);
        P.depositsHalted = false;
        emit DepositsResumed(pid, msg.sender);
    }

    /// @notice Seconds a redeem must wait after its request before a settle round includes it (0 = off). Increases delay
    ///         exits and are timelocked; decreases are immediate.
    function setRedeemLead(uint64 pid, uint32 secs) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling(); // must not change queue decisions of a round in progress
        _gate(pid, secs > P.redeemLead);
        P.redeemLead = secs;
        emit RedeemLeadSet(pid, secs);
    }

    /// @notice NAV breaker limit (bps): price finalization stops if NAV moves more than this from the last settled
    ///         value. 0 = protocol default. Cannot exceed the protocol maximum. Loosening (raising or disabling) is
    ///         timelocked; tightening is immediate but not below MIN_NAV_MOVE_BPS, so rounds cannot be halted on purpose.
    function setMaxNavMove(uint64 pid, uint16 bps) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling(); // cannot tighten mid-round to force a halt
        if (bps != 0 && bps < ValuationStorage.MIN_NAV_MOVE_BPS) revert BadBps(bps);
        uint16 ceil = _s().navBreakerCeilBps;
        if (ceil != 0 && (bps == 0 ? _s().navBreakerDefaultBps : bps) > ceil) revert BadBps(bps);
        uint16 cur = P.maxNavMoveBps != 0 ? P.maxNavMoveBps : _s().navBreakerDefaultBps;
        uint16 next = bps != 0 ? bps : _s().navBreakerDefaultBps;
        _gate(pid, cur != 0 && (next == 0 || next > cur));
        P.maxNavMoveBps = bps;
        emit MaxNavMoveSet(pid, bps);
    }

    /// @notice FINALIZE chunk size (deposits + redeems; 0 = default 10; between MIN_CHUNK and MAX_CHUNK, or MAX_SVM_CHUNK
    ///         if the product has a Solana chain). Per-chain round capacity = size x chunk count cap (_chainCap); the
    ///         whole round is capped at MAX_ROUND_REQUESTS. Timelocked in either direction (smaller delays exits;
    ///         larger may push round txs over the gas limit).
    function setFinalizeChunkSize(uint64 pid, uint16 size) external onlyCurator(pid) {
        ValuationStorage.Product storage P = _s().products[pid];
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        uint16 eff = size == 0 ? 10 : size;
        if (eff < ValuationStorage.MIN_CHUNK || eff > MAX_CHUNK || (eff > ValuationStorage.MAX_SVM_CHUNK && _hasSvmChain(P))) revert BadChunkSize(size);
        _gate(pid, eff != _finalizeChunkSize(P));
        uint256[] memory cnt = new uint256[](P.chains.length);
        for (uint256 i = 0; i < P.pending.length; i++) {
            uint64 c = P.pending[i].srcChain;
            uint256 j;
            while (P.chains[j].chainId != c) j++;
            uint256 cap = uint256(eff) * _maxChunks(c);
            if (++cnt[j] > cap) revert ChunkSizeTooSmall(c, cnt[j], cap);
        }
        P.finalizeChunkSize = size;
        emit FinalizeChunkSizeSet(pid, size);
    }

    /// @notice Timelock gate for ProductManager ownership transfer, called by ProductManager.transferOwnership (always
    ///         timelocked). The curator (the ProductManager address) stays the same; only its owner changes.
    function checkCuratorTransfer(uint64 pid, address to) external onlyCurator(pid) {
        if (to == address(0)) revert ZeroAddress();
        _gate(pid, true);
        emit CuratorTransferred(pid, msg.sender, to);
    }

    // ── Internal ──
    function _chain(uint64 pid, uint64 chainId) internal view returns (ValuationStorage.ChainCfg storage) {
        ValuationStorage.ChainCfg[] storage cs = _s().products[pid].chains;
        for (uint256 i = 0; i < cs.length; i++) if (cs[i].chainId == chainId) return cs[i];
        revert BadChain(chainId);
    }

    function _sync(uint64 pid, ValuationStorage.ChainCfg storage cc) internal {
        uint256 wv = ++cc.weightsVersion;
        _sendTo(pid, cc.chainId, 0, MsgCodec.encodeSyncAllocation(pid, wv, cc.adapters, cc.adapterWeights));
        emit AllocationPushed(pid, cc.chainId, wv);
    }
}
