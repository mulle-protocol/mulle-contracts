// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

/// @dev Dojang KYC registry: whether an address is verified by a given attesterId.
interface IDojangKyc { function isVerified(address addr, bytes32 attesterId) external view returns (bool); }
interface IVaultManagerOf { function manager() external view returns (address); }

/// @title  InvestorGate
/// @notice Eligibility check for vault requests. One per chain, behind an ERC-1967 proxy. Vaults call
///         check(who, action, data) on every request. A request passes if one of these holds:
///         1. `data` is non-empty and carries a partner signature (EIP-712 Investor). If the recovered key is a
///            registered partner key, the partner address is returned; the vault compares it with the contract
///            the request came through (TrancheVault._gate). Unregistered keys revert with BadAttester.
///            `expiry` is the signature's validity limit (compared to block.timestamp) and `nonce` is single-use.
///            `action` is the signature's purpose (ACTION_DEPOSIT or ACTION_REDEEM); if it differs from the
///            purpose the vault passes, AttestationMismatch, so a redeem signature cannot be used to deposit.
///         2. The operator whitelist allowed[vault][who] (wallets that completed KYC separately). Partner = 0.
///         3. The vault has a Dojang registry set and IDojangKyc.isVerified(who, attesterId) is true. Partner = 0.
///         Cases 2 and 3 let 3-argument ERC-7540 requests pass without a signature. Otherwise NotAllowed.
///         There is no global key; the protocol's own frontend is also registered as a partner key. If that
///         partner is set as directPartner, direct vault requests pass only with that partner's signature, and
///         requests through a PartnerShareToken pass only with that token's partner's signature.
///         Only enabled vaults may call check, so nobody can submit someone else's signature to consume its nonce.
///         Signature format: domain {name "Mulle InvestorGate", version "1", chainId, verifyingContract = this gate},
///         Investor(address vault,address investor,uint8 action,uint64 expiry,bytes32 nonce).
///         data = abi.encode(Attestation, bytes sig).
contract InvestorGate is Initializable {
    bytes32 private constant DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("Mulle InvestorGate");
    bytes32 private constant VERSION_HASH = keccak256("1");
    bytes32 public constant INVESTOR_TYPEHASH = keccak256("Investor(address vault,address investor,uint8 action,uint64 expiry,bytes32 nonce)");
    uint8 public constant ACTION_DEPOSIT = 0; // requestDeposit; signed for the controller
    uint8 public constant ACTION_REDEEM = 1;  // requestRedeem; signed for the owner

    struct Attestation { address vault; address investor; uint8 action; uint64 expiry; bytes32 nonce; }
    struct VaultCfg { bool enabled; address dojang; bytes32 attesterId; } // dojang 0 = no Dojang check

    address public owner;
    address public pendingOwner;
    /// @dev Marks used nonces, for lookup only (whether an issued signature has been used). Rejection uses the per-key nonceUsedBy.
    mapping(bytes32 nonce => bool) public usedNonce;
    mapping(address vault => VaultCfg) public vaultCfg;
    mapping(address vault => mapping(address who => bool)) public allowed;
    mapping(address signer => address partner) public partnerOfKey; // signing key => partner address (fee and accounting key, same on all chains); 0 = not registered
    address public directPartner; // partner allowed for signed requests made directly on a vault (the protocol frontend); 0 = not checked
    /// @dev keccak256(abi.encode(signingKey, nonce)) => used. Nonces are tracked per signing key; a single gate-wide
    ///      set would let one partner key use a nonce first and make another partner's request fail.
    mapping(bytes32 => bool) public nonceUsedBy;

    event VaultSet(address indexed vault, bool enabled, address dojang, bytes32 attesterId);
    event PartnerKeySet(address indexed signer, address indexed partner);
    event DirectPartnerSet(address indexed partner);
    event AllowedSet(address indexed vault, address indexed who, bool ok);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error ZeroAddress();
    error NotVault();            // caller is not an enabled vault
    error NotAllowed(address who); // no signature and not in the whitelist or Dojang
    error AttestationMismatch(); // signed vault, investor or action differs from the request
    error AttestationExpired();
    error NonceUsed();
    error BadAttester();         // signing key is not a registered partner key
    error NotManager();          // caller is not the vault's Manager

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); }

    function initialize(address owner_) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    // ── check (called by vaults) ──
    /// @param action Request purpose (ACTION_DEPOSIT or ACTION_REDEEM). Checked only for signatures; whitelist and Dojang pass for any purpose.
    /// @return partner The signing key's partner for signed requests; 0 for whitelist or Dojang.
    function check(address who, uint8 action, bytes calldata data) external returns (address partner) {
        VaultCfg storage c = vaultCfg[msg.sender];
        if (!c.enabled) revert NotVault();
        if (data.length != 0) return _attest(msg.sender, who, action, data);
        if (allowed[msg.sender][who]) return address(0);
        if (c.dojang != address(0) && IDojangKyc(c.dojang).isVerified(who, c.attesterId)) return address(0);
        revert NotAllowed(who);
    }

    /// @notice True if `who` passes without a signature (whitelist or Dojang). Lets clients decide whether to request a signature.
    function isAllowed(address vault, address who) external view returns (bool) {
        VaultCfg storage c = vaultCfg[vault];
        if (!c.enabled) return false;
        if (allowed[vault][who]) return true;
        return c.dojang != address(0) && IDojangKyc(c.dojang).isVerified(who, c.attesterId);
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function _attest(address vault, address who, uint8 action, bytes calldata data) private returns (address partner) {
        (Attestation memory a, bytes memory sig) = abi.decode(data, (Attestation, bytes));
        if (a.vault != vault || a.investor != who || a.action != action) revert AttestationMismatch();
        if (block.timestamp > a.expiry) revert AttestationExpired();
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), keccak256(abi.encode(INVESTOR_TYPEHASH, a.vault, a.investor, a.action, a.expiry, a.nonce))));
        address signer = ECDSA.recover(digest, sig);
        partner = partnerOfKey[signer];
        if (partner == address(0)) revert BadAttester();
        bytes32 k = keccak256(abi.encode(signer, a.nonce));
        if (nonceUsedBy[k]) revert NonceUsed();
        nonceUsedBy[k] = true;
        usedNonce[a.nonce] = true; // lookup only; not used for rejection
    }

    // ── admin ──
    /// @notice Registers a vault and its Dojang settings. With enabled=false the vault gets NotVault from check
    ///         (the vault's own gate should then also be 0).
    function setVault(address vault, bool enabled, address dojang, bytes32 attesterId) external onlyOwner {
        if (vault == address(0)) revert ZeroAddress();
        vaultCfg[vault] = VaultCfg(enabled, dojang, attesterId);
        emit VaultSet(vault, enabled, dojang, attesterId);
    }

    /// @notice Registers a partner signing key. partner 0 removes it, invalidating its unexpired signatures at once.
    ///         A partner may have several keys.
    function setPartnerKey(address signer, address partner) external onlyOwner {
        if (signer == address(0)) revert ZeroAddress();
        partnerOfKey[signer] = partner;
        emit PartnerKeySet(signer, partner);
    }

    /// @notice Sets the partner allowed for signed direct vault requests (the protocol frontend's partner address). 0 disables the check.
    function setDirectPartner(address partner) external onlyOwner {
        directPartner = partner;
        emit DirectPartnerSet(partner);
    }

    /// @notice Applies a hub whitelist update (WHITELIST_SYNC). Callable only by the vault's Manager, for enabled vaults.
    ///         The spoke Manager calls this on the vault's gate when no hook is set (same signature as
    ///         VaultWhitelistHook.applyWhitelist). Message ordering (nonce) is checked by the Manager.
    function applyWhitelist(address vault, address who, bool grant) external {
        if (!vaultCfg[vault].enabled) revert NotVault();
        if (msg.sender != IVaultManagerOf(vault).manager()) revert NotManager();
        allowed[vault][who] = grant;
        emit AllowedSet(vault, who, grant);
    }

    function setAllowed(address vault, address[] calldata whos, bool ok) external onlyOwner {
        for (uint256 i = 0; i < whos.length; i++) {
            allowed[vault][whos[i]] = ok;
            emit AllowedSet(vault, whos[i], ok);
        }
    }

    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }
}
