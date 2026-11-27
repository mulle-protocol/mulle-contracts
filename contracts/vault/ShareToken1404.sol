// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { ERC1404 } from "./ERC1404.sol";
import { IShareToken, ITransferHook, IERC1404 } from "../interfaces/IShareToken.sol";
import { ITrancheManager } from "../interfaces/ITrancheManager.sol";
import { IERC173 } from "../diamond/interfaces/IERC173.sol";

/// @title  ShareToken1404
/// @notice Default tranche share token: the plain ERC1404 base plus these additions:
///         1. Restriction checks are delegated to a replaceable hook (ITransferHook), e.g. a whitelist, an
///            ERC-3643 verification wrapper or another policy, attached/replaced/removed with setHook.
///            Without a hook, transfers are unrestricted.
///         2. Minting is also checked by the hook (the standard covers only transfer/transferFrom), so shares
///            can be minted only to addresses the hook accepts. Burning is always allowed.
///         3. Only the Manager can mint/burn (settlement). ERC-7575 share side (vault lookup, VaultUpdate).
///         4. ERC-1967 proxy initialize pattern (name/symbol kept in storage).
contract ShareToken1404 is Initializable, ERC1404, IShareToken, IERC165 {
    // Proxy storage. The base ERC20 name/symbol are set in the implementation constructor, so they are overridden here.
    string private _nameStored;
    string private _symbolStored;
    uint8 private _dec;

    address public owner;    // admin: sets hook and manager
    address public manager;  // may mint/burn (settlement)
    ITransferHook public hook; // optional restriction hook; unset = transfers unrestricted

    event ManagerUpdated(address manager);
    event HookUpdated(address hook);
    event NameSymbolSet(string name, string symbol);
    event VaultUpdate(address indexed asset, address vault); // ERC-7575 share-side event

    error NotOwner();
    error NotManager();
    error ZeroAddress();
    error EmptyName();
    error TransferRestricted(uint8 code); // used when a mint is rejected by the hook

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() ERC20("", "") {
        _disableInitializers(); // implementation is used only behind an ERC-1967 proxy
    }

    function initialize(string memory name_, string memory symbol_, uint8 decimals_, address owner_, address manager_)
        external initializer
    {
        if (owner_ == address(0) || manager_ == address(0)) revert ZeroAddress();
        _nameStored = name_;
        _symbolStored = symbol_;
        _dec = decimals_;
        owner = owner_;
        manager = manager_;
    }

    function name() public view override returns (string memory) { return _nameStored; }
    function symbol() public view override returns (string memory) { return _symbolStored; }
    function decimals() public view override returns (uint8) { return _dec; }

    // ── ERC-1404 restriction checks delegated to the hook ──

    function detectTransferRestriction(address from, address to, uint256 value) public view override returns (uint8) {
        if (address(hook) == address(0)) return 0;
        return hook.checkTransfer(from, to, value);
    }

    function messageForTransferRestriction(uint8 restrictionCode) public view override returns (string memory) {
        if (restrictionCode == 0 || address(hook) == address(0)) return "";
        return hook.messageFor(restrictionCode);
    }

    // ── mints are also checked by the hook (beyond the standard); burns are always allowed ──

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) && to != address(0) && address(hook) != address(0)) {
            uint8 code = hook.checkTransfer(from, to, value);
            if (code != 0) revert TransferRestricted(code);
        }
        super._update(from, to, value);
    }

    // ── Manager mint/burn for settlement + ERC-7575 share ──

    function mint(address to, uint256 amount) external {
        if (msg.sender != manager) revert NotManager();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != manager) revert NotManager();
        _burn(from, amount);
    }

    /// @notice Vault for this share and `asset`, looked up on the Manager. Returns 0 if not registered or mismatched.
    function vault(address asset) external view returns (address) {
        return ITrancheManager(manager).vaultFor(address(this), asset);
    }

    /// @notice Called by the Manager when the vault link changes; emits ERC-7575 VaultUpdate.
    function notifyVaultUpdate(address asset, address vault_) external {
        if (msg.sender != manager) revert NotManager();
        emit VaultUpdate(asset, vault_);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId
            || interfaceId == 0xf815c03d              // ERC-7575 share
            || interfaceId == type(IERC1404).interfaceId;
    }

    // ── admin ──

    function setManager(address m) external onlyOwner {
        if (m == address(0)) revert ZeroAddress();
        manager = m;
        emit ManagerUpdated(m);
    }

    /// @notice Callable by owner (the Manager, which attaches the hook at product deployment) or the Manager's owner
    ///         (to remove or replace it). 0 = transfers and mints unrestricted.
    function setHook(address h) external {
        if (msg.sender != owner && msg.sender != IERC173(manager).owner()) revert NotOwner();
        hook = ITransferHook(h);
        emit HookUpdated(h);
    }

    /// @notice Changes name and symbol; callable by owner (the Manager) or the Manager's owner. Balances, supply and
    ///         address are unchanged. The token has no permit (EIP-712 domain), so the name is not part of any signature.
    function setNameSymbol(string calldata name_, string calldata symbol_) external {
        if (msg.sender != owner && msg.sender != IERC173(manager).owner()) revert NotOwner();
        if (bytes(name_).length == 0 || bytes(symbol_).length == 0) revert EmptyName();
        _nameStored = name_;
        _symbolStored = symbol_;
        emit NameSymbolSet(name_, symbol_);
    }

    function transferOwnership(address o) external onlyOwner {
        if (o == address(0)) revert ZeroAddress();
        owner = o;
    }
}
