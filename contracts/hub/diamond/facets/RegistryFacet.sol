// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MsgCodec } from "../../../MsgCodec.sol";
import { OrchestratorHub } from "../../OrchestratorHub.sol";
import { IInvestmentsV2 } from "../../../interfaces/IInvestmentsV2.sol";
import { ITrancheSystemU } from "../../../interfaces/ITrancheSystemU.sol";
import { ITranchePermissionsU } from "../../../interfaces/ITranchePermissionsU.sol";
import { LibDiamond } from "../../../diamond/libraries/LibDiamond.sol";
import { BeaconProxy } from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import { Addr32 } from "../../../libraries/Addr32.sol";
import { ValuationStorage } from "../ValuationStorage.sol";
import { PalletSync } from "../PalletSync.sol";

interface IProductManagerInit { function initialize(address valuation_, uint64 productId_, address owner_) external; }

/// @title  RegistryFacet
/// @notice Protocol settings and product creation. This diamond is registered as the pallet ProductFactory
///         (set_product_factory). createProduct does, in one tx: issue a productId (prefix 4 = factory multichain;
///         1 single, 2 multi, 3 factory single, 4 factory multi) -> store configuration -> deploy the product's
///         ProductManager (owner = caller; acts as curator) -> pallet create_product_permissionless (ProductAdmin =
///         that ProductManager, spoke addresses = predicted addresses) -> PRODUCT_CONFIG to each spoke.
///         The Factory (this Valuation) performs set_* updates and settlement records; the ProductAdmin
///         (ProductManager) manages the whitelist (0x602).
///         Each spoke deploys in the delivery tx and replies with PRODUCT_DEPLOYED in the same tx (if that fails,
///         anyone can finish with deployProduct). The product becomes active once every spoke's reply matches the
///         predicted addresses.
contract RegistryFacet is PalletSync {
    struct TrancheParams { uint8 trancheType; uint256 apr; string name; string symbol; } // array order = priority (0 = most senior)
    /// @dev vaults: deploy user vaults on this chain. If false the chain is adapter-only: it invests its weight share
    ///      of deposits made on other chains.
    ///      asset: custom product asset on this chain (0 = default). Must be allowed by the owner (assetAllowed),
    ///      EVM only, and only for products with bridge NONE.
    struct ChainParams { uint64 chainId; uint16 weightBps; bytes32[] adapters; uint16[] adapterWeights; bool vaults; bytes32 asset; }
    struct SettleParams { uint64 start; uint64 length; uint64 offset; }

    // ── Wiring and protocol settings (owner) ──
    /// @param productSeq_ Last used lower 32 bits of productId. Pallet productIds are global, so new ids continue after
    ///        existing products with the same prefix.
    function init(address orchestrator_, address investments_, address trancheSystem_, address baseAsset_, uint32 productPrefix_, uint32 productSeq_)
        external onlyOwner
    {
        ValuationStorage.Layout storage s = _s();
        if (address(s.orchestrator) != address(0)) revert AlreadyInitialized();
        if (orchestrator_ == address(0)) revert ZeroAddress();
        s.orchestrator = OrchestratorHub(orchestrator_);
        s.investments = IInvestmentsV2(investments_);
        s.trancheSystem = ITrancheSystemU(trancheSystem_);
        s.baseAsset = baseAsset_;
        s.productPrefix = productPrefix_;
        s.productSeq = productSeq_;
        s.reentrancy = 1;
        emit Initialized(orchestrator_, investments_, trancheSystem_, baseAsset_);
    }

    function setSpokeChain(
        uint64 chainId, bool enabled, bytes32 manager, bytes32 asset,
        bytes32 vaultInitHash, bytes32 shareInitHash, bytes32 mcInitHash, uint256 ackCarrier
    ) external onlyOwner {
        ValuationStorage.SpokeChain storage sc = _s().spokeChains[chainId]; // cccpAsset and vm are set separately and not cleared here
        sc.enabled = enabled; sc.manager = manager; sc.asset = asset;
        sc.vaultInitHash = vaultInitHash; sc.shareInitHash = shareInitHash; sc.mcInitHash = mcInitHash; sc.ackCarrier = ackCarrier;
        emit SpokeChainSet(chainId, enabled, manager, asset);
    }

    /// @notice Spoke CCCP token, used as the pallet tranche asset for CCCP-bridge products (same value as the spoke Manager.cccpAsset).
    function setSpokeCccpAsset(uint64 chainId, bytes32 token) external onlyOwner {
        _s().spokeChains[chainId].cccpAsset = token;
        emit SpokeCccpAssetSet(chainId, token);
    }

    /// @notice Sets the spoke chain VM. For SVM, product addresses are derived by a precompile instead of CREATE2.
    function setSpokeVm(uint64 chainId, uint8 vm) external onlyOwner {
        if (vm > ValuationStorage.VM_SVM) revert BadVm(vm);
        _s().spokeChains[chainId].vm = vm;
        emit SpokeVmSet(chainId, vm);
    }

    /// @notice Bridge methods supported by a chain, as bits (1 << MsgCodec.BRIDGE_*).
    function setSpokeBridges(uint64 chainId, uint8 mask) external onlyOwner {
        _s().bridgesOf[chainId] = mask;
        emit SpokeBridgesSet(chainId, mask);
    }

    function setGuardian(address g) external onlyOwner { _s().guardian = g; emit GuardianSet(g); }
    /// @notice Adds or removes a keeper, which may trigger rounds (trySettle, tryUpdateNAV) and re-sends (retryCollect, retryFinalize).
    function setKeeper(address k, bool enabled) external onlyOwner { _s().keepers[k] = enabled; emit KeeperSet(k, enabled); }
    /// @notice Protocol default and maximum for the NAV breaker (bps; 0 = off / no maximum). Curator values must not
    ///         exceed the maximum.
    function setNavBreaker(uint16 defaultBps, uint16 ceilBps) external onlyOwner {
        if (ceilBps != 0 && defaultBps > ceilBps) revert BadBps(defaultBps);
        (_s().navBreakerDefaultBps, _s().navBreakerCeilBps) = (defaultBps, ceilBps);
        emit NavBreakerSet(defaultBps, ceilBps);
    }

    /// @notice navGap = min seconds between NAV rounds (0 = default 1 hour); minTimelock = min curator timelock in
    ///         seconds (also applies to already queued changes).
    function setProtocolParams(uint32 navGap, uint32 minTimelock) external onlyOwner {
        (_s().navGap, _s().minTimelock) = (navGap, minTimelock);
        emit ProtocolParamsSet(navGap, minTimelock);
    }
    function setProductManagerBeacon(address b) external onlyOwner { _s().productManagerBeacon = b; emit ProductManagerBeaconSet(b); }
    function setPermissions(address p) external onlyOwner { _s().permissions = ITranchePermissionsU(p); emit PermissionsSet(p); }

    /// @notice Protocol fee as a share of curator fees. Not charged if recipient is 0.
    function setProtocolFee(uint16 shareBps, address recipient) external onlyOwner {
        if (shareBps > BPS) revert BadFee();
        (_s().protocolFeeShareBps, _s().protocolFeeRecipient) = (shareBps, recipient);
        emit ProtocolFeeSet(shareBps, recipient);
    }

    /// @notice Partner terms: fee rate and max JR shares paid per round. If either is 0 the partner is not paid.
    ///         Partner payouts come out of the curator's share, so holders' costs do not change (no timelock; applies
    ///         from the next fee round).
    function setPartnerTerms(uint64 productId, address partner, uint16 rateBps, uint256 roundCap) external onlyOwner {
        if (rateBps > BPS) revert BadFee();
        if (partner == address(0)) revert ZeroAddress();
        ValuationStorage.Product storage P = _p(productId);
        (P.partnerRateBps[Addr32.from(partner)], P.partnerRoundCap[Addr32.from(partner)]) = (rateBps, roundCap);
        emit PartnerTermsSet(productId, partner, rateBps, roundCap);
    }

    /// @notice Protocol fee recipient on an SVM chain. Products whose fee chain is that chain pay the protocol share to
    ///         this 32-byte account instead of protocolFeeRecipient. 0 = no protocol share on that chain.
    function setProtocolFeeRecipient32(uint64 chainId, bytes32 to) external onlyOwner {
        _s().protocolFeeRecipientOf[chainId] = to;
        emit ProtocolFeeRecipient32Set(chainId, to);
    }

    /// @notice Pause (guardian or owner) or unpause (owner only). productId 0 = global. Settlement progress is blocked while paused.
    function setPaused(uint64 productId, bool p) external onlyGuardian {
        if (!p && msg.sender != LibDiamond.contractOwner()) revert NotOwner();
        if (productId == 0) _s().paused = p;
        else _p(productId).paused = p;
        emit PausedSet(productId, p);
    }

    /// @dev Min minRequest for new products: 1 unit of a 6-decimal base asset. Virtual only so a test mock can lower it.
    function _minMinRequest() internal pure virtual returns (uint256) { return 1e6; }

    // ── Product creation (currently restricted to the owner) ──
    /// @param bridge Cross-spoke asset transfer method (MsgCodec.BRIDGE_*); with two or more chains every chain must support it.
    /// @param hubFeeTank Initial hub fee tank, pulled in the same tx from USDC the caller approved to the Orchestrator
    ///        (the creation tx immediately sends spoke config messages). Spoke fee tanks are funded on each chain
    ///        after deployment (fundFeeTank).
    function createProduct(
        TrancheParams[] calldata tranches,
        ChainParams[] calldata chains,
        uint256 minRequest,
        SettleParams calldata settle,
        uint256 hubFeeTank,
        uint8 bridge
    ) external onlyOwner nonReentrant returns (uint64 pid) {
        if (_s().paused) revert Paused();
        uint256 n = tranches.length;
        if (n == 0 || n > 10) revert BadTranche(); // COLLECT assumes a single chunk (at most 10 tranches)
        if (chains.length == 0) revert NoSpokes();
        if (_s().productManagerBeacon == address(0)) revert ZeroAddress();
        // minRequest is both the min request amount and the size of the spoke seed (non-redeemable units per tranche).
        // If too small, the seed cannot protect the share price and small deposits could be approved for 0 shares.
        if (minRequest < _minMinRequest()) revert MinRequestTooLow();
        pid = (uint64(_s().productPrefix) << 32) | uint64(++_s().productSeq);
        ValuationStorage.Product storage P = _s().products[pid];
        P.trancheCount = uint8(n);
        _storeChains(pid, P, chains);
        // chain count x FINALIZE chunk size <= MAX_CHAIN_CHUNK (round close gas). With 4+ chains the chunk size is
        // reduced; from 7 chains it would fall below MIN_CHUNK and creation reverts.
        if (chains.length * 10 > ValuationStorage.MAX_CHAIN_CHUNK) {
            uint256 sz = ValuationStorage.MAX_CHAIN_CHUNK / chains.length;
            if (sz < ValuationStorage.MIN_CHUNK) revert BadChunkSize(uint16(sz));
            P.finalizeChunkSize = uint16(sz);
        }
        _checkBridge(P, bridge); // before deploying the ProductManager, so a rejection costs less gas
        P.bridge = bridge;
        (P.lastAccrue, P.lastFeeAt) = (uint64(block.timestamp), uint64(block.timestamp));
        P.jrHwm = WAD;
        (P.minJrBps, P.srBufferBps, P.shortfallPx) = (750, 800, WAD / 100); // defaults; the curator can change them via setRiskParams
        for (uint8 t = 0; t < n; t++) { P.tr[t].trancheType = tranches[t].trancheType; P.tr[t].apr = tranches[t].apr; }
        address pm = address(new BeaconProxy{ salt: bytes32(uint256(pid)) }(_s().productManagerBeacon, ""));
        IProductManagerInit(pm).initialize(address(this), pid, msg.sender);
        P.curator = pm;
        emit BridgeSet(pid, bridge);

        _s().trancheSystem.create_product_permissionless(
            pid, pm,
            ITrancheSystemU.ValuationInput(_s().baseAsset, address(this), settle.start, settle.length, settle.offset),
            _palletTranches(pid), _palletAdapters(pid), _palletManagers(pid)
        );
        if (hubFeeTank > 0) _s().orchestrator.fundHubFeeTankFor(pid, msg.sender, hubFeeTank);
        _sendConfigs(pid, P, tranches, minRequest);
        uint64[] memory ids = new uint64[](chains.length);
        uint16[] memory ws = new uint16[](chains.length);
        for (uint256 i = 0; i < chains.length; i++) { ids[i] = chains[i].chainId; ws[i] = chains[i].weightBps; }
        emit ProductCreated(pid, msg.sender, pm, ids, ws);
    }

    function _storeChains(uint64 pid, ValuationStorage.Product storage P, ChainParams[] calldata chains) internal {
        uint256 sum;
        bool anyVaults;
        for (uint256 i = 0; i < chains.length; i++) {
            uint64 c = chains[i].chainId;
            if (!_s().spokeChains[c].enabled) revert BadChain(c);
            for (uint256 j = 0; j < i; j++) if (chains[j].chainId == c) revert BadChain(c);
            if (chains[i].adapters.length != chains[i].adapterWeights.length) revert BadWeights();
            _noDuplicates(chains[i].adapters);
            if (chains[i].adapters.length > 0) { // same checks as the spoke MultichainAdapter.syncAllocation; a mismatch would make that chain's deployment fail permanently
                uint256 ws;
                bool evm = _s().spokeChains[c].vm != ValuationStorage.VM_SVM;
                for (uint256 j = 0; j < chains[i].adapterWeights.length; j++) { ws += chains[i].adapterWeights[j]; if (evm) Addr32.toEvm(chains[i].adapters[j]); }
                if (ws != BPS) revert BadWeights();
            }
            sum += chains[i].weightBps;
            if (chains[i].asset != bytes32(0)) {
                if (!_s().assetAllowed[c][chains[i].asset] || _s().spokeChains[c].vm == ValuationStorage.VM_SVM) revert AssetNotAllowed(c, chains[i].asset);
                P.assetOf[c] = chains[i].asset;
            }
            ValuationStorage.ChainCfg storage cc = P.chains.push();
            cc.chainId = c;
            cc.weightBps = chains[i].weightBps;
            cc.mcAdapter = _predict32(c, pid, 0, KIND_MC_ADAPTER);
            cc.weightsVersion = 1;
            cc.adapters = chains[i].adapters;
            cc.adapterWeights = chains[i].adapterWeights;
            if (!chains[i].vaults) { P.adapterOnly[c] = true; continue; }
            anyVaults = true;
            for (uint8 t = 0; t < P.trancheCount; t++) {
                bytes32 v = _predict32(c, pid, t, KIND_VAULT);
                P.vaultOf[c][t] = v;
                P.trancheOfP1[c][v] = t + 1;
            }
        }
        if (sum != BPS) revert BadWeights();
        if (!anyVaults) revert NoVaultChain(); // at least one chain must accept user deposits
        // The fee chain is the first vault chain (_feeChain). An SVM spoke caps fee minting relative to its own supply,
        // so with other vault chains present it would reject normal fees. With two or more vault chains the first must
        // be EVM.
        uint64 first = _feeChain(P);
        if (_s().spokeChains[first].vm == ValuationStorage.VM_SVM && _vaultChainCount(P) > 1) revert FeeChainMustBeEvm(first);
    }

    function _sendConfigs(uint64 pid, ValuationStorage.Product storage P, TrancheParams[] calldata tranches, uint256 minRequest) internal {
        string[] memory names = new string[](tranches.length);
        string[] memory symbols = new string[](tranches.length);
        for (uint256 t = 0; t < tranches.length; t++) { names[t] = tranches[t].name; symbols[t] = tranches[t].symbol; }
        for (uint256 i = 0; i < P.chains.length; i++) _sendConfig(pid, P, P.chains[i], minRequest, names, symbols);
    }

    /// @notice Spoke deployment reply (via Orchestrator). The chain becomes live if its vaults, shares and
    ///         MultichainAdapter match the predicted addresses; the product becomes active when all chains are live.
    ///         Deposits received before activation are placed by the first round's batched ROUTE.
    function onProductDeployed(uint64 srcChain, bytes calldata message) external onlyOrchestrator nonReentrant {
        MsgCodec.CccpPayload memory pl = MsgCodec.decode(message);
        uint64 pid = pl.productId;
        ValuationStorage.Product storage P = _p(pid);
        if (P.chainLive[srcChain]) return; // repeated delivery
        if (!_matches(pid, P, srcChain, pl)) { emit ProductDeployMismatch(pid, srcChain); return; }
        P.chainLive[srcChain] = true;
        emit ProductChainLive(pid, srcChain);
        if (++P.liveCount < P.chains.length) return;
        P.active = true;
        emit ProductActivated(pid);
    }

    function _matches(uint64 pid, ValuationStorage.Product storage P, uint64 c, MsgCodec.CccpPayload memory pl) internal view returns (bool) {
        uint256 ci = P.chains.length;
        for (uint256 i = 0; i < P.chains.length; i++) if (P.chains[i].chainId == c) { ci = i; break; }
        if (ci == P.chains.length) return false;
        uint8 n = P.adapterOnly[c] ? 0 : P.trancheCount; // adapter-only reply = [mcAdapter]
        if (pl.addrs.length != uint256(n) * 2 + 1 || P.chains[ci].mcAdapter != pl.addrs[n * 2]) return false;
        for (uint8 t = 0; t < n; t++)
            if (pl.addrs[t] != P.vaultOf[c][t] || pl.addrs[n + t] != _shareOf(pid, c, t)) return false;
        return true;
    }

    // ── Views ──
    /// @notice The product's spoke Manager on a chain (0 if the product does not use it). Used by the Orchestrator for
    ///         sender authentication and as the destination.
    function spokeManagerOf(uint64 pid, uint64 chainId) external view returns (address) {
        return Addr32.toEvm(_manager32(pid, chainId));
    }
    /// @notice bytes32 version, used by the gateway transport because non-EVM Manager ids do not fit an EVM address.
    function spokeManager32Of(uint64 pid, uint64 chainId) external view returns (bytes32) { return _manager32(pid, chainId); }
    function _manager32(uint64 pid, uint64 chainId) internal view returns (bytes32) {
        ValuationStorage.ChainCfg[] storage cs = _s().products[pid].chains;
        for (uint256 i = 0; i < cs.length; i++) if (cs[i].chainId == chainId) return _s().spokeChains[chainId].manager;
        return bytes32(0);
    }
    function productManagerOf(uint64 pid) external view returns (address) { return _s().products[pid].curator; }
    function isActive(uint64 pid) external view returns (bool) { return _s().products[pid].active; }
    function isAdapterOnly(uint64 pid, uint64 chainId) external view returns (bool) { return _s().products[pid].adapterOnly[chainId]; }
    function bridgeOf(uint64 pid) external view returns (uint8) { return _s().products[pid].bridge; }
    function spokeBridges(uint64 chainId) external view returns (uint8) { return _s().bridgesOf[chainId]; }
    function productChains(uint64 pid) external view returns (ValuationStorage.ChainCfg[] memory) { return _s().products[pid].chains; }
    function vaultOf(uint64 pid, uint64 chainId, uint8 tranche) external view returns (bytes32) { return _s().products[pid].vaultOf[chainId][tranche]; }
    /// @notice Pallet TranchePermissions (0x602), read by ProductManager to write the whitelist.
    function palletPermissions() external view returns (address) { return address(_s().permissions); }
    function predictSpoke(uint64 chainId, uint64 pid, uint8 tranche, uint8 kind) external view returns (address) { return _predict(chainId, pid, tranche, kind); }
    /// @notice bytes32 version of predictSpoke; required for SVM chains.
    function predictSpoke32(uint64 chainId, uint64 pid, uint8 tranche, uint8 kind) external view returns (bytes32) { return _predict32(chainId, pid, tranche, kind); }
    function spokeChain(uint64 chainId) external view returns (ValuationStorage.SpokeChain memory) { return _s().spokeChains[chainId]; }
    function guardian() external view returns (address) { return _s().guardian; }
    function protocolFee() external view returns (uint16 shareBps, address recipient) { return (_s().protocolFeeShareBps, _s().protocolFeeRecipient); }
    function curatorTerms(uint64 pid) external view returns (uint32 timelock, uint16 mgmtFeeBps, uint16 perfFeeBps, address feeRecipient, uint256 jrHwm) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.timelock, P.mgmtFeeBps, P.perfFeeBps, P.feeRecipient, P.jrHwm);
    }
    /// @notice Earliest execution time of a queued change (queue time + current effective timelock; 0 = not queued).
    ///         Must be executed within GRACE (7 days).
    function queuedEta(uint64 pid, bytes32 changeId) external view returns (uint64) {
        ValuationStorage.Product storage P = _s().products[pid];
        uint64 at = P.queued[changeId];
        uint32 d = _s().minTimelock > P.timelock ? _s().minTimelock : P.timelock;
        return at == 0 ? 0 : at + d;
    }
    function isKeeper(address k) external view returns (bool) { return _s().keepers[k]; }
    function protocolParams() external view returns (uint32 navGap, uint32 minTimelock) { return (_s().navGap, _s().minTimelock); }
    function riskParams(uint64 pid) external view returns (uint16 minJrBps, uint16 srBufferBps, uint256 shortfallPx, bool depositsHalted) {
        ValuationStorage.Product storage P = _s().products[pid];
        return (P.minJrBps, P.srBufferBps, P.shortfallPx, P.depositsHalted);
    }
    function paused() external view returns (bool) { return _s().paused; }
}
