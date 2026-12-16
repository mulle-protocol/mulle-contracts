// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { BeaconProxy } from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { Addr32 } from "../../../libraries/Addr32.sol";
import { IShareToken } from "../../../interfaces/IShareToken.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

interface IVaultInit { function initialize(uint8 tranche_, address asset_, address share_, address manager_) external; }
interface IMcAdapterInit {
    function initialize(address asset_, uint64 localChainId_, address controller_) external;
    function syncAllocation(uint256 weightsVersion, address[] calldata adapters, uint16[] calldata weightBps) external;
}
interface IShareVaultLink { function setShareVault(address share, address vault) external; }

/// @title  ProductFacet
/// @notice Permissionless product deployment. Anyone may deploy a product that a hub config message (PRODUCT_CONFIG)
///         has put in CONFIGURED state. Creates a vault and share per tranche and one MultichainAdapter per product,
///         as BeaconProxy + CREATE2. Addresses depend only on (this Manager, beacon, salt), so the hub can precompute
///         them (predict), and front-running only creates the same code at the same address. Initialization happens
///         in the same tx, so nobody can interpose. Implementations are upgraded at the beacon, for all products at once.
contract ProductFacet is ManagerBase {
    using SafeERC20 for IERC20;
    uint8 internal constant KIND_VAULT = 1;
    uint8 internal constant KIND_SHARE = 2;
    uint8 internal constant KIND_MC_ADAPTER = 3;

    /// @notice Owner correction of the initial adapter allocation, for CONFIGURED products only, when the config message's
    ///         allocation is invalid (e.g. weights not summing to 10000) and deployProduct reverts in
    ///         MultichainAdapter.syncAllocation. The sum is checked by syncAllocation at deployment; the hub-side list is
    ///         aligned by the curator with setChainAdapters. The config message arrives only once and ALLOCATION_SYNC
    ///         applies only to DEPLOYED products, so without this the chain could never deploy and deposits accepted on
    ///         other chains would be stuck.
    function setInitAllocation(uint64 productId, address[] calldata adapters, uint16[] calldata weightBps) external onlyOwner {
        ManagerStorage.Product storage P = _s().products[productId];
        if (P.status != ManagerStorage.STATUS_CONFIGURED) revert BadProductStatus(productId, P.status);
        if (adapters.length != weightBps.length) revert BadAllocation();
        delete P.initAdapters;
        delete P.initWeights;
        for (uint256 i = 0; i < adapters.length; i++) { P.initAdapters.push(adapters[i]); P.initWeights.push(weightBps[i]); }
        emit InitAllocationSet(productId, adapters, weightBps);
    }

    /// @notice Sets the min and max amount (in assets) of one request, for this product on this chain only. Max 0 = no limit.
    ///         Only after the seed is in: the seed size was set by minRequest when it was added, and lowering minRequest
    ///         before that would make the seed smaller. A lower minimum lets small requests use up the fee deposit
    ///         (feeTank) faster; its floor (_tankFloor) still applies.
    function setRequestLimits(uint64 productId, uint256 minRequest, uint256 maxRequest) external onlyOwner {
        ManagerStorage.Product storage P = _deployed(productId);
        if (!P.seeded) revert NotSeeded();
        // The minimum floor is the same value the hub uses at product creation (RegistryFacet._minMinRequest, 1 unit of a
        // 6-decimal asset). Below it, repeated small requests drain the fee deposit, and in a tranche priced above 1 a small
        // deposit is approved for 0 shares.
        if (minRequest < 1e6 || (maxRequest != 0 && maxRequest < minRequest)) revert BadRequestLimits();
        (P.minRequest, P.maxRequest) = (minRequest, maxRequest);
        emit RequestLimitsSet(productId, minRequest, maxRequest);
    }

    /// @notice Completes deployment when it failed inside the config message delivery tx (e.g. out of gas). Anyone may call.
    function deployProduct(uint64 productId) external nonReentrant { _deploy(productId); }

    /// @notice Applies PRODUCT_CONFIG (11): spoke configuration of a product created on the hub. Called by MsgFacet in the
    ///         delivery tx (only by this diamond; the caller holds the global lock). Applied once; redeliveries do not
    ///         overwrite. flag (tranche count) 0 = adapter-only chain. The carried amount goes to the new product's
    ///         feeTank to pay for the deployment acknowledgement. Deployment is attempted in the same tx; if it fails
    ///         (e.g. out of gas) the product stays CONFIGURED for anyone to finish with deployProduct, and the delivery
    ///         itself does not fail.
    function configureProductSelf(bytes calldata message, uint256 amount) external {
        if (msg.sender != address(this)) revert NotOwner();
        MsgCodec.CccpPayload memory p = MsgCodec.decode(message);
        ManagerStorage.Product storage P = _s().products[p.productId];
        if (P.status != ManagerStorage.STATUS_NONE) return; // ignore redelivery
        (string[] memory names, string[] memory symbols) = MsgCodec.decodeShareNames(p.data);
        // 0 tranches = adapter-only chain: only a MultichainAdapter is created (no user requests; it invests deposits from other chains).
        if (names.length != p.flag || symbols.length != p.flag) revert BadTranche();
        P.status = ManagerStorage.STATUS_CONFIGURED;
        P.trancheCount = p.flag;
        P.minRequest = p.aux;
        P.gateFirst = p.chunkIndex != 0; // chain added later; user deposits rejected until the first COLLECT (RequestFacet)
        // Product asset: if the hub specified one (account), that token. It is used only on this chain, so the bridge mode
        // must be NONE (CCTP carries only the base asset, CCCP only the CCCP token). Otherwise the CCCP token if the bridge
        // mode is CCCP (the token the hub Orchestrator carries), else the base asset. feeTank is always in the CCCP token.
        if (p.amount > MsgCodec.BRIDGE_ROUTED) revert BadBridge(uint8(p.amount));
        address chosen = Addr32.toEvm(p.account);
        if (chosen != address(0) && p.amount != MsgCodec.BRIDGE_NONE) revert BadBridge(uint8(p.amount));
        P.asset = chosen != address(0) ? chosen : p.amount == MsgCodec.BRIDGE_CCCP ? address(_s().cccpAsset) : _s().asset;
        if (P.asset != _s().asset) { // the hub sums per-chain NAV and minRequest in base asset units, so decimals must match
            uint8 d = IERC20Metadata(P.asset).decimals();
            uint8 w = IERC20Metadata(_s().asset).decimals();
            if (d != w) revert AssetDecimalsMismatch(P.asset, d, w);
        }
        emit ProductAssetSet(p.productId, P.asset, uint8(p.amount));
        for (uint256 i = 0; i < names.length; i++) { P.shareNames.push(names[i]); P.shareSymbols.push(symbols[i]); }
        P.initAdapters = Addr32.toEvm(p.addrs);
        for (uint256 i = 0; i < p.nums.length; i++) P.initWeights.push(uint16(p.nums[i]));
        if (amount > 0) _tankIn(p.productId, amount);
        emit ProductConfigured(p.productId, p.flag);
        // at most 63/64 of remaining gas is forwarded, so the catch can still emit with the remaining 1/64
        try this.deployProductSelf(p.productId) {} catch { emit ProductDeployDeferred(p.productId); }
    }

    /// @notice Entry point called by configureProductSelf via try/catch in the same tx; only this diamond may call.
    ///         No nonReentrant because the caller already holds the global lock.
    function deployProductSelf(uint64 productId) external {
        if (msg.sender != address(this)) revert NotOwner();
        _deploy(productId);
    }

    function _deploy(uint64 productId) internal {
        ManagerStorage.Layout storage s = _s();
        ManagerStorage.Product storage P = s.products[productId];
        if (P.status != ManagerStorage.STATUS_CONFIGURED) revert BadProductStatus(productId, P.status);
        if (s.vaultBeacon == address(0) || s.shareBeacon == address(0) || s.mcAdapterBeacon == address(0)) revert ZeroAddress();

        uint8 n = P.trancheCount;
        address[] memory vaults = new address[](n);
        address[] memory shares = new address[](n);
        address asset = _assetOf(P);
        uint8 dec = IERC20Metadata(asset).decimals();
        for (uint8 t = 0; t < n; t++) {
            address share = _create(s.shareBeacon, _salt(productId, t, KIND_SHARE));
            address vault = _create(s.vaultBeacon, _salt(productId, t, KIND_VAULT));
            IShareToken(share).initialize(P.shareNames[t], P.shareSymbols[t], dec, address(this), address(this));
            IVaultInit(vault).initialize(t, asset, share, address(this));
            if (s.whitelistHook != address(0)) {
                IShareToken(share).setHook(s.whitelistHook);
                IShareVaultLink(s.whitelistHook).setShareVault(share, vault);
            }
            P.vaultOf[t] = vault;
            s.vaultInfo[vault] = ManagerStorage.VaultInfo(productId, t, true);
            s.vaultOfShare[share] = vault;
            IShareToken(share).notifyVaultUpdate(asset, vault);
            (vaults[t], shares[t]) = (vault, share);
        }
        address mc = _create(s.mcAdapterBeacon, _salt(productId, 0, KIND_MC_ADAPTER));
        IMcAdapterInit(mc).initialize(asset, s.localChainId, address(this));
        // initial allocation sent with the config (if none, set later by ALLOCATION_SYNC)
        if (P.initAdapters.length > 0) IMcAdapterInit(mc).syncAllocation(1, P.initAdapters, P.initWeights);
        P.mcAdapter = mc;
        P.status = ManagerStorage.STATUS_DEPLOYED;
        emit ProductDeployed(productId, vaults, shares, mc);
        // Deployment acknowledgement: the hub checks the addresses against its predictions and marks this chain active.
        // Paid from the minimum transfer amount that came with the config message (this product's feeTank).
        _toHub(productId, MsgCodec.encodeProductDeployed(productId, vaults, shares, mc), 0);
    }

    /// @notice Tops up a product's feeTank (anyone may call). Only this product's message minimum transfers are paid from it.
    ///         Also accepted for CONFIGURED products, so a deployment blocked by NoFeeTank (the acknowledgement's
    ///         minimum transfer not covered) can be unblocked.
    /// @dev There is no withdrawal path.
    function fundFeeTank(uint64 productId, uint256 amount) external nonReentrant {
        if (_s().products[productId].status == ManagerStorage.STATUS_NONE) revert BadProductStatus(productId, ManagerStorage.STATUS_NONE);
        _s().cccpAsset.safeTransferFrom(msg.sender, address(this), amount); // feeTank is held in the CCCP token
        _tankIn(productId, amount);
        emit FeeTankFunded(productId, msg.sender, amount);
    }

    /// @notice Predicts deployment addresses before deployment. kind 1 = vault, 2 = share, 3 = MultichainAdapter (tranche 0).
    function predict(uint64 productId, uint8 tranche, uint8 kind) external view returns (address) {
        ManagerStorage.Layout storage s = _s();
        address beacon = kind == KIND_VAULT ? s.vaultBeacon : kind == KIND_SHARE ? s.shareBeacon : s.mcAdapterBeacon;
        bytes32 h = keccak256(abi.encodePacked(type(BeaconProxy).creationCode, abi.encode(beacon, bytes(""))));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), _salt(productId, tranche, kind), h)))));
    }

    function _create(address beacon, bytes32 salt) internal returns (address) {
        return address(new BeaconProxy{ salt: salt }(beacon, ""));
    }

    function _salt(uint64 productId, uint8 tranche, uint8 kind) internal pure returns (bytes32) {
        return keccak256(abi.encode(productId, tranche, kind));
    }
}
