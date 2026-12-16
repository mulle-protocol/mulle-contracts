// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ITrancheSystemU } from "../../interfaces/ITrancheSystemU.sol";
import { Addr32 } from "../../libraries/Addr32.sol";
import { ValuationStorage } from "./ValuationStorage.sol";
import { ValuationBase } from "./ValuationBase.sol";
import { MsgCodec } from "../../MsgCodec.sol";
import { ISvmPda, SVM_PDA_ADDRESS } from "../../interfaces/ISvmPda.sol";

/// @title  PalletSync
/// @notice Converts product configuration into pallet (0x600) inputs. Valuation is the source of truth; the pallet
///         keeps a record. Used by both product creation and curator configuration changes.
abstract contract PalletSync is ValuationBase {
    uint8 internal constant SOURCE_ONCHAIN = 1;

    function _palletTranches(uint64 pid) internal view returns (ITrancheSystemU.TrancheInput[] memory out) {
        ValuationStorage.Product storage P = _s().products[pid];
        uint8 n = P.trancheCount;
        out = new ITrancheSystemU.TrancheInput[](_vaultChainCount(P) * n);
        uint256 k;
        for (uint256 i = 0; i < P.chains.length; i++) {
            if (P.adapterOnly[P.chains[i].chainId]) continue; // adapter-only chain: no pallet tranches (Manager and adapters only)
            for (uint8 t = 0; t < n; t++) out[k++] = _palletTranche(pid, P, P.chains[i].chainId, t);
        }
    }

    /// @dev Pallet input for tranche t on chain c; shared by product creation and chain add/cancel (set_tranche).
    function _palletTranche(uint64 pid, ValuationStorage.Product storage P, uint64 c, uint8 t) internal view returns (ITrancheSystemU.TrancheInput memory) {
        ValuationStorage.SpokeChain storage sc = _s().spokeChains[c];
        return ITrancheSystemU.TrancheInput({
            tranche_type: P.tr[t].trancheType,
            apr: P.tr[t].apr,
            vault: ITrancheSystemU.VaultInput(c, P.vaultOf[c][t]),
            asset: P.assetOf[c] != bytes32(0) ? P.assetOf[c] : P.bridge == MsgCodec.BRIDGE_CCCP && sc.cccpAsset != bytes32(0) ? sc.cccpAsset : sc.asset,
            shares: _shareOf(pid, c, t),
            priority: t
        });
    }

    function _vaultChainCount(ValuationStorage.Product storage P) internal view returns (uint256 m) {
        for (uint256 i = 0; i < P.chains.length; i++) if (!P.adapterOnly[P.chains[i].chainId]) m++;
    }

    function _palletAdapters(uint64 pid) internal view returns (ITrancheSystemU.MultichainAdapterInput[] memory out) {
        ValuationStorage.Product storage P = _s().products[pid];
        uint256 n;
        for (uint256 i = 0; i < P.chains.length; i++) if (!_vaultOnly(P.chains[i])) n++;
        out = new ITrancheSystemU.MultichainAdapterInput[](n);
        uint256 k;
        for (uint256 i = 0; i < P.chains.length; i++) {
            ValuationStorage.ChainCfg storage cc = P.chains[i];
            if (_vaultOnly(cc)) continue; // vault-only chains are not in the pallet adapter list
            ITrancheSystemU.AdapterInput[] memory srcs = new ITrancheSystemU.AdapterInput[](cc.adapters.length);
            for (uint256 j = 0; j < srcs.length; j++) {
                srcs[j] = ITrancheSystemU.AdapterInput({
                    source_type: SOURCE_ONCHAIN,
                    source_address: cc.adapters[j],
                    weightBps: cc.adapterWeights[j],
                    borrower: bytes32(0),
                    collaterals: new ITrancheSystemU.CollateralInput[](0)
                });
            }
            out[k++] = ITrancheSystemU.MultichainAdapterInput(cc.mcAdapter, cc.chainId, cc.weightBps, srcs);
        }
    }

    function _palletManagers(uint64 pid) internal view returns (ITrancheSystemU.MultichainTrancheManagerInput[] memory out) {
        ValuationStorage.Product storage P = _s().products[pid];
        out = new ITrancheSystemU.MultichainTrancheManagerInput[](P.chains.length);
        for (uint256 i = 0; i < P.chains.length; i++) {
            uint64 c = P.chains[i].chainId;
            out[i] = ITrancheSystemU.MultichainTrancheManagerInput(c, _s().spokeChains[c].manager);
        }
    }

    /// @dev Sends PRODUCT_CONFIG to one chain; used by product creation (RegistryFacet) and chain add (ChainAdminFacet).
    function _sendConfig(uint64 pid, ValuationStorage.Product storage P, ValuationStorage.ChainCfg storage cc, uint256 minRequest,
        string[] memory names, string[] memory symbols) internal
    {
        // Adapter-only chains get 0 tranches, so the spoke deploys only the MultichainAdapter.
        bytes memory m = !P.adapterOnly[cc.chainId]
            ? MsgCodec.encodeProductConfig(pid, P.trancheCount, minRequest, cc.adapters, cc.adapterWeights, names, symbols, P.bridge, P.assetOf[cc.chainId])
            : MsgCodec.encodeProductConfig(pid, 0, 0, cc.adapters, cc.adapterWeights, new string[](0), new string[](0), P.bridge, P.assetOf[cc.chainId]);
        // Chain added to a running product (ChainAdminFacet sets pendingChain first): mark it so the spoke rejects
        // user deposits until its first COLLECT.
        if (P.pendingChain == cc.chainId) m = MsgCodec.markAddedChain(m);
        _sendTo(pid, cc.chainId, _s().spokeChains[cc.chainId].ackCarrier, m);
    }

    // ── Spoke Manager CREATE2 address prediction for EVM spokes (same formula as the spoke ProductFacet) ──
    uint8 internal constant KIND_VAULT = 1;
    uint8 internal constant KIND_SHARE = 2;
    uint8 internal constant KIND_MC_ADAPTER = 3;

    function _predict(uint64 chainId, uint64 pid, uint8 tranche, uint8 kind) internal view returns (address) {
        ValuationStorage.SpokeChain storage sc = _s().spokeChains[chainId];
        bytes32 h = kind == KIND_VAULT ? sc.vaultInitHash : kind == KIND_SHARE ? sc.shareInitHash : sc.mcInitHash;
        bytes32 salt = keccak256(abi.encode(pid, tranche, kind));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), Addr32.toEvm(sc.manager), salt, h)))));
    }
    /// @dev Predicts a spoke product address. EVM: CREATE2 (`_predict`). SVM: a precompile derives the program address
    ///      from the program id (`sc.manager`) and seeds, which must match the spoke program: vault
    ///      ["tranche", pid u64 big-endian, t u8], share ["share", pid, t], multichain adapter state ["mc", pid].
    function _predict32(uint64 chainId, uint64 pid, uint8 tranche, uint8 kind) internal view returns (bytes32) {
        ValuationStorage.SpokeChain storage sc = _s().spokeChains[chainId];
        if (sc.vm != ValuationStorage.VM_SVM) return Addr32.from(_predict(chainId, pid, tranche, kind));
        bytes[] memory seeds = new bytes[](kind == KIND_MC_ADAPTER ? 2 : 3);
        seeds[0] = kind == KIND_VAULT ? bytes("tranche") : kind == KIND_SHARE ? bytes("share") : bytes("mc");
        seeds[1] = abi.encodePacked(pid);
        if (kind != KIND_MC_ADAPTER) seeds[2] = abi.encodePacked(tranche);
        (bytes32 a, ) = ISvmPda(SVM_PDA_ADDRESS).derive_pda(sc.manager, seeds);
        return a;
    }
    function _shareOf(uint64 pid, uint64 chainId, uint8 t) internal view returns (bytes32) { return _predict32(chainId, pid, t, KIND_SHARE); }
    /// @dev Product authority PDA of an SVM spoke ["auth", pid u64 BE]: the controller of a Solana seed request (`seed_tranche`).
    function _svmAuth32(uint64 chainId, uint64 pid) internal view returns (bytes32 a) {
        bytes[] memory seeds = new bytes[](2);
        seeds[0] = bytes("auth");
        seeds[1] = abi.encodePacked(pid);
        (a, ) = ISvmPda(SVM_PDA_ADDRESS).derive_pda(_s().spokeChains[chainId].manager, seeds);
    }
}
