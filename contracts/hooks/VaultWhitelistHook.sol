// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

import { ITransferHook } from "../interfaces/IShareToken.sol";

/// @title  VaultWhitelistHook - per-vault whitelist (spoke copy of the hub whitelist)
/// @notice The registry is `allowed[vault][who]`; one hook per chain covers all tranche vaults, kept separate per vault.
///         When a share token calls checkTransfer, msg.sender (the share) is mapped to its vault and only that vault's
///         entries are checked. The source of truth is the hub TranchePermissions (0x602, per vault); this contract
///         mirrors it, so the key structure is the same. Deployed behind Proxy1967.
contract VaultWhitelistHook is Initializable, ITransferHook {
    uint8 public constant SENDER_NOT_ALLOWED = 1;
    uint8 public constant RECEIVER_NOT_ALLOWED = 2;

    address public owner;
    address public writer; // spoke Manager; applies received WHITELIST messages

    mapping(address vault => mapping(address who => bool)) public allowed; // per-vault registry (same keys as the hub)
    mapping(address share => address vault) public vaultOfShare;           // checkTransfer caller (share) -> vault
    mapping(address => bool) public exempt;                                // system addresses (e.g. Manager escrow); pass for every vault
    address public pendingOwner; // two-step ownership transfer; appended at the end of storage

    event AllowedSet(address indexed vault, address indexed account, bool allowed);
    event ExemptSet(address indexed account, bool exempt);
    event ShareVaultSet(address indexed share, address indexed vault);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error NotWriter();
    error ZeroAddress();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); } // implementation is used only behind Proxy1967

    function initialize(address owner_) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
    }

    // ITransferHook: 0 = allowed. from == 0 is a mint, so only the receiver is checked.
    function checkTransfer(address from, address to, uint256) external view returns (uint8) {
        address vault = vaultOfShare[msg.sender];
        if (from != address(0) && !allowed[vault][from] && !exempt[from]) return SENDER_NOT_ALLOWED;
        if (!allowed[vault][to] && !exempt[to]) return RECEIVER_NOT_ALLOWED;
        return 0;
    }

    function messageFor(uint8 code) external pure returns (string memory) {
        if (code == SENDER_NOT_ALLOWED) return "VaultWhitelistHook: sender not whitelisted";
        if (code == RECEIVER_NOT_ALLOWED) return "VaultWhitelistHook: receiver not whitelisted";
        return "";
    }

    // Applies a propagated WHITELIST grant/revoke for one vault. Writer (Manager) only.
    // Ordering (propagation nonce) is enforced by the writer; the hook records only the final state.
    // The nonce is emitted in Manager.WhitelistApplied in the same transaction, so it is not stored here.
    function applyWhitelist(address vault, address who, bool grant) external {
        if (msg.sender != writer) revert NotWriter();
        allowed[vault][who] = grant;
        emit AllowedSet(vault, who, grant);
    }

    // Registry administration (owner)
    event WriterSet(address writer);
    function setWriter(address w) external onlyOwner { writer = w; emit WriterSet(w); }
    /// @notice Two-step ownership transfer: takes effect only when the new owner calls acceptOwnership (protects against
    ///         a mistyped address). address(0) cancels.
    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }
    /// @dev Owner or writer. The Manager (writer) links share to vault when deploying a product.
    function setShareVault(address share, address vault) external {
        if (msg.sender != owner && msg.sender != writer) revert NotWriter();
        vaultOfShare[share] = vault;
        emit ShareVaultSet(share, vault);
    }
    function setAllowed(address vault, address[] calldata accounts, bool isAllowed) external onlyOwner {
        for (uint256 i; i < accounts.length; i++) {
            allowed[vault][accounts[i]] = isAllowed;
            emit AllowedSet(vault, accounts[i], isAllowed);
        }
    }
    function setExempt(address[] calldata accounts, bool isExempt) external onlyOwner {
        for (uint256 i; i < accounts.length; i++) {
            exempt[accounts[i]] = isExempt;
            emit ExemptSet(accounts[i], isExempt);
        }
    }
}
