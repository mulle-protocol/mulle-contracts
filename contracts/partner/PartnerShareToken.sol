// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IERC173 } from "../diamond/interfaces/IERC173.sol";

interface IVault7540 {
    function asset() external view returns (address);
    function share() external view returns (address);
    function manager() external view returns (address);
    function totalAssets() external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function maxDeposit(address controller) external view returns (uint256);
    function maxMint(address controller) external view returns (uint256);
    function maxWithdraw(address controller) external view returns (uint256);
    function maxRedeem(address controller) external view returns (uint256);
    function requestDeposit(uint256 assets, address controller, address owner) external returns (uint256);
    function requestDeposit(uint256 assets, address controller, address owner, bytes calldata data) external returns (uint256);
    function deposit(uint256 assets, address receiver, address controller) external returns (uint256 shares);
    function mint(uint256 shares, address receiver, address controller) external returns (uint256 assets);
    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256);
    function requestRedeem(uint256 shares, address controller, address owner, bytes calldata data) external returns (uint256);
    function redeem(uint256 shares, address receiver, address controller) external returns (uint256 assets);
    function withdraw(uint256 assets, address receiver, address controller) external returns (uint256 shares);
    function pendingDepositRequest(uint256 requestId, address controller) external view returns (uint256);
    function claimableDepositRequest(uint256 requestId, address controller) external view returns (uint256);
    function pendingRedeemRequest(uint256 requestId, address controller) external view returns (uint256);
    function claimableRedeemRequest(uint256 requestId, address controller) external view returns (uint256);
}

/// @title  PartnerShareToken
/// @notice Per-partner wrapped share token, one per partner x tranche x chain, deployed only behind a proxy.
///         It is an ERC-20 that wraps a TrancheVault's origin share 1:1, and also an ERC-7540 deposit/redeem
///         entry point with the same functions as TrancheVault. Its asset is the vault's asset; its share is
///         this token. The partner's volume is this token's totalSupply.
///         - Requests reach the vault with controller = investor and owner = this contract. The vault lets
///           registered PartnerShareTokens through, so this contract checks that the caller is the controller
///           (and owner) or an operator approved here.
///         - Deposit claim (deposit, mint): this contract receives the origin shares and mints the same amount of
///           wrapped tokens to receiver. A deposit the controller made directly on the vault, if claimed here,
///           is also received as wrapped tokens.
///         - Redeem request (requestRedeem): burns wrapped tokens and requests redemption of the same amount of
///           origin shares. Eligibility is checked as for deposits: the vault checks the controller with
///           InvestorGate (4-argument form = partner signature with action 1; 3-argument form = whitelist or Dojang).
///         - wrap, unwrap: anyone may convert 1:1 with origin shares.
///         Invariant: origin shares held by this contract >= wrapped token totalSupply.
contract PartnerShareToken is Initializable, ERC20, IERC165 {
    using SafeERC20 for IERC20;

    uint256 public constant REQUEST_ID = 0;

    // Proxy storage. The base ERC20 name/symbol are set in the implementation constructor, so they are overridden here.
    string private _nameStored;
    string private _symbolStored;
    uint8 private _dec;

    address public vault;        // underlying TrancheVault
    address private _asset;      // the vault's asset
    address public originShare;  // the vault's share token
    address public partner;      // partner address (same on all chains; the value InvestorGate.partnerOfKey returns)
    address public feeRecipient; // receives the partner's fee payouts

    mapping(address controller => mapping(address operator => bool)) public isOperator;

    /// @dev Holder whose redeem request is in progress. Set only during the vault call (transient storage).
    address private transient _redeemOwner;

    event DepositRequest(address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 assets);
    event RedeemRequest(address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 shares);
    event Deposit(address indexed controller, address indexed receiver, uint256 assets, uint256 shares);
    event Withdraw(address indexed sender, address indexed receiver, address indexed controller, uint256 assets, uint256 shares);
    event OperatorSet(address indexed controller, address indexed operator, bool approved);
    event Wrapped(address indexed from, address indexed to, uint256 amount);
    event Unwrapped(address indexed from, address indexed to, uint256 amount);
    event FeeRecipientSet(address feeRecipient);

    error NotOwner();
    error NotController();
    error InvalidController();
    error ZeroAmount();
    error ZeroAddress();
    error PreviewNotSupported();
    error NotManagerOwner();
    error NoRedeemInProgress();

    constructor() ERC20("", "") {
        _disableInitializers();
    }

    function initialize(string memory name_, string memory symbol_, address vault_, address partner_, address feeRecipient_) external initializer {
        if (vault_ == address(0) || partner_ == address(0) || feeRecipient_ == address(0)) revert ZeroAddress();
        _nameStored = name_;
        _symbolStored = symbol_;
        vault = vault_;
        _asset = IVault7540(vault_).asset();
        originShare = IVault7540(vault_).share();
        _dec = IERC20Metadata(originShare).decimals();
        partner = partner_;
        feeRecipient = feeRecipient_;
        emit FeeRecipientSet(feeRecipient_);
    }

    function name() public view override returns (string memory) { return _nameStored; }
    function symbol() public view override returns (string memory) { return _symbolStored; }
    function decimals() public view override returns (uint8) { return _dec; }

    // ── views (7575 / 4626 subset); conversions and limits are the vault's values (1 wrapped token = 1 origin share) ──
    function asset() external view returns (address) { return _asset; }
    function share() external view returns (address) { return address(this); }
    function totalAssets() external view returns (uint256) { return IVault7540(vault).convertToAssets(totalSupply()); }
    function convertToShares(uint256 assets) external view returns (uint256) { return IVault7540(vault).convertToShares(assets); }
    function convertToAssets(uint256 shares) external view returns (uint256) { return IVault7540(vault).convertToAssets(shares); }
    function maxDeposit(address controller) external view returns (uint256) { return IVault7540(vault).maxDeposit(controller); }
    function maxMint(address controller) external view returns (uint256) { return IVault7540(vault).maxMint(controller); }
    function maxWithdraw(address controller) external view returns (uint256) { return IVault7540(vault).maxWithdraw(controller); }
    function maxRedeem(address controller) external view returns (uint256) { return IVault7540(vault).maxRedeem(controller); }
    function previewDeposit(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }
    function previewMint(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }
    function previewWithdraw(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }
    function previewRedeem(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }

    // ── ERC-7540 deposit ──
    /// @notice Deposit request without a signature. The vault checks the controller against the InvestorGate whitelist or Dojang.
    function requestDeposit(uint256 assets, address controller, address owner) external returns (uint256) {
        _pullAssets(assets, controller, owner);
        IVault7540(vault).requestDeposit(assets, controller, address(this));
        emit DepositRequest(controller, owner, REQUEST_ID, msg.sender, assets);
        return REQUEST_ID;
    }

    /// @notice Deposit request carrying a partner signature, checked by the vault via InvestorGate.
    ///         The signed vault is the TrancheVault address; the signed investor is the controller.
    function requestDeposit(uint256 assets, address controller, address owner, bytes calldata data) external returns (uint256) {
        _pullAssets(assets, controller, owner);
        IVault7540(vault).requestDeposit(assets, controller, address(this), data);
        emit DepositRequest(controller, owner, REQUEST_ID, msg.sender, assets);
        return REQUEST_ID;
    }

    function deposit(uint256 assets, address receiver, address controller) public returns (uint256 shares) {
        _validateController(controller);
        shares = IVault7540(vault).deposit(assets, address(this), controller);
        _mint(receiver, shares);
        emit Deposit(controller, receiver, assets, shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256) {
        return deposit(assets, receiver, msg.sender);
    }

    function mint(uint256 shares, address receiver, address controller) public returns (uint256 assets) {
        _validateController(controller);
        assets = IVault7540(vault).mint(shares, address(this), controller);
        _mint(receiver, shares);
        emit Deposit(controller, receiver, assets, shares);
    }

    function mint(uint256 shares, address receiver) external returns (uint256) {
        return mint(shares, receiver, msg.sender);
    }

    function pendingDepositRequest(uint256, address controller) external view returns (uint256) {
        return IVault7540(vault).pendingDepositRequest(REQUEST_ID, controller);
    }

    function claimableDepositRequest(uint256, address controller) external view returns (uint256) {
        return IVault7540(vault).claimableDepositRequest(REQUEST_ID, controller);
    }

    // ── ERC-7540 redeem ──
    /// @notice Redeem request without a signature. The vault checks the controller against the InvestorGate whitelist or Dojang.
    ///         Burns owner's wrapped tokens and requests redemption of the same amount of origin shares for controller.
    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256) {
        _burnForRedeem(shares, controller, owner);
        IVault7540(vault).requestRedeem(shares, controller, address(this));
        _redeemOwner = address(0);
        emit RedeemRequest(controller, owner, REQUEST_ID, msg.sender, shares);
        return REQUEST_ID;
    }

    /// @notice Redeem request carrying a partner signature, checked by the vault via InvestorGate.
    ///         The signed vault is the TrancheVault address, investor is the controller, action is 1.
    function requestRedeem(uint256 shares, address controller, address owner, bytes calldata data) external returns (uint256) {
        _burnForRedeem(shares, controller, owner);
        IVault7540(vault).requestRedeem(shares, controller, address(this), data);
        _redeemOwner = address(0);
        emit RedeemRequest(controller, owner, REQUEST_ID, msg.sender, shares);
        return REQUEST_ID;
    }

    function redeem(uint256 shares, address receiver, address controller) external returns (uint256 assets) {
        _validateController(controller);
        assets = IVault7540(vault).redeem(shares, receiver, controller);
        emit Withdraw(msg.sender, receiver, controller, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address controller) external returns (uint256 shares) {
        _validateController(controller);
        shares = IVault7540(vault).withdraw(assets, receiver, controller);
        emit Withdraw(msg.sender, receiver, controller, assets, shares);
    }

    /// @notice Wrapped token balance left to the holder whose redeem request is in progress. The Manager reads it to
    ///         decide whether a redemption is a full exit. This contract is the vault-side owner and holds other
    ///         holders' origin shares too, so its own origin share balance cannot be used for that.
    ///         Reverts when no redeem is in progress, because returning 0 would read as a full exit.
    function redeemOwnerBalance() external view returns (uint256) {
        address o = _redeemOwner;
        if (o == address(0)) revert NoRedeemInProgress();
        return balanceOf(o);
    }

    function pendingRedeemRequest(uint256, address controller) external view returns (uint256) {
        return IVault7540(vault).pendingRedeemRequest(REQUEST_ID, controller);
    }

    function claimableRedeemRequest(uint256, address controller) external view returns (uint256) {
        return IVault7540(vault).claimableRedeemRequest(REQUEST_ID, controller);
    }

    // ── wrap / unwrap (anyone, 1:1) ──
    function wrap(uint256 amount, address to) external {
        if (amount == 0) revert ZeroAmount();
        IERC20(originShare).safeTransferFrom(msg.sender, address(this), amount);
        _mint(to, amount);
        emit Wrapped(msg.sender, to, amount);
    }

    function unwrap(uint256 amount, address to) external {
        if (amount == 0) revert ZeroAmount();
        _burn(msg.sender, amount);
        IERC20(originShare).safeTransfer(to, amount);
        emit Unwrapped(msg.sender, to, amount);
    }

    // ── operator ──
    function setOperator(address operator, bool approved) external returns (bool) {
        isOperator[msg.sender][operator] = approved;
        emit OperatorSet(msg.sender, operator, approved);
        return true;
    }

    // ── admin (Manager owner) ──
    function setFeeRecipient(address to) external {
        if (msg.sender != IERC173(IVault7540(vault).manager()).owner()) revert NotManagerOwner();
        if (to == address(0)) revert ZeroAddress();
        feeRecipient = to;
        emit FeeRecipientSet(to);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId
            || interfaceId == 0xe3bc4e65   // ERC-7540 operator
            || interfaceId == 0xce3bbe50   // ERC-7540 async deposit vault
            || interfaceId == 0x620ee8e4   // ERC-7540 async redeem vault
            || interfaceId == 0x2f0a18c5;  // ERC-7575 vault
    }

    /// @dev Pulls owner's assets into this contract and approves the vault, which moves them from this contract (as owner) to the Manager.
    function _pullAssets(uint256 assets, address controller, address owner) private {
        if (!_mayActFor(owner)) revert NotOwner();
        if (controller != owner && !_mayActFor(controller)) revert InvalidController();
        if (assets == 0) revert ZeroAmount();
        IERC20(_asset).safeTransferFrom(owner, address(this), assets);
        IERC20(_asset).forceApprove(vault, assets);
    }

    /// @dev Burns owner's wrapped tokens and approves the same amount of origin shares to the vault, which moves them
    ///      from this contract (as owner) to the Manager.
    function _burnForRedeem(uint256 shares, address controller, address owner) private {
        if (!_mayActFor(owner)) revert NotOwner();
        if (controller != owner && !_mayActFor(controller)) revert InvalidController();
        if (shares == 0) revert ZeroAmount();
        _burn(owner, shares);
        _redeemOwner = owner;
        IERC20(originShare).forceApprove(vault, shares);
    }

    /// @dev True if msg.sender is `who` or an operator approved by `who` here.
    function _mayActFor(address who) private view returns (bool) {
        return who == msg.sender || isOperator[who][msg.sender];
    }

    function _validateController(address controller) private view {
        if (!_mayActFor(controller)) revert NotController();
    }
}
