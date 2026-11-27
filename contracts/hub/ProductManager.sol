// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

import { ITranchePermissionsU } from "../interfaces/ITranchePermissionsU.sol";
import { ValuationStorage } from "./diamond/ValuationStorage.sol";

interface IValuationForPM {
    function checkCuratorTransfer(uint64 productId, address to) external;
    function vaultOf(uint64 pid, uint64 chainId, uint8 tranche) external view returns (bytes32);
    function palletPermissions() external view returns (address);
    function productChains(uint64 pid) external view returns (ValuationStorage.ChainCfg[] memory);
    function isAdapterOnly(uint64 pid, uint64 chainId) external view returns (bool);
    function trancheCount(uint64 pid) external view returns (uint8);
    function curatorTerms(uint64 pid) external view returns (uint32 timelock, uint16 mgmtFeeBps, uint16 perfFeeBps, address feeRecipient, uint256 jrHwm);
    function ratedFees(uint64 pid, uint8 t) external view returns (uint16 mgmtFeeBps, uint16 perfFeeBps, uint256 feeHwm);
    function spokeChain(uint64 chainId) external view returns (ValuationStorage.SpokeChain memory);
    function feeRecipient32(uint64 pid) external view returns (bytes32);
    function protocolFee() external view returns (uint16 shareBps, address recipient);
    function protocolFeeRecipientOf(uint64 chainId) external view returns (bytes32);
}

/// @title  ProductManager
/// @notice Per-product curator contract on the hub, deployed as a BeaconProxy when a product is created.
///         In Valuation, this contract's address is the product's curator. It forwards calldata from its owner (the
///         product creator) to Valuation unchanged. This is safe because Valuation's curator functions check that the
///         caller is that product's curator, so other products cannot be affected; Valuation also applies timelocks
///         to risky changes based on the forwarded calldata.
///         For permissionless products (prefix 4) this contract is the pallet ProductAdmin, so it writes the investor
///         whitelist directly (Valuation, as Factory, can only call set_*).
///         Transferring ownership changes the curator and therefore goes through the Valuation timelock
///         (queue checkCuratorTransfer first).
contract ProductManager is Initializable {
    address public valuation;
    uint64 public productId;
    address public owner;
    /// @notice Whitelist-only key: may only grant via setInvestor (no revoke, execute, fees or ownership transfer).
    ///         0 = owner only. Lets an online service hold a key separate from the owner. Revoking also blocks
    ///         redemptions, so only the owner may revoke. Reset to 0 on ownership transfer.
    address public investorManager;
    /// @notice keccak256(chainId, tranche, who) => revoked by the owner. investorManager cannot re-grant a flagged
    ///         address, so a leaked investorManager key cannot undo an owner revoke. Cleared when the owner grants again.
    mapping(bytes32 => bool) public revokedByOwner;

    event Executed(bytes4 indexed selector, bytes data);
    event InvestorSet(uint64 indexed productId, uint64 indexed chainId, bytes32 vault, bytes32 indexed who, bool grant);
    event OwnershipTransferred(address indexed from, address indexed to);
    event InvestorManagerSet(address indexed manager);
    error NotOwner();
    error ZeroAddress();
    error BadTranche();
    error WrongFeeChainVm(); // use setFees32 if the fee chain is SVM, setFees if EVM
    error RevokedByOwner();  // investorManager cannot re-grant an address the owner revoked

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); }

    function initialize(address valuation_, uint64 productId_, address owner_) external initializer {
        if (valuation_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        (valuation, productId, owner) = (valuation_, productId_, owner_);
        emit OwnershipTransferred(address(0), owner_);
    }

    /// @notice Forwards a call to Valuation (curator functions such as setChainAdapters, setFees, queueChange). Bubbles up reverts.
    function execute(bytes calldata data) external onlyOwner returns (bytes memory ret) {
        ret = _call(data);
    }

    /// @notice Sets fees and whitelists the recipient on the fee chain's vaults. Fee shares are held by that chain's
    ///         Manager and sent to the recipient by claimFeeShares, which the share transfer hook blocks unless the
    ///         recipient is whitelisted. For a timelocked increase, queue the same Valuation setFees calldata first via
    ///         execute(queueChange). Recipient 0 is rejected: Valuation would then use the curator (this hub address),
    ///         which cannot claim on a spoke. The previous recipient stays whitelisted (it may still have unclaimed shares).
    function setFees(uint16 mgmtFeeBps, uint16 perfFeeBps, address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        IValuationForPM v = IValuationForPM(valuation);
        (bool svm, uint64 c) = _feeChainVm(v);
        if (svm) revert WrongFeeChainVm(); // an EVM address is unusable on an SVM vault; use setFees32
        _call(abi.encodeWithSignature("setFees(uint64,uint16,uint16,address)", productId, mgmtFeeBps, perfFeeBps, recipient));
        _grantFeeRecipients(v, c, bytes32(uint256(uint160(recipient))));
    }

    /// @notice Sets fees for a product whose fee chain is SVM. The recipient is a 32-byte account (setFeeRecipient32)
    ///         and the address recipient in Valuation is 0. Whitelisting uses the same setInvestor path as EVM.
    ///         For an increase, queue the setFees calldata via queueChange first.
    function setFees32(uint16 mgmtFeeBps, uint16 perfFeeBps, bytes32 recipient) external onlyOwner {
        if (recipient == bytes32(0)) revert ZeroAddress();
        IValuationForPM v = IValuationForPM(valuation);
        (bool svm, uint64 c) = _feeChainVm(v);
        if (!svm) revert WrongFeeChainVm();
        _call(abi.encodeWithSignature("setFeeRecipient32(uint64,bytes32)", productId, recipient));
        _call(abi.encodeWithSignature("setFees(uint64,uint16,uint16,address)", productId, mgmtFeeBps, perfFeeBps, address(0)));
        _grantFeeRecipients(v, c, recipient);
    }

    /// @dev Whitelists the fee share recipients (curator and protocol) on the fee chain's JR vault and on every rated
    ///      vault with non-zero fees. Without this, fee shares cannot be withdrawn on the spoke.
    function _grantFeeRecipients(IValuationForPM v, uint64 c, bytes32 who) internal {
        uint8 jr = v.trancheCount(productId) - 1;
        bytes32 prot = _protocolTo(v, c);
        _setInvestor(c, jr, who, true);
        if (prot != 0) _setInvestor(c, jr, prot, true);
        for (uint8 t = 0; t < jr; t++) {
            (uint16 m, uint16 pf, ) = v.ratedFees(productId, t);
            if (m == 0 && pf == 0) continue;
            _setInvestor(c, t, who, true);
            if (prot != 0) _setInvestor(c, t, prot, true);
        }
    }

    /// @dev Whether the fee chain is SVM. Same rule as ValuationBase._svmFeeChain.
    function _feeChainVm(IValuationForPM v) internal view returns (bool svm, uint64 c) {
        c = _feeChain(v);
        svm = v.spokeChain(c).vm == ValuationStorage.VM_SVM;
    }

    /// @dev Protocol fee recipient: the chain's 32-byte account for an SVM fee chain, else protocolFee's address. 0 = none.
    function _protocolTo(IValuationForPM v, uint64 c) internal view returns (bytes32) {
        if (v.spokeChain(c).vm == ValuationStorage.VM_SVM) return v.protocolFeeRecipientOf(c);
        (, address r) = v.protocolFee();
        return bytes32(uint256(uint160(r)));
    }

    /// @notice Sets fees for a rated tranche and whitelists the current recipient on that tranche's fee chain vault
    ///         (same reason as setFees). The recipient must already be set via setFees; non-zero fees with no recipient
    ///         revert. For an increase, queue first via queueChange.
    function setRatedFees(uint8 tranche, uint16 mgmtFeeBps, uint16 perfFeeBps) external onlyOwner {
        IValuationForPM v = IValuationForPM(valuation);
        (bool svm, uint64 c) = _feeChainVm(v);
        bytes32 who;
        if (svm) who = v.feeRecipient32(productId);
        else { (, , , address recipient, ) = v.curatorTerms(productId); who = bytes32(uint256(uint160(recipient))); }
        if (who == 0 && (mgmtFeeBps > 0 || perfFeeBps > 0)) revert ZeroAddress();
        _call(abi.encodeWithSignature("setRatedFees(uint64,uint8,uint16,uint16)", productId, tranche, mgmtFeeBps, perfFeeBps));
        if (who != 0) {
            _setInvestor(c, tranche, who, true);
            bytes32 prot = _protocolTo(v, c);
            if (prot != 0) _setInvestor(c, tranche, prot, true);
        }
    }

    /// @notice Grants or revokes an investor immediately; the permissions precompile propagates it to that chain's
    ///         Manager via the Orchestrator. Grant: owner or investorManager. Revoke: owner only. An address revoked by
    ///         the owner can only be re-granted by the owner.
    function setInvestor(uint64 chainId, uint8 tranche, bytes32 who, bool grant) external {
        bool byOwner = msg.sender == owner;
        if (!byOwner && !(grant && msg.sender == investorManager)) revert NotOwner(); // msg.sender is never 0, so investorManager == 0 never matches
        bytes32 key = keccak256(abi.encode(chainId, tranche, who));
        if (byOwner) revokedByOwner[key] = !grant;
        else if (revokedByOwner[key]) revert RevokedByOwner();
        _setInvestor(chainId, tranche, who, grant);
    }

    /// @notice Sets the whitelist-only key (0 clears it).
    function setInvestorManager(address manager) external onlyOwner {
        investorManager = manager;
        emit InvestorManagerSet(manager);
    }

    function _setInvestor(uint64 chainId, uint8 tranche, bytes32 who, bool grant) internal {
        IValuationForPM v = IValuationForPM(valuation);
        bytes32 vault = v.vaultOf(productId, chainId, tranche);
        if (vault == bytes32(0)) revert BadTranche();
        ITranchePermissionsU p = ITranchePermissionsU(v.palletPermissions());
        ITranchePermissionsU.VaultInput memory vi = ITranchePermissionsU.VaultInput(chainId, vault);
        // Skip if already in the target state, so repeated calls cannot generate WHITELIST messages that drain the shared FeeSponsorHook.
        if (p.is_tranche_investor(productId, vi, who) == grant) return;
        if (grant) p.grant_tranche_investor(productId, vi, who);
        else p.revoke_tranche_investor(productId, vi, who);
        emit InvestorSet(productId, chainId, vault, who, grant);
    }

    function _call(bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = valuation.call(data);
        if (!ok) assembly { revert(add(ret, 0x20), mload(ret)) }
        emit Executed(bytes4(data), data);
    }

    /// @dev Fee chain: first chain with vaults. Same rule as Valuation._feeChain.
    function _feeChain(IValuationForPM v) internal view returns (uint64) {
        ValuationStorage.ChainCfg[] memory cs = v.productChains(productId);
        for (uint256 i = 0; i < cs.length; i++) if (!v.isAdapterOnly(productId, cs[i].chainId)) return cs[i].chainId;
        revert BadTranche();
    }

    function transferOwnership(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IValuationForPM(valuation).checkCuratorTransfer(productId, to);
        emit OwnershipTransferred(owner, to);
        owner = to;
        if (investorManager != address(0)) { investorManager = address(0); emit InvestorManagerSet(address(0)); }
    }
}
