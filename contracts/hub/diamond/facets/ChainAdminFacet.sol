// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ITrancheSystemU } from "../../../interfaces/ITrancheSystemU.sol";
import { Addr32 } from "../../../libraries/Addr32.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { PalletSync } from "../PalletSync.sol";
import { RedeemLib } from "../../../libraries/RedeemLib.sol";
import { MsgCodec } from "../../../MsgCodec.sol";

/// @title  ChainAdminFacet
/// @notice Owner-only: adds a spoke chain to an existing product, and configures routed (BRIDGE_ROUTED) transfers.
///         Adding a chain between settlements: store config (weight 0, appended last) -> update the pallet ->
///         PRODUCT_CONFIG to that chain only -> product inactive. When the new spoke's deployment reply
///         (RegistryFacet.onProductDeployed) matches the predicted addresses, the product is active again;
///         until then startCollect reverts with NotActive. Requests on existing chains are still accepted.
///         All per-chain records are keyed by chain id, so the new chain starts from 0, and the fee chain (first
///         vault chain) does not change. With weight 0 no capital is placed there until the curator raises it via
///         setChainWeights (timelocked); deposits on that chain are moved to weighted chains at close.
///         After adding: fund the spoke fee tank (fundFeeTank), configure the vault gate, seedProduct, set weights.
contract ChainAdminFacet is PalletSync {
    uint8 internal constant ACTION_ADD = 0;    // pallet CrudAction
    uint8 internal constant ACTION_REMOVE = 1;

    /// @dev vaults: deploy user vaults (false = adapter-only). Without adapters the chain is vault-only and its deposits
    ///      are moved to other chains to be invested.
    struct NewChain { uint64 chainId; bytes32[] adapters; uint16[] adapterWeights; bool vaults; }

    event ProductChainAdded(uint64 indexed productId, uint64 indexed chainId, bool vaults);
    event ProductChainCancelled(uint64 indexed productId, uint64 indexed chainId);
    event RoutedMinSet(uint64 indexed chainId, uint256 minAmount);
    event RequestRefunded(uint64 indexed productId, bytes32 indexed requestId, uint64 indexed chainId, uint8 orderType, uint256 amount);
    event RefundResent(uint64 indexed productId, bytes32 indexed requestId, uint64 indexed chainId);
    error NotRefundable(bytes32 requestId);

    /// @notice Per-chain minimum for BRIDGE_ROUTED transfers; should equal the spoke BridgeFacet route minAmount.
    ///         The hub does not instruct payout fund transfers below the largest value among the product's chains
    ///         (RedeemLib.minMove).
    function setRoutedMin(uint64 chainId, uint256 minAmount) external onlyOwner {
        _s().routedMinOf[chainId] = minAmount;
        emit RoutedMinSet(chainId, minAmount);
    }
    function routedMinOf(uint64 chainId) external view returns (uint256) { return _s().routedMinOf[chainId]; }

    event RoutedFeeSet(uint64 indexed chainId, uint16 feeBps);
    /// @notice Max fee (bps) that a routed transfer may lose on arrival at this chain; set to at least the largest
    ///         maxFeeBps among spoke routes into the chain. The hub records payout transfers into the chain net of
    ///         this fee (RedeemLib._net). Too low: recorded funds exceed arrivals and redeems on that chain may be
    ///         deferred. Too high: the shortfall is simply sent again.
    function setRoutedFee(uint64 chainId, uint16 feeBps) external onlyOwner {
        if (feeBps > BPS) revert BadWeights();
        _s().routedFeeBpsOf[chainId] = feeBps;
        emit RoutedFeeSet(chainId, feeBps);
    }
    function routedFeeBpsOf(uint64 chainId) external view returns (uint16) { return _s().routedFeeBpsOf[chainId]; }
    /// @notice Allows or disallows a token as a custom product asset on a chain (selected via createProduct
    ///         ChainParams.asset). The token must have the same decimals as the spoke base asset, otherwise the spoke
    ///         rejects the config message and deployment on that chain stalls. Disallowing does not affect existing
    ///         products.
    function setAssetAllowed(uint64 chainId, bytes32 token, bool allowed) external onlyOwner {
        if (token == bytes32(0)) revert ZeroAddress();
        _s().assetAllowed[chainId][token] = allowed;
        emit AssetAllowedSet(chainId, token, allowed);
    }
    event AssetAllowedSet(uint64 indexed chainId, bytes32 token, bool allowed);

    /// @notice Locks or unlocks the product's fee recipient. While locked, the curator's setFees cannot change the
    ///         recipient and setFeeRecipient32 reverts. Used when the recipient is a PartnerFeeSplitter, so partner and
    ///         protocol shares cannot be bypassed.
    function setFeeRecipientLocked(uint64 pid, bool locked) external onlyOwner {
        _p(pid).feeRecipientLocked = locked;
        emit FeeRecipientLockedSet(pid, locked);
    }
    function feeRecipientLocked(uint64 pid) external view returns (bool) { return _p(pid).feeRecipientLocked; }

    /// @notice Minimum cross-spoke payout transfer for the product (CCCP: route minimum transfer amount; routed:
    ///         routedMinOf; otherwise 0).
    function minMoveOf(uint64 pid) external view returns (uint256) { return RedeemLib.minMove(_p(pid)); }

    /// @notice Adds a chain to a product. names, symbols and minRequest must match the existing spokes (the hub does not
    ///         store them; read them from an existing spoke). For an adapter-only chain, names and symbols are empty.
    function addProductChain(uint64 pid, NewChain calldata c, string[] calldata names, string[] calldata symbols, uint256 minRequest)
        external onlyOwner nonReentrant
    {
        ValuationStorage.Product storage P = _p(pid);
        if (P.phase != ValuationStorage.PHASE_IDLE) revert AlreadySettling();
        // Reject while creation or a previous chain add is still awaiting replies; with liveCount != chains.length the
        // product would never reactivate.
        if (!P.active || P.liveCount != P.chains.length) revert NotActive(pid);
        if (minRequest == 0) revert ZeroMinRequest();
        _validate(P, c, names.length, symbols.length);
        ValuationStorage.ChainCfg storage cc = _store(pid, P, c);
        _checkBridge(P, P.bridge); // with two or more chains, all chains must support the bridge
        uint64 first = _feeChain(P);
        if (_s().spokeChains[first].vm == ValuationStorage.VM_SVM && _vaultChainCount(P) > 1) revert FeeChainMustBeEvm(first);

        (P.active, P.pendingChain) = (false, c.chainId);
        _palletAdd(pid, P, c.chainId, c.vaults, c.adapters.length > 0);
        _sendConfig(pid, P, cc, minRequest, names, symbols);
        emit ProductChainAdded(pid, c.chainId, c.vaults);
    }

    function _store(uint64 pid, ValuationStorage.Product storage P, NewChain calldata c) internal returns (ValuationStorage.ChainCfg storage cc) {
        uint64 id = c.chainId;
        cc = P.chains.push(); // weight 0, so the weight sum stays 10_000
        cc.chainId = id;
        cc.mcAdapter = _predict32(id, pid, 0, KIND_MC_ADAPTER);
        cc.weightsVersion = 1;
        cc.adapters = c.adapters;
        cc.adapterWeights = c.adapterWeights;
        if (!c.vaults) { P.adapterOnly[id] = true; return cc; }
        for (uint8 t = 0; t < P.trancheCount; t++) {
            bytes32 v = _predict32(id, pid, t, KIND_VAULT);
            P.vaultOf[id][t] = v;
            P.trancheOfP1[id][v] = t + 1;
        }
    }

    /// @dev Pallet updates: tranches (if vaults) -> adapter list (if adapters) -> manager list (full replacement).
    function _palletAdd(uint64 pid, ValuationStorage.Product storage P, uint64 id, bool vaults, bool hasAdapters) internal {
        ITrancheSystemU ts = _s().trancheSystem;
        if (vaults) for (uint8 t = 0; t < P.trancheCount; t++) ts.set_tranche(pid, ACTION_ADD, _palletTranche(pid, P, id, t));
        if (hasAdapters) ts.set_multichain_adapters(pid, _palletAdapters(pid));
        ts.set_multichain_tranche_managers(pid, _palletManagers(pid));
    }

    /// @dev Same checks as createProduct (_storeChains); a mismatch would make the chain's deployment fail permanently.
    function _validate(ValuationStorage.Product storage P, NewChain calldata c, uint256 nNames, uint256 nSymbols) internal view {
        uint64 id = c.chainId;
        if (!_s().spokeChains[id].enabled) revert BadChain(id);
        for (uint256 i = 0; i < P.chains.length; i++) if (P.chains[i].chainId == id) revert BadChain(id);
        if (P.chains.length + 1 > ValuationStorage.MAX_PRODUCT_CHAINS) revert TooManyChains(P.chains.length + 1);
        uint16 chunk = _finalizeChunkSize(P); // adding a Solana chain caps the chunk size at 20; the curator lowers it first
        if (_s().spokeChains[id].vm == ValuationStorage.VM_SVM && chunk > ValuationStorage.MAX_SVM_CHUNK) revert BadChunkSize(chunk);
        if (c.adapters.length != c.adapterWeights.length) revert BadWeights();
        if (c.adapters.length == 0 && !c.vaults) revert NoVaultChain(); // neither vaults nor adapters
        uint256 n = c.vaults ? P.trancheCount : 0;
        if (nNames != n || nSymbols != n) revert BadTranche();
        _noDuplicates(c.adapters);
        if (c.adapters.length > 0) {
            uint256 ws;
            bool evm = _s().spokeChains[id].vm != ValuationStorage.VM_SVM;
            for (uint256 j = 0; j < c.adapterWeights.length; j++) { ws += c.adapterWeights[j]; if (evm) Addr32.toEvm(c.adapters[j]); }
            if (ws != BPS) revert BadWeights();
        }
    }

    error ChainHasRequests(uint64 chainId); // chain has weight, deposits or queued requests

    function _queued(ValuationStorage.PendingReq[] storage q, uint256 from, uint64 chainId) internal view returns (bool) {
        for (uint256 i = from; i < q.length; i++) if (q[i].srcChain == chainId) return true;
        return false;
    }

    /// @notice Reverts a chain add whose deployment reply never arrived: restores the hub chain list and pallet records
    ///         and reactivates the product. Only for the chain just added (last in the list, no reply yet).
    ///         If the spoke already deployed the product, its vaults remain but are unknown to the hub; later replies
    ///         and requests from it are rejected by the Orchestrator (NotRegisteredSpoke). The spoke is not informed:
    ///         anyone can call seedProduct there and deposits would be accepted but never reach the hub. So when
    ///         cancelling, pause the product on that spoke and do not enable its vault gate.
    ///         Not possible once the chain has weight or requests reached the hub (ChainHasRequests); recover the reply
    ///         delivery instead. Re-adding the same chain later does not reconfigure the spoke (config is accepted
    ///         once), and an already deployed spoke does not reply again, so check the spoke's product state first.
    function cancelProductChain(uint64 pid, uint64 chainId) external onlyOwner nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        uint256 last = P.chains.length - 1;
        if (P.active || P.pendingChain != chainId || P.chainLive[chainId] || P.chains[last].chainId != chainId) revert BadChain(chainId);
        // Queued requests from this chain mean the spoke deployed and sent requests. Removing the chain would make the
        // round close revert when it cannot find that chain, so recover the reply delivery instead.
        if (P.chains[last].weightBps != 0 || P.depositCumOf[chainId] != 0 || _queued(P.pending, 0, chainId) || _queued(P.pendingNext, P.nextHead, chainId))
            revert ChainHasRequests(chainId);
        bool vaults = !P.adapterOnly[chainId];
        bool hadAdapters = P.chains[last].adapters.length > 0;
        ITrancheSystemU.TrancheInput[] memory tr = new ITrancheSystemU.TrancheInput[](vaults ? P.trancheCount : 0);
        for (uint8 t = 0; t < tr.length; t++) {
            tr[t] = _palletTranche(pid, P, chainId, t);
            delete P.trancheOfP1[chainId][P.vaultOf[chainId][t]];
            delete P.vaultOf[chainId][t];
        }
        delete P.adapterOnly[chainId];
        P.chains.pop();
        (P.active, P.pendingChain) = (true, 0);
        ITrancheSystemU ts = _s().trancheSystem;
        ts.set_multichain_tranche_managers(pid, _palletManagers(pid));
        if (hadAdapters) ts.set_multichain_adapters(pid, _palletAdapters(pid));
        for (uint256 t = 0; t < tr.length; t++) ts.set_tranche(pid, ACTION_REMOVE, tr[t]);
        emit ProductChainCancelled(pid, chainId);
    }

    /// @notice Returns a request that a settle has carried at least once instead of approving it (owner, only between
    ///         rounds). For carries with no automatic way out, such as deposits into a tranche below its target
    ///         (depositOk) or JR redeems held for coverage, the operator decides and clears them.
    ///         Hub: removes the request from the queue keeping per-chain FIFO order, and lowers the unapproved deposit
    ///         total or the open redeem count. It sends REQUEST_REFUND to that chain's spoke, which moves the deposit
    ///         cash or the escrowed shares to what the controller can take back (ClaimFacet.claimRefund).
    ///         The pallet's request record is closed in the same tx (record_investment_refund, callable only by that
    ///         product's Valuation). If the pallet has no pending record of the request, or before the runtime
    ///         upgrade, the pallet reverts and the whole refund is undone (every queued request was recorded in the
    ///         pallet when it arrived).
    function refundRequest(uint64 pid, bytes32 requestId) external onlyOwner nonReentrant {
        ValuationStorage.Product storage P = _p(pid);
        if (P.phase != ValuationStorage.PHASE_IDLE) revert WrongPhase(P.phase, ValuationStorage.PHASE_IDLE);
        ValuationStorage.PendingReq[] storage q = P.pending;
        uint256 n = q.length;
        uint256 i;
        while (i < n && q[i].requestId != requestId) i++;
        if (i == n || q[i].carried & ValuationStorage.CARRIED_BIT == 0) revert NotRefundable(requestId);
        ValuationStorage.PendingReq memory r = q[i];
        ValuationStorage.SpokeChain storage sc = _s().spokeChains[r.srcChain];
        // seed: returning it would remove the vault's non-redeemable units. A seed's controller is the spoke Manager on EVM, the product authority PDA on SVM
        bytes32 seed = sc.vm == ValuationStorage.VM_SVM ? _svmAuth32(r.srcChain, pid) : sc.manager;
        if (r.controller == seed) revert NotRefundable(requestId);
        for (; i + 1 < n; i++) q[i] = q[i + 1];
        q.pop();
        if (r.orderType == 1) {
            P.pendingDepositAssets -= r.amount;
        } else {
            if (P.openRedeems > 0) P.openRedeems--; // redeems queued before the counter existed were not counted (same as FinalizeFacet)
            delete P.redeemQueuedAt[requestId];
        }
        P.refundedTo[requestId] = r.srcChain;
        _s().investments.record_investment_refund(pid, requestId);
        _sendTo(pid, r.srcChain, 0, MsgCodec.encodeRefund(pid, requestId));
        emit RequestRefunded(pid, requestId, r.srcChain, r.orderType, r.amount);
    }

    /// @notice Re-sends a refund message whose delivery was lost. The hub already removed the request, so it only
    ///         sends the same message again; the spoke applies it only while the request is PENDING (idempotent).
    function retryRefund(uint64 pid, bytes32 requestId) external onlyOwner nonReentrant {
        uint64 c = _p(pid).refundedTo[requestId];
        if (c == 0) revert NotRefundable(requestId);
        _sendTo(pid, c, 0, MsgCodec.encodeRefund(pid, requestId));
        emit RefundResent(pid, requestId, c);
    }
}
