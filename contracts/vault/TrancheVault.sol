// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { ITrancheVault } from "../interfaces/ITrancheVault.sol";
import { ITrancheManager } from "../interfaces/ITrancheManager.sol";
import { IERC173 } from "../diamond/interfaces/IERC173.sol";

interface IInvestorGate {
    function check(address who, uint8 action, bytes calldata data) external returns (address partner);
    function directPartner() external view returns (address);
}
interface IPartnerShareToken { function vault() external view returns (address); function partner() external view returns (address); function totalSupply() external view returns (uint256); }

/// @title  TrancheVault
/// @notice User-facing ERC-7540/7575 entry point for one tranche. All state and minting are handled by the
///         Manager; the vault itself cannot mint. The share token is a separate contract returned by `share()` (ERC-7575).
/// @dev    ERC-7540 behaviour:
///         - Two steps, request then claim. A claim (deposit/mint/redeem/withdraw) must be for the full claimable
///           amount, otherwise ClaimMismatch. Partial claims are optional in the spec and not supported.
///         - The four preview* functions always revert, as required for asynchronous vaults.
///         - max* return the controller's claimable amount. convertTo* are estimates from NAV and supply, not the
///           settlement price.
///         - No cancellation; requests are processed at the next settlement. Deposit eligibility is checked by the
///           Manager when a request is made.
///         - ERC-165: operator (0xe3bc4e65), async deposit (0xce3bbe50), async redeem (0x620ee8e4), 7575 (0x2f0a18c5).
///         Investor eligibility: if `gate` (InvestorGate) is set, every request calls gate.check(who, action, data).
///         The 3-argument ERC-7540 functions pass no data, so whitelisted or Dojang-verified wallets pass as is;
///         other wallets use the `bytes data` overloads to carry a partner signature. action is 0 for deposit and
///         1 for redeem; the gate rejects a signature whose purpose differs (a redeem signature cannot deposit).
///         gate = 0 means no eligibility check. Nothing is attached to the share token itself.
///         Partner wrapped tokens: a registered PartnerShareToken (isPartnerToken) may request and claim with the
///         investor as controller; the PartnerShareToken checks that its caller is the controller or an operator.
///         A partner's volume is that token's totalSupply (partnerUnits).
///         Withdrawal fee: on redeem claim, withdrawFeeBps of the assets goes to withdrawFeeTo (if 0, the Manager
///         pays the receiver directly).
///         Deposit fee: on deposit request, depositFeeBps of the assets goes to depositFeeTo and only the rest is
///         requested from the Manager. The deposit amount seen by the Manager and the hub, the DepositRequest event,
///         and the pending and claimable amounts all exclude the fee. A refunded deposit does not get the fee back.
contract TrancheVault is Initializable, ITrancheVault, IERC165 {
    using SafeERC20 for IERC20;

    uint256 public constant REQUEST_ID = 0; // a single request id per user and direction
    uint8 private constant ACTION_DEPOSIT = 0; // InvestorGate signature purposes; same values as the gate's ACTION_*
    uint8 private constant ACTION_REDEEM = 1;

    uint8 private _tranche;
    address private _asset;
    address private _share;
    address public manager;

    // ERC-7540 operators approved by each controller
    mapping(address controller => mapping(address operator => bool)) public isOperator;

    // ── fields below were appended to the storage layout; do not reorder ──
    address public gate; // InvestorGate; 0 = no eligibility check
    // Unused; kept to preserve storage layout. Partner volume is the PartnerShareToken supply.
    mapping(address wallet => address) private partnerOf;
    mapping(address partner => uint256) private partnerDeposit;
    address[] private _partners;
    uint16 public withdrawFeeBps;
    address public withdrawFeeTo;
    mapping(address token => bool) public isPartnerToken; // registered PartnerShareTokens
    address[] private _partnerTokens;                     // list of registered tokens, reported in responses to the hub
    uint16 public depositFeeBps;
    address public depositFeeTo;

    event DepositRequest(address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 assets);
    event RedeemRequest(address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 shares);
    event Deposit(address indexed controller, address indexed receiver, uint256 assets, uint256 shares);
    event Withdraw(address indexed sender, address indexed receiver, address indexed controller, uint256 assets, uint256 shares); // ERC-4626 signature; the owner field holds the controller
    event OperatorSet(address indexed controller, address indexed operator, bool approved);
    event GateSet(address gate);
    event WithdrawFeeSet(uint16 bps, address to);
    event PartnerTokenSet(address indexed token, bool ok);
    event WithdrawFee(address indexed controller, address indexed to, uint256 assets);
    event DepositFeeSet(uint16 bps, address to);
    event DepositFee(address indexed controller, address indexed to, uint256 assets);

    error NotOwner();
    error NotController();
    error InvalidController(); // controller must be the caller or have approved it, so nobody can fill another user's request list
    error ZeroAmount();
    error ClaimMismatch();       // claim amount != full claimable amount (partial claims not supported)
    error PreviewNotSupported(); // ERC-7540: preview* MUST revert on async vaults
    error NotManagerOwner();     // gate, fee and partner token settings are Manager-owner only
    error BadFee();
    error BadPartnerToken();     // not a PartnerShareToken of this vault
    error ChannelMismatch();     // signing key's partner differs from the partner of the entry point (partner token or direct vault call)

    constructor() {
        _disableInitializers(); // implementation is used only behind an ERC-1967 proxy
    }

    function initialize(uint8 tranche_, address asset_, address share_, address manager_) external initializer {
        _tranche = tranche_;
        _asset = asset_;
        _share = share_;
        manager = manager_;
    }

    // ── views (ITrancheVault / 7575 / 4626 subset) ──
    function asset() external view returns (address) { return _asset; }
    function share() external view returns (address) { return _share; }
    function tranche() external view returns (uint8) { return _tranche; }
    function totalAssets() public view returns (uint256) { return ITrancheManager(manager).trancheAssets(address(this)); }

    /// @notice Estimate from NAV and supply (ERC-4626 view). The actual price is fixed at settlement.
    function convertToShares(uint256 assets) external view returns (uint256) {
        uint256 supply = IERC20(_share).totalSupply();
        uint256 ta = totalAssets();
        return (supply == 0 || ta == 0) ? assets : assets * supply / ta;
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        uint256 supply = IERC20(_share).totalSupply();
        return supply == 0 ? shares : shares * totalAssets() / supply;
    }

    // ── ERC-4626 max*: the controller's claimable amount ──
    function maxDeposit(address controller) external view returns (uint256) {
        return ITrancheManager(manager).claimableDepositAssets(address(this), controller);
    }
    function maxMint(address controller) external view returns (uint256) {
        return ITrancheManager(manager).claimableDepositShares(address(this), controller);
    }
    function maxWithdraw(address controller) external view returns (uint256) {
        return ITrancheManager(manager).claimableRedeemAssets(address(this), controller);
    }
    function maxRedeem(address controller) external view returns (uint256) {
        return ITrancheManager(manager).claimableRedeemShares(address(this), controller);
    }

    // ── ERC-4626 preview*: MUST revert on async vaults (ERC-7540) ──
    function previewDeposit(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }
    function previewMint(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }
    function previewWithdraw(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }
    function previewRedeem(uint256) external pure returns (uint256) { revert PreviewNotSupported(); }

    // ── ERC-7540 deposit ──
    function requestDeposit(uint256 assets, address controller, address owner) external returns (uint256) {
        _gate(controller, ACTION_DEPOSIT, "");
        return _requestDeposit(assets, controller, owner);
    }

    /// @notice Deposit request with a partner signature (abi.encode(InvestorGate.Attestation, sig), action 0).
    ///         Eligibility is checked for the controller.
    function requestDeposit(uint256 assets, address controller, address owner, bytes calldata data) external returns (uint256) {
        _gate(controller, ACTION_DEPOSIT, data);
        return _requestDeposit(assets, controller, owner);
    }

    function _requestDeposit(uint256 assets, address controller, address owner) private returns (uint256) {
        if (!_mayActFor(owner)) revert NotOwner();
        // Each request is stored separately on the Manager and a claim iterates all of a controller's requests.
        // Allowing any controller would let others add requests to a user's list and raise their claim gas.
        if (controller != owner && !_mayControl(controller)) revert InvalidController();
        if (assets == 0) revert ZeroAmount();
        // move assets to Manager escrow, then register the request (the Manager checks deposit eligibility)
        uint256 fee = assets * depositFeeBps / 10_000;
        if (fee != 0) {
            IERC20(_asset).safeTransferFrom(owner, depositFeeTo, fee);
            assets -= fee;
            emit DepositFee(controller, depositFeeTo, fee);
        }
        IERC20(_asset).safeTransferFrom(owner, manager, assets);
        ITrancheManager(manager).requestDeposit(controller, owner, assets);
        emit DepositRequest(controller, owner, REQUEST_ID, msg.sender, assets);
        return REQUEST_ID;
    }

    function deposit(uint256 assets, address receiver, address controller) public returns (uint256 shares) {
        _validateController(controller);
        if (assets != ITrancheManager(manager).claimableDepositAssets(address(this), controller)) revert ClaimMismatch();
        shares = ITrancheManager(manager).claimDeposit(controller, receiver);
        emit Deposit(controller, receiver, assets, shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256) {
        return deposit(assets, receiver, msg.sender);
    }

    function mint(uint256 shares, address receiver, address controller) public returns (uint256 assets) {
        _validateController(controller);
        assets = ITrancheManager(manager).claimableDepositAssets(address(this), controller);
        uint256 claimed = ITrancheManager(manager).claimDeposit(controller, receiver);
        if (shares != claimed) revert ClaimMismatch();
        emit Deposit(controller, receiver, assets, claimed);
    }

    function mint(uint256 shares, address receiver) external returns (uint256) {
        return mint(shares, receiver, msg.sender);
    }

    function pendingDepositRequest(uint256, address controller) external view returns (uint256 assets) {
        return ITrancheManager(manager).pendingDepositRequest(address(this), controller);
    }

    /// @notice ERC-7540: claimable deposit in assets (the requested asset amount)
    function claimableDepositRequest(uint256, address controller) external view returns (uint256 assets) {
        return ITrancheManager(manager).claimableDepositAssets(address(this), controller);
    }

    // ── ERC-7540 redeem ──
    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256) {
        _gate(_redeemSubject(controller, owner), ACTION_REDEEM, "");
        return _requestRedeem(shares, controller, owner);
    }

    /// @notice Redeem request with a partner signature (action 1). Eligibility is checked for the owner (share holder).
    ///         When a registered PartnerShareToken redeems shares it holds, the owner is that contract, so the
    ///         controller (investor) is checked instead.
    function requestRedeem(uint256 shares, address controller, address owner, bytes calldata data) external returns (uint256) {
        _gate(_redeemSubject(controller, owner), ACTION_REDEEM, data);
        return _requestRedeem(shares, controller, owner);
    }

    function _requestRedeem(uint256 shares, address controller, address owner) private returns (uint256) {
        if (!_mayActFor(owner)) revert NotOwner();
        if (controller != owner && !_mayControl(controller)) revert InvalidController();
        if (shares == 0) revert ZeroAmount();
        // move shares to Manager escrow, then register the request (burned at settlement)
        IERC20(_share).safeTransferFrom(owner, manager, shares);
        ITrancheManager(manager).requestRedeem(controller, owner, shares);
        emit RedeemRequest(controller, owner, REQUEST_ID, msg.sender, shares);
        return REQUEST_ID;
    }

    /// @return assets Assets received by receiver, after the withdrawal fee
    function redeem(uint256 shares, address receiver, address controller) public returns (uint256 assets) {
        _validateController(controller);
        if (shares != ITrancheManager(manager).claimableRedeemShares(address(this), controller)) revert ClaimMismatch();
        assets = _claimRedeem(receiver, controller);
        emit Withdraw(msg.sender, receiver, controller, assets, shares);
    }

    /// @param assets Full claimable amount before fee; equals maxWithdraw
    function withdraw(uint256 assets, address receiver, address controller) public returns (uint256 shares) {
        _validateController(controller);
        shares = ITrancheManager(manager).claimableRedeemShares(address(this), controller);
        if (assets != ITrancheManager(manager).claimableRedeemAssets(address(this), controller)) revert ClaimMismatch();
        emit Withdraw(msg.sender, receiver, controller, _claimRedeem(receiver, controller), shares);
    }

    /// @dev Claims from the Manager, takes the withdrawal fee and pays receiver. With no fee, the Manager pays receiver
    ///      directly (so the Manager's RedeemReceived event shows the real receiver).
    function _claimRedeem(address receiver, address controller) private returns (uint256 net) {
        if (withdrawFeeBps == 0) return ITrancheManager(manager).claimRedeem(controller, receiver);
        uint256 paid = ITrancheManager(manager).claimRedeem(controller, address(this));
        uint256 fee = paid * withdrawFeeBps / 10_000;
        net = paid - fee;
        IERC20(_asset).safeTransfer(withdrawFeeTo, fee);
        IERC20(_asset).safeTransfer(receiver, net);
        emit WithdrawFee(controller, withdrawFeeTo, fee);
    }

    function pendingRedeemRequest(uint256, address controller) external view returns (uint256 shares) {
        return ITrancheManager(manager).pendingRedeemRequest(address(this), controller);
    }

    /// @notice ERC-7540: claimable redemption in shares (escrowed shares to be burned)
    function claimableRedeemRequest(uint256, address controller) external view returns (uint256 shares) {
        return ITrancheManager(manager).claimableRedeemShares(address(this), controller);
    }

    // ── operator ──
    function setOperator(address operator, bool approved) external returns (bool) {
        isOperator[msg.sender][operator] = approved;
        emit OperatorSet(msg.sender, operator, approved);
        return true;
    }

    // ── partner accounting views ──
    /// @notice Registered PartnerShareTokens.
    function partnerTokens() external view returns (address[] memory) { return _partnerTokens; }

    /// @notice Partner address and wrapped supply (in origin shares) per registered token.
    ///         A partner with two tokens appears twice.
    function partnerUnits() external view returns (address[] memory partners_, uint256[] memory units) {
        uint256 n = _partnerTokens.length;
        partners_ = new address[](n);
        units = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            partners_[i] = IPartnerShareToken(_partnerTokens[i]).partner();
            units[i] = IPartnerShareToken(_partnerTokens[i]).totalSupply();
        }
    }

    // ── gate, withdrawal fee, partner tokens (Manager owner) ──
    /// @notice Registers or removes a PartnerShareToken. Registered tokens may call this vault with an investor as controller.
    function setPartnerToken(address token, bool ok) external {
        _onlyManagerOwner();
        if (isPartnerToken[token] == ok) return;
        if (ok) {
            if (IPartnerShareToken(token).vault() != address(this)) revert BadPartnerToken();
            _partnerTokens.push(token);
        } else {
            uint256 n = _partnerTokens.length;
            for (uint256 i = 0; i < n; i++) {
                if (_partnerTokens[i] == token) { _partnerTokens[i] = _partnerTokens[n - 1]; _partnerTokens.pop(); break; }
            }
        }
        isPartnerToken[token] = ok;
        emit PartnerTokenSet(token, ok);
    }

    /// @notice Withdrawal fee in bps of redeemed assets, sent to `to`. Max 10%. `to` is ignored when bps is 0.
    function setWithdrawFee(uint16 bps, address to) external {
        _checkFee(bps, to);
        (withdrawFeeBps, withdrawFeeTo) = (bps, to);
        emit WithdrawFeeSet(bps, to);
    }

    /// @notice Deposit fee in bps of the assets paid in at deposit request, sent to `to`. Max 10%. `to` is ignored when bps is 0.
    function setDepositFee(uint16 bps, address to) external {
        _checkFee(bps, to);
        (depositFeeBps, depositFeeTo) = (bps, to);
        emit DepositFeeSet(bps, to);
    }

    /// @dev The fee recipient cannot be this vault (it has no way to take funds out) or the Manager (the funds would be
    ///      a balance outside its books).
    function _checkFee(uint16 bps, address to) private view {
        _onlyManagerOwner();
        if (bps > 1000 || (bps != 0 && (to == address(0) || to == address(this) || to == manager))) revert BadFee();
    }

    /// @notice Sets the InvestorGate; 0 = no check. The vault must also be enabled on the gate with setVault.
    function setGate(address g) external {
        _onlyManagerOwner();
        gate = g;
        emit GateSet(g);
    }

    /// @dev Eligibility check, only when a gate is set. No data = whitelist or Dojang; data = partner signature.
    ///      For signatures, the key's partner must match the entry point: the token's partner() if a registered
    ///      PartnerShareToken called, otherwise (direct vault call) the gate's directPartner. If directPartner is 0,
    ///      direct vault requests are not compared. Requires a gate that implements directPartner().
    function _gate(address who, uint8 action, bytes memory data) private {
        if (gate == address(0)) return;
        address signedBy = IInvestorGate(gate).check(who, action, data);
        if (data.length == 0) return;
        address expected = isPartnerToken[msg.sender] ? IPartnerShareToken(msg.sender).partner() : IInvestorGate(gate).directPartner();
        if (expected != address(0) && signedBy != expected) revert ChannelMismatch();
    }

    /// @dev Address checked for a redeem request: normally the owner; the controller when a registered
    ///      PartnerShareToken redeems shares it holds (owner = that token).
    function _redeemSubject(address controller, address owner) private view returns (address) {
        return isPartnerToken[msg.sender] && owner == msg.sender ? controller : owner;
    }

    function _onlyManagerOwner() private view {
        if (msg.sender != IERC173(manager).owner()) revert NotManagerOwner();
    }

    /// @dev True if msg.sender is `who` or an operator approved by `who`.
    function _mayActFor(address who) private view returns (bool) {
        return who == msg.sender || isOperator[who][msg.sender];
    }

    /// @dev True if msg.sender may name `who` as controller: `who` itself, its operator, or a registered
    ///      PartnerShareToken (which only forwards calls from the controller or its operator).
    function _mayControl(address who) private view returns (bool) {
        return _mayActFor(who) || isPartnerToken[msg.sender];
    }

    // ── ERC-165 (interface IDs from the ERC-7540/7575 specs) ──
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId
            || interfaceId == 0xe3bc4e65   // ERC-7540 operator
            || interfaceId == 0xce3bbe50   // ERC-7540 async deposit vault
            || interfaceId == 0x620ee8e4   // ERC-7540 async redeem vault
            || interfaceId == 0x2f0a18c5;  // ERC-7575 vault
    }

    function _validateController(address controller) private view {
        if (!_mayControl(controller)) revert NotController();
    }
}
