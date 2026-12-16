// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ValuationStorage } from "./ValuationStorage.sol";
import { LibDiamond } from "../../diamond/libraries/LibDiamond.sol";
import { MsgCodec } from "../../MsgCodec.sol";

/// @title  ValuationBase
/// @notice Shared base for the hub Valuation facets: events, errors and guards.
///         One address emits events for all products, so settlement events start with `uint64 indexed productId`.
///         Events keyed by requestId omit it, since the upper 64 bits of a requestId are the productId.
///         Settlement event order: SettleStarted -> NavReceived x N (prices set) -> per continueFinalize chunk
///         [pallet approval records -> DepositsApproved/RedeemsApproved for the chunk -> FinalizeStarted] -> Settled.
abstract contract ValuationBase {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    uint16 internal constant BPS = 10_000;

    struct ApprovedItem { bytes32 requestId; uint256 inAmt; uint256 outAmt; uint256 price; }

    // ── Products and protocol ──
    event Initialized(address orchestrator, address investments, address trancheSystem, address baseAsset);
    event SpokeChainSet(uint64 indexed chainId, bool enabled, bytes32 manager, bytes32 asset);
    event GuardianSet(address guardian);
    /// @dev productId 0 = global pause.
    event PausedSet(uint64 indexed productId, bool paused);
    event ProductCreated(uint64 indexed productId, address indexed owner, address productManager, uint64[] chains, uint16[] weightBps);
    event ProductChainLive(uint64 indexed productId, uint64 indexed chainId);
    /// @dev Addresses reported by the spoke differ from the hub's prediction; the chain is not marked live (the delivery does not revert).
    event ProductDeployMismatch(uint64 indexed productId, uint64 indexed chainId);
    event ProductActivated(uint64 indexed productId);
    event BridgeSet(uint64 indexed productId, uint8 bridge);
    event SpokeBridgesSet(uint64 indexed chainId, uint8 mask);
    event SpokeCccpAssetSet(uint64 indexed chainId, bytes32 token);
    event SpokeVmSet(uint64 indexed chainId, uint8 vm);
    event RedeemLeadSet(uint64 indexed productId, uint32 secs);
    event MaxNavMoveSet(uint64 indexed productId, uint16 bps);
    event NavBreakerSet(uint16 defaultBps, uint16 ceilBps);
    /// @dev Product NAV moved more than the limit since the last settled value, so price finalization stopped.
    ///      The curator or guardian resolves it with acceptNav (finalize as is) or abortCollect.
    event NavBreakerTripped(uint64 indexed productId, uint256 indexed settlementId, uint256 lastNav, uint256 newNav);
    /// @dev Records an acceptNav call, not the finalization itself. If NavBreakerTripped follows in the same tx, the
    ///      round was not finalized and a later acceptNav emits this again for the same round. Check the finalization
    ///      events in the same tx (Settled for NAV rounds) and settlementProgress.
    event NavAccepted(uint64 indexed productId, uint256 indexed settlementId, address by);
    event NavHeldWhilePaused(uint64 indexed productId, uint256 indexed settlementId); // last response arrived while paused; after unpausing, use acceptNav or abortCollect
    /// @dev The last response arrived after NAV_MAX_AGE, so prices were not set; collect again (forceUpdateNAV, or abortCollect then keeper).
    event NavExpired(uint64 indexed productId, uint256 indexed settlementId);
    /// @dev Redeem queued less than redeemLead ago; moved out of this settle into the next round's queue.
    event RedeemDeferred(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint64 chainId);
    event ProductManagerBeaconSet(address beacon);
    event CuratorTransferred(uint64 indexed productId, address indexed from, address indexed to);
    event KeeperSet(address indexed keeper, bool enabled);
    /// @dev navGap = min interval between NAV rounds (0 = default 1 hour); minTimelock = min curator timelock.
    event ProtocolParamsSet(uint32 navGap, uint32 minTimelock);

    // ── Requests (productId is in the requestId) ──
    /// @dev recordChainIds = chains in the weight-based split recorded on the pallet (_depositSplit). Actual placement
    ///      is decided by the batched ROUTE at round close, based on each chain's shortfall.
    event DepositQueued(bytes32 indexed requestId, uint64 indexed srcChain, bytes32 vault, bytes32 controller, uint256 assets, uint256 settlementId, bool deferred, uint64[] recordChainIds);
    event RedeemQueued(bytes32 indexed requestId, uint64 indexed srcChain, bytes32 vault, bytes32 controller, uint256 shares, uint256 settlementId, bool deferred);
    event RequestIgnored(bytes32 indexed requestId, uint64 indexed srcChain); // requestId already accepted

    // ── Settlement ──
    /// @dev settle = false is a NAV-only round: prices and records only, no approvals or FINALIZE. finalizeChainIds is
    ///      filled only for settle rounds.
    event SettleStarted(uint64 indexed productId, uint256 indexed settlementId, bool settle, uint64[] collectResponseChainIds, uint64[] finalizeChainIds);
    /// @dev Redeem deferred to the next settle because payout funds are not yet on its chain.
    event RedeemCarried(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint64 chainId, uint256 assetsNeeded);
    /// @dev Instructs moving payout funds from fromChain to toChain using the product's bridge.
    event PayoutMoveOrdered(uint64 indexed productId, uint256 indexed settlementId, uint64 fromChain, uint64 toChain, uint256 amount);
    event ResponseChunkApplied(uint64 indexed productId, uint256 indexed settlementId, uint64 indexed chainId, uint32 chunkIndex, uint32 chunkCount);
    event NavReceived(uint64 indexed productId, uint256 indexed settlementId, uint64 indexed chainId, uint256 chainNav, uint32 chunkIndex, uint32 chunkCount);
    /// @dev Response dropped without reverting: not collecting, old round, old collection attempt, or chunk metadata mismatch.
    event ResponseIgnored(uint64 indexed productId, uint256 indexed settlementId, uint64 indexed chainId);
    event DepositsApproved(uint64 indexed productId, uint256 indexed settlementId, ApprovedItem[] items);
    event RedeemsApproved(uint64 indexed productId, uint256 indexed settlementId, ApprovedItem[] items);
    event FinalizeStarted(uint64 indexed productId, uint256 indexed settlementId, uint64 indexed chainId, uint32 chunkIndex, uint32 chunkCount);
    event Settled(uint64 indexed productId, uint256 indexed settlementId, uint256 productNav, uint256 seniorNav, uint256 juniorNav);
    /// @dev Owner force-closed FINALIZING: number of unsent chunks and number of requests deferred to the next settle.
    event FinalizeForceClosed(uint64 indexed productId, uint256 indexed settlementId, uint256 chunksSkipped, uint256 requestsCarried);
    /// @notice The settle round close did not finish in this call and continues at stage (1, 2 or 3). pending and pendingNext are
    ///         the current queue sizes. Settled is emitted when the close finishes.
    event RoundClosing(uint64 indexed productId, uint256 indexed settlementId, uint8 stage, uint256 pending, uint256 pendingNext);
    event CollectAborted(uint64 indexed productId, uint256 indexed settlementId);

    // ── Curator operations ──
    event AllocationPushed(uint64 indexed productId, uint64 indexed chainId, uint256 weightsVersion);
    event ChainWeightsSet(uint64 indexed productId, uint16[] weightBps);
    event FinalizeChunkSizeSet(uint64 indexed productId, uint16 size);
    /// @dev eta = queue time + current effective timelock; re-checked against the timelock in force at execution.
    event ChangeQueued(uint64 indexed productId, bytes32 indexed changeId, uint64 eta, bytes call);
    event ChangeCancelled(uint64 indexed productId, bytes32 indexed changeId);
    event ChangeExecuted(uint64 indexed productId, bytes32 indexed changeId);
    event TimelockSet(uint64 indexed productId, uint32 secs);
    event TrancheAprSet(uint64 indexed productId, uint8 tranche, uint256 apr);
    event FeesSet(uint64 indexed productId, uint16 mgmtFeeBps, uint16 perfFeeBps, address recipient);
    /// @dev Fees charged by JR dilution at price finalization; units are minted as JR shares on the feeChainId spoke.
    event FeesTaken(uint64 indexed productId, uint256 indexed settlementId, uint64 feeChainId, uint256 curatorUnits, uint256 protocolUnits, uint256 feeValue);
    /// @dev Rated tranche fees (JR uses FeesTaken); minted as that tranche's shares, diluting only that tranche.
    event RatedFeesTaken(uint64 indexed productId, uint256 indexed settlementId, uint8 tranche, uint64 feeChainId, uint256 curatorUnits, uint256 protocolUnits, uint256 feeValue);
    /// @dev Rated tranche performance fee: added to the JR fee (FeesTaken) instead of minting that tranche's shares.
    ///      `skipped` is the amount not charged because JR gains above its high-water mark were insufficient (not
    ///      carried forward). If the per-round cap (50% of JR NAV) applies, the actual charge is below `taken`
    ///      (see FeesTaken.feeValue).
    event RatedPerfFee(uint64 indexed productId, uint256 indexed settlementId, uint8 tranche, uint256 taken, uint256 skipped);
    /// @dev Partner payout fixed for the round (PartnerLib.payouts). `shares` is in JR shares, sent in FINALIZE chunk 0 on the fee chain.
    event PartnerPayout(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed partner, uint256 shares, uint256 partnerValue, uint256 productNav);
    event PartnerTermsSet(uint64 indexed productId, address indexed partner, uint16 rateBps, uint256 roundCap);
    event RatedFeesSet(uint64 indexed productId, uint8 tranche, uint16 mgmtFeeBps, uint16 perfFeeBps);
    event ProtocolFeeSet(uint16 shareBps, address recipient);
    event FeeRecipient32Set(uint64 indexed productId, bytes32 to);
    event FeeRecipientLockedSet(uint64 indexed productId, bool locked);
    event ProtocolFeeRecipient32Set(uint64 indexed chainId, bytes32 to);
    event RiskParamsSet(uint64 indexed productId, uint16 minJrBps, uint16 srBufferBps, uint256 shortfallPx);
    /// @dev Settled JR price is at or below shortfallPx; spokes reject JR and SR deposits from the next COLLECT until resumed.
    event DepositsHalted(uint64 indexed productId, uint256 indexed settlementId, uint256 jrPrice);
    event DepositsResumed(uint64 indexed productId, address by);
    /// @dev Batched ROUTE at round close: total sent from the chain's held deposits (placement and payout funds,
    ///      including other chains) and the amount instructed to be withdrawn from adapters into payout funds.
    event BatchRouted(uint64 indexed productId, uint256 indexed settlementId, uint64 indexed chainId, uint256 fromHold, uint256 pulled);
    /// @dev JR redeem that would push JR/SR below the minimum ratio; deferred to the next settle (shares stay locked).
    event RedeemHeldForCoverage(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint256 assets);
    /// @dev Deposit not approved this settle: the tranche price is below MIN_DEPOSIT_PX, the minted amount exceeds
    ///      uint64 or a rated tranche is below its target (ValuationStorage.depositOk), or the deposit was in an unsent
    ///      chunk of a force-closed FINALIZE (FinalizeFacet._carryUnsent). The cash stays in the spoke's deposit hold.
    ///      A carried request can be refunded by the owner (ChainAdminFacet.refundRequest).
    event DepositCarried(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed requestId, uint64 chainId, uint256 assets);
    /// @dev Payout funding records (inOf, outOf, owes) reset to 0; the next finalization and close rebuild them from spoke reports.
    event ProvisionReset(uint64 indexed productId, address by);
    event PermissionsSet(address permissions);
    /// @dev Raw ROUTE message sent at round close, used by retryRoute (seq = per-chain ROUTE sequence).
    event RouteSent(uint64 indexed productId, uint64 indexed chainId, uint256 indexed seq, bytes message);
    event RouteRetried(uint64 indexed productId, uint64 indexed chainId, uint256 indexed seq);

    // ── Errors ──
    error NotOwner();
    error NotGuardian();
    error NotCurator();
    error NotOrchestrator();
    error NotKeeper();
    error Reentrancy();
    error Paused();
    error UnknownProduct(uint64 productId);
    error AlreadySettling();
    error NotCollecting();
    error NotFinalizing();
    error WrongPhase(uint8 have, uint8 want);
    error ChunkOutOfRange(uint32 chunkIndex, uint32 chunkCount);
    error ChunkNotSent();
    error BadTranche();
    error BadChain(uint64 chainId);
    error BadVm(uint8 vm);
    error NoNavHold();
    error BadBps(uint16 bps);
    error BridgeUnsupported(uint64 chainId, uint8 bridge);
    error AssetNotAllowed(uint64 chainId, bytes32 asset); // token not allowed as a product asset on that chain (or chain is SVM)
    error BadWeights();
    error ZeroAddress();
    error AlreadyInitialized();
    error NoSpokes();
    error ChunkSizeTooSmall(uint64 chainId, uint256 pending, uint256 capacity);
    error NotActive(uint64 productId);
    error NotQueued(bytes32 changeId);
    error TooEarly(uint64 eta);
    error Expired(uint64 deadline);
    error TimelockTooShort(uint32 min);
    error DuplicateAdapter(bytes32 adapter);
    error BadChunkSize(uint16 size);
    error TooManyChains(uint256 count); // product chain count > MAX_PRODUCT_CHAINS
    error ZeroMinRequest();
    error MinRequestTooLow(); // createProduct minRequest below MIN_MIN_REQUEST
    error BadFee();
    error FeeRecipientLocked(); // owner locked the fee recipient
    error RedeemsInFlight();
    error NoVaultChain();
    error FeeChainMustBeEvm(uint64 chainId); // more than one vault chain and the first one is SVM
    error FeeRecipientRequired(uint64 chainId); // SVM fee chain without a 32-byte recipient (feeRecipient32)
    error TooManyStops(uint256 sid); // curator aborted the same round more than MAX_STOPS times
    error NotHalted();
    error StillShortfall(uint256 jrPrice);
    error UnknownRoute(uint64 chainId, uint256 seq);
    error SnapshotExpired(uint64 deadline); // reports older than NAV_MAX_AGE; acceptNav not allowed, collect again

    modifier nonReentrant() {
        ValuationStorage.Layout storage s = ValuationStorage.layout();
        if (s.reentrancy == 2) revert Reentrancy();
        s.reentrancy = 2;
        _;
        s.reentrancy = 1;
    }
    modifier onlyOrchestrator() { if (msg.sender != address(_s().orchestrator)) revert NotOrchestrator(); _; }
    modifier onlyOwner() { if (msg.sender != LibDiamond.contractOwner()) revert NotOwner(); _; }
    modifier onlyGuardian() { if (!_guardianOrOwner()) revert NotGuardian(); _; }
    function _guardianOrOwner() internal view returns (bool) { return msg.sender == _s().guardian || msg.sender == LibDiamond.contractOwner(); }
    modifier onlyCurator(uint64 pid) { if (msg.sender != _p(pid).curator) revert NotCurator(); _; }
    /// @dev Round triggers and re-sends: registered keepers and owner. Not permissionless because every send costs the minimum transfer amount.
    modifier onlyKeeper() { if (!_s().keepers[msg.sender] && msg.sender != LibDiamond.contractOwner()) revert NotKeeper(); _; }

    function _s() internal pure returns (ValuationStorage.Layout storage) { return ValuationStorage.layout(); }

    /// @dev Returns an existing product; a non-zero curator marks existence.
    function _p(uint64 pid) internal view returns (ValuationStorage.Product storage P) {
        P = _s().products[pid];
        if (P.curator == address(0)) revert UnknownProduct(pid);
    }

    function _live(ValuationStorage.Product storage P) internal view {
        if (_s().paused || P.paused) revert Paused();
    }

    /// @dev Whether reports from the current collection attempt are older than NAV_MAX_AGE.
    function _stale(ValuationStorage.Product storage P) internal view returns (bool) {
        return block.timestamp > uint256(P.collectStartedAt) + ValuationStorage.NAV_MAX_AGE;
    }

    /// @dev Accrues rated tranche targets at their apr over elapsed time. Called at price finalization and right before
    ///      an apr change, so a new rate applies only from the time of the change.
    function _accrueTargets(ValuationStorage.Product storage P) internal {
        uint256 dt = block.timestamp - P.lastAccrue;
        uint8 tc = P.trancheCount;
        if (dt > 0 && tc > 1) {
            for (uint8 t = 0; t + 1 < tc; t++) {
                ValuationStorage.Tranche storage tr = P.tr[t];
                if (tr.apr > 0 && tr.target > 0) tr.target += (tr.target * tr.apr * dt) / (WAD * YEAR);
            }
        }
        P.lastAccrue = uint64(block.timestamp);
    }

    /// @dev Non-reverting pause check (global or product), used when a response arrives while paused.
    function _isPaused(ValuationStorage.Product storage P) internal view returns (bool) {
        return _s().paused || P.paused;
    }

    /// @dev Hub-to-spoke message. Carries no product assets; the hub does not hold product assets.
    function _sendTo(uint64 pid, uint64 chainId, uint256 amount, bytes memory message) internal {
        _s().orchestrator.sendMessage(pid, chainId, amount, message);
    }

    function _trancheOf(ValuationStorage.Product storage P, uint64 chainId, bytes32 vault) internal view returns (uint8 t) {
        uint8 tp1 = P.trancheOfP1[chainId][vault];
        if (tp1 == 0) revert BadTranche();
        t = tp1 - 1;
    }

    function _spokeIds(ValuationStorage.Product storage P) internal view returns (uint64[] memory ids) {
        ids = new uint64[](P.chains.length);
        for (uint256 i = 0; i < ids.length; i++) ids[i] = P.chains[i].chainId;
    }

    /// @dev Chain where fee shares are minted: the first chain with vaults (adapter-only chains have no JR shares).
    function _feeChain(ValuationStorage.Product storage P) internal view returns (uint64) {
        for (uint256 i = 0; i < P.chains.length; i++) if (!P.adapterOnly[P.chains[i].chainId]) return P.chains[i].chainId;
        return 0;
    }

    /// @dev Whether the fee chain is SVM; if so, recipients are 32-byte accounts (feeRecipient32, protocolFeeRecipientOf).
    function _svmFeeChain(ValuationStorage.Product storage P) internal view returns (bool, uint64 c) {
        c = _feeChain(P);
        return (_s().spokeChains[c].vm == ValuationStorage.VM_SVM, c);
    }

    /// @dev Whether the product has a Solana (SVM) chain; such products use the FINALIZE chunk size cap MAX_SVM_CHUNK.
    function _hasSvmChain(ValuationStorage.Product storage P) internal view returns (bool) {
        for (uint256 i = 0; i < P.chains.length; i++) if (_s().spokeChains[P.chains[i].chainId].vm == ValuationStorage.VM_SVM) return true;
        return false;
    }

    /// @dev FINALIZE chunk count cap for chain c (10 on Solana, 20 elsewhere).
    function _maxChunks(uint64 c) internal view returns (uint256) {
        return _s().spokeChains[c].vm == ValuationStorage.VM_SVM ? ValuationStorage.MAX_SVM_CHUNKS : ValuationStorage.MAX_CHUNKS;
    }

    /// @dev Per-round capacity of chain c = chunk size x that chain's chunk count cap.
    function _chainCap(ValuationStorage.Product storage P, uint64 c) internal view returns (uint256) {
        return uint256(_finalizeChunkSize(P)) * _maxChunks(c);
    }

    /// @dev Vault-only chain: no adapters and weight 0. Users deposit there, but all assets sit in adapters on other
    ///      chains. Such a chain is excluded from the pallet multichain adapter list (the pallet rejects zero-weight,
    ///      empty-source entries), and its redeem approvals are split across adapter chains by weight. A chain with
    ///      weight but no adapters holds its own assets.
    function _vaultOnly(ValuationStorage.ChainCfg storage cc) internal view returns (bool) { return cc.adapters.length == 0 && cc.weightBps == 0; }
    function _vaultOnlyChain(ValuationStorage.Product storage P, uint64 chainId) internal view returns (bool) {
        for (uint256 i = 0; i < P.chains.length; i++) if (P.chains[i].chainId == chainId) return _vaultOnly(P.chains[i]);
        return false;
    }

    /// @dev Accrues management fees as bps x seconds at the current rate since the last accrual (or last charge).
    ///      Called before a rate change and before charging, so a rate increase applies only from the change.
    function _rollMgmt(ValuationStorage.Product storage P) internal {
        uint64 from = P.feeRollAt > P.lastFeeAt ? P.feeRollAt : P.lastFeeAt;
        uint256 dt = block.timestamp - from;
        uint8 jr = P.trancheCount - 1;
        if (dt > 0) {
            for (uint8 t = 0; t < jr; t++) P.mgmtBpsSec[t] += uint256(P.tr[t].mgmtFeeBps) * dt;
            P.mgmtBpsSec[jr] += uint256(P.mgmtFeeBps) * dt;
        }
        P.feeRollAt = uint64(block.timestamp);
    }

    /// @dev Whether any fee is set (JR or a rated tranche).
    function _hasFees(ValuationStorage.Product storage P) internal view returns (bool) {
        if (P.mgmtFeeBps > 0 || P.perfFeeBps > 0) return true;
        for (uint8 t = 0; t + 1 < P.trancheCount; t++) if (P.tr[t].mgmtFeeBps > 0 || P.tr[t].perfFeeBps > 0) return true;
        return false;
    }

    /// @dev Whether uncharged management fee accrual remains (from before a rate decrease).
    function _mgmtAccrued(ValuationStorage.Product storage P) internal view returns (bool) {
        for (uint8 t = 0; t < P.trancheCount; t++) if (P.mgmtBpsSec[t] != 0) return true;
        return false;
    }

    /// @dev FINALIZE targets: spokes with non-deferred requests in this round's pending queue (chain order, no
    ///      duplicates), plus the fee chain if any fee is set or management fee accrual remains, since fee share
    ///      minting is sent in that chain's FINALIZE.
    function _finalizeTargets(ValuationStorage.Product storage P) internal view returns (uint64[] memory fin) {
        uint256 n = P.chains.length;
        fin = new uint64[](n);
        uint256 k;
        // Fees accrued before a rate cut to 0 (mgmtBpsSec) are still minted this round and need a FINALIZE to carry them.
        uint64 feeChain = _hasFees(P) || _mgmtAccrued(P) ? _feeChain(P) : 0;
        for (uint256 i = 0; i < n; i++) {
            uint64 c = P.chains[i].chainId;
            if (c == feeChain) { fin[k++] = c; continue; }
            for (uint256 j = 0; j < P.pending.length; j++) {
                if (P.pending[j].srcChain == c && P.pending[j].state != ValuationStorage.REQ_CARRIED) { fin[k++] = c; break; }
            }
        }
        assembly { mstore(fin, k) }
    }

    /// @dev Counts ROUTE messages per chain; the count goes into the next COLLECT so the spoke responds only after
    ///      receiving all of them. The sequence number is included in the message and its hash is stored, so a lost
    ///      ROUTE can be re-sent with retryRoute using the bytes from RouteSent (only identical bytes are accepted).
    function _sendRoute(uint64 pid, uint64 chainId, bytes32 ref, uint8 from, uint256[] memory legs, uint8 bridge) internal {
        ValuationStorage.Product storage P = _s().products[pid];
        uint256 seq = ++P.syncOf[chainId].routes;
        bytes memory m = MsgCodec.encodeRoute(pid, ref, from, legs, bridge, seq);
        P.routeHashOf[chainId][seq] = keccak256(m);
        emit RouteSent(pid, chainId, seq, m);
        _sendTo(pid, chainId, 0, m);
    }

    /// @dev Deposit split for records: by chain weight (rounding remainder to the last weighted chain), or all to the
    ///      source chain if the bridge is NONE. Used for pallet approval records and DepositQueued. Actual placement is
    ///      decided by the batched ROUTE at close (SettleCommon._place) based on shortfalls.
    function _depositSplit(ValuationStorage.Product storage P, uint64 srcChain, uint256 amount)
        internal view returns (uint64[] memory chains, uint256[] memory amts)
    {
        if (P.bridge == MsgCodec.BRIDGE_NONE) {
            (chains, amts) = (new uint64[](1), new uint256[](1));
            (chains[0], amts[0]) = (srcChain, amount);
            return (chains, amts);
        }
        uint256 n = P.chains.length;
        uint256 last;
        for (uint256 i = 0; i < n; i++) if (P.chains[i].weightBps > 0) last = i;
        (chains, amts) = (new uint64[](n), new uint256[](n));
        uint256 k;
        uint256 rest = amount;
        for (uint256 i = 0; i <= last; i++) {
            uint256 a = i == last ? rest : amount * P.chains[i].weightBps / BPS;
            rest -= a;
            if (a > 0) (chains[k], amts[k++]) = (P.chains[i].chainId, a);
        }
        assembly { mstore(chains, k) mstore(amts, k) }
    }

    /// @dev With two or more chains, every chain must support the bridge (a single chain never moves funds).
    function _checkBridge(ValuationStorage.Product storage P, uint8 bridge) internal view {
        if (bridge > MsgCodec.BRIDGE_ROUTED) revert BridgeUnsupported(0, bridge);
        // A chain with a custom asset cannot use a bridge: CCTP carries only the base asset and CCCP only the chain's CCCP token.
        if (bridge != MsgCodec.BRIDGE_NONE) for (uint256 i = 0; i < P.chains.length; i++) if (P.assetOf[P.chains[i].chainId] != bytes32(0)) revert BridgeUnsupported(P.chains[i].chainId, bridge);
        if (bridge == MsgCodec.BRIDGE_NONE) { // vault-only chains must move deposits and payout funds, so they need a bridge
            for (uint256 i = 0; i < P.chains.length; i++) if (_vaultOnly(P.chains[i])) revert BridgeUnsupported(P.chains[i].chainId, bridge);
            return;
        }
        if (P.chains.length < 2) return;
        for (uint256 i = 0; i < P.chains.length; i++) {
            uint64 c = P.chains[i].chainId;
            // SVM spokes do not support BRIDGE_ROUTED; reject it even if the owner set the bit.
            if (_s().bridgesOf[c] & (1 << bridge) == 0 || (bridge == MsgCodec.BRIDGE_ROUTED && _s().spokeChains[c].vm == ValuationStorage.VM_SVM)) revert BridgeUnsupported(c, bridge);
        }
    }

    /// @dev Coverage basis (sum of rated NAV, JR NAV): settled or last price x units, plus queued deposits (approval
    ///      raises NAV by their amount; a deposit refunded by the owner leaves the queue and is not added). With
    ///      `settled` (approval decisions in this settle) only this round's pending deposits count, excluding those
    ///      that will not be approved (depositOk: floor price, mint limit, rated tranche below target); otherwise
    ///      next-round deposits are added from their running totals.
    function _coverage(ValuationStorage.Product storage P, bool settled) internal view returns (uint256 sen, uint256 jv) {
        uint8 jr = P.trancheCount - 1;
        for (uint8 t = 0; t <= jr; t++) {
            ValuationStorage.Tranche storage tr = P.tr[t];
            uint256 v = (settled ? tr.settlePrice : tr.lastPrice) * tr.units / WAD;
            if (t < jr) sen += v; else jv = v;
        }
        (sen, jv) = _addQueued(P, settled, jr, sen, jv);
        if (!settled) (sen, jv) = (sen + P.nextSrDep, jv + P.pendingDepositAssetsNext - P.nextSrDep);
    }

    function _addQueued(ValuationStorage.Product storage P, bool settled, uint8 jr, uint256 sen, uint256 jv) private view returns (uint256, uint256) {
        ValuationStorage.PendingReq[] storage q = P.pending;
        for (uint256 i = 0; i < q.length; i++) {
            if (q[i].orderType != 1) continue;
            if (settled && !ValuationStorage.depositOk(P.tr[q[i].tranche], q[i].tranche < jr, q[i].amount)) continue; // same check as RedeemLib.fund
            if (q[i].tranche < jr) sen += q[i].amount; else jv += q[i].amount;
        }
        return (sen, jv);
    }

    /// @dev Clears all owes: those funds now belong to the chain that withdrew them and no longer count for the
    ///      receiving chain. With `all`, inOf and outOf are also reset per chain; the next finalization and close
    ///      rebuild them from spoke reports.
    function _clearProv(ValuationStorage.Product storage P, bool all) internal {
        delete P.owes;
        if (!all) return;
        for (uint256 i = 0; i < P.chains.length; i++) {
            uint64 c = P.chains[i].chainId;
            delete P.inOf[c];
            delete P.outOf[c];
        }
    }

    function lastPriceOf(uint64 pid, uint8 t) public view returns (uint256 p) {
        ValuationStorage.Product storage P = _s().products[pid];
        p = P.tr[t].lastPrice;
        if (p == 0 && P.settlementId == 0) p = WAD;
    }

    function _noDuplicates(bytes32[] calldata a) internal pure {
        for (uint256 i = 1; i < a.length; i++) for (uint256 j = 0; j < i; j++) if (a[i] == a[j]) revert DuplicateAdapter(a[i]);
    }

    function _finalizeChunkSize(ValuationStorage.Product storage P) internal view returns (uint16 v) { v = P.finalizeChunkSize; if (v == 0) v = 10; }
}
