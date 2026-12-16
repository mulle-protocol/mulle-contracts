// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { SettleApplyLib } from "../../../libraries/SettleApplyLib.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { ManagerBase } from "../ManagerBase.sol";
import { ManagerStorage } from "../ManagerStorage.sol";

/// @title  ManagerViewFacet
/// @notice Read-only views of the spoke Manager: global wiring and per-product state.

contract ManagerViewFacet is ManagerBase {
    struct ProductView {
        uint8   status;        // 0 none, 1 configured (awaiting deployment), 2 deployed
        uint8   trancheCount;
        bool    paused;
        address mcAdapter;
        uint256 minRequest;
        uint256 poolCash;
        uint256 owedAssets;
        uint256 payoutReserve;
        uint256 depositHold;
        uint256 payoutAvail;
        uint256 moveOutCum;
        uint256 moveInCum;
        uint256 latestCollectSid;
        uint256 feeTank;
        uint256 refundOwed;    // refunded deposits awaiting claimRefund; appended at the end, so decoders of the old 14 fields still read it
    }

    /// @notice Maximum amount (in assets) of one request. 0 = no limit. The minimum is product().minRequest.
    function maxRequest(uint64 productId) external view returns (uint256) { return _s().products[productId].maxRequest; }

    function product(uint64 productId) external view returns (ProductView memory v) {
        ManagerStorage.Product storage P = _s().products[productId];
        v = ProductView(P.status, P.trancheCount, P.paused, P.mcAdapter, P.minRequest, P.poolCash, P.owedAssets,
            P.payoutReserve, P.depositHold, P.payoutAvail, P.moveOutCum, P.moveInCum, P.latestCollectSid, P.feeTank, P.refundOwed);
    }

    /// @return collected      COLLECT received for this round; respond() may be attempted (see respondGate for the gate)
    /// @return respChunkCount Response chunks fixed by respond for the current attempt (0 = not yet responded, or a new attempt needs rebuilding)
    /// @return respSentBits   Response sent bitmap (respond sends all chunks in one tx, so all bits once fixed)
    function respondProgress(uint64 productId, uint256 settlementId)
        external view returns (bool collected, uint256 respChunkCount, uint256 respSentBits)
    {
        ManagerStorage.Product storage P = _s().products[productId];
        ManagerStorage.CollectReq storage c = P.collectReq[settlementId];
        if (c.builtAttempt != c.attempt) return (P.collected[settlementId], 0, 0);
        uint256 n = P.respHash[settlementId].length;
        return (P.collected[settlementId], n, (uint256(1) << n) - 1);
    }

    /// @notice respond gate: ready when ROUTEs received >= required and all chunk bits of the last FINALIZE round (finSid, 0 = none) are set.
    function respondGate(uint64 productId, uint256 settlementId)
        external view returns (bool ready, uint64 attempt, uint256 routesIn, uint256 routesRequired, uint256 finSid, uint32 finChunks, uint256 finBits)
    {
        ManagerStorage.Product storage P = _s().products[productId];
        ManagerStorage.CollectReq storage c = P.collectReq[settlementId];
        finBits = P.finApplied[c.finSid];
        ready = P.routesIn >= c.routes && (c.finSid == 0 || finBits == (uint256(1) << c.finChunks) - 1);
        return (ready, c.attempt, P.routesIn, c.routes, c.finSid, c.finChunks, finBits);
    }
    function isKeeper(address k) external view returns (bool) { return _s().keepers[k]; }
    /// @notice Cumulative per-partner payout amounts (JR shares) on the fee chain, summed from FINALIZE chunk 0 each round.
    ///         Read by PartnerFeeSplitter.
    function partnerPayouts(uint64 productId) external view returns (address[] memory partners, uint256[] memory cumulative) {
        ManagerStorage.Product storage P = _s().products[productId];
        partners = P.payoutPartners;
        cumulative = new uint256[](partners.length);
        for (uint256 i = 0; i < partners.length; i++) cumulative[i] = P.partnerPayoutCum[partners[i]];
    }
    /// @notice Partner volumes on this chain: supply of the PartnerShareTokens registered on each tranche vault
    ///         (TrancheVault.partnerUnits), sent by respond in the last RESPONSE chunk. Row = (partner,
    ///         MsgCodec.partnerRow(tranche, supply)), one per partner and tranche (a partner's tokens on one vault are summed).
    ///         Zero supply and values above uint128 (which would overlap the tranche bits) are omitted. No price is applied;
    ///         the hub values them at the settlement price. Vaults without partnerUnits or whose call fails are skipped.
    function partnerVolumes(uint64 productId) external view returns (bytes32[] memory partners, uint256[] memory rows) {
        ManagerStorage.Product storage s = _s().products[productId];
        uint8 tc = s.trancheCount;
        address[][] memory ps = new address[][](tc);
        uint256[][] memory us = new uint256[][](tc);
        uint256 cap;
        for (uint8 t = 0; t < tc; t++) {
            (bool ok, bytes memory ret) = s.vaultOf[t].staticcall(abi.encodeWithSignature("partnerUnits()"));
            if (ok) { (ps[t], us[t]) = abi.decode(ret, (address[], uint256[])); cap += ps[t].length; }
        }
        partners = new bytes32[](cap);
        rows = new uint256[](cap);
        uint256 n;
        for (uint8 t = 0; t < tc; t++) {
            uint256 from = n; // first row of this tranche
            for (uint256 i = 0; i < ps[t].length; i++) {
                if (us[t][i] == 0 || us[t][i] > type(uint128).max) continue;
                bytes32 p = bytes32(uint256(uint160(ps[t][i])));
                uint256 k = from;
                while (k < n && partners[k] != p) k++;
                if (k < n) { rows[k] += us[t][i]; continue; }
                partners[n] = p;
                rows[n++] = MsgCodec.partnerRow(t, us[t][i]);
            }
        }
        assembly { mstore(partners, n) mstore(rows, n) }
    }
    /// @notice Whether a ROUTE sequence number has been applied; lets a keeper find missing ones for the hub's retryRoute.
    function routeSeen(uint64 productId, uint256 seq) external view returns (bool) {
        return _s().products[productId].routeSeen[seq >> 8] & (uint256(1) << (seq & 255)) != 0;
    }

    function vaultOf(uint64 productId, uint8 tranche) external view returns (address) { return _s().products[productId].vaultOf[tranche]; }
    function lastSharePrice(uint64 productId, uint8 tranche) external view returns (uint256) { return _s().products[productId].lastSharePrice[tranche]; }
    /// @notice Deposit gate: seeded, hub gate received, JR-loss halt, and remaining rated deposit cap on this chain.
    function depositGate(uint64 productId) external view returns (bool seeded, bool gateSet, bool halted, uint256 seniorCap) {
        ManagerStorage.Product storage P = _s().products[productId];
        return (P.seeded, P.gateSet, P.depositsHalted, P.seniorCap);
    }
    function vaultInfo(address vault) external view returns (ManagerStorage.VaultInfo memory) { return _s().vaultInfo[vault]; }
    function vaultOfShare(address share) external view returns (address) { return _s().vaultOfShare[share]; }
    function reqOf(bytes32 requestId) external view returns (SettleApplyLib.Req memory) { return _s().reqOf[requestId]; }
    function whitelistNonceOf(address vault, address who) external view returns (uint256) { return _s().whitelistNonceOf[vault][who]; }

    // ── global ──
    function asset() external view returns (address) { return _s().asset; }
    /// @notice The product's asset: the CCCP token for CCCP-bridged products, otherwise the base asset (asset()).
    function productAsset(uint64 productId) external view returns (address) { return _assetOf(_s().products[productId]); }
    /// @notice Sum of product poolCash per asset (surplus = balance - this - total feeTank when the asset is the CCCP token).
    function cashTotalOf(address token) external view returns (uint256) { return _s().cashTotalOf[token]; }
    function cccpAsset() external view returns (address) { return address(_s().cccpAsset); }
    function localChainId() external view returns (uint64) { return _s().localChainId; }
    function hubChainId() external view returns (uint64) { return _s().hubChainId; }
    function hubOrchestrator() external view returns (address) { return _s().hubOrchestrator; }
    function paused() external view returns (bool) { return _s().paused; }
    function guardian() external view returns (address) { return _s().guardian; }
    function cashTotal() external view returns (uint256) { return _s().cashTotal; }
    function feeTankTotal() external view returns (uint256) { return _s().feeTankTotal; }
    function cccpAdmin() external view returns (address) { return _s().cccpAdmin; }
    function beacons() external view returns (address vaultBeacon, address shareBeacon, address mcAdapterBeacon) {
        return (_s().vaultBeacon, _s().shareBeacon, _s().mcAdapterBeacon);
    }
    function hooks() external view returns (address whitelistHook, address feeSponsorHook) {
        return (_s().whitelistHook, _s().feeSponsorHook);
    }
    function routeOf(uint64 dstChainId) external view returns (ManagerStorage.Route memory) { return _s().routeOf[dstChainId]; }
    function cctpChain(uint64 chainId) external view returns (ManagerStorage.CctpChain memory) { return _s().cctpChains[chainId]; }
    function cctpConfig() external view returns (address tokenMessenger, address messageTransmitter) { return (_s().tokenMessenger, _s().messageTransmitter); }
}
