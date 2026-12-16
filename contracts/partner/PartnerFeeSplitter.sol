// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { TrancheVault } from "../vault/TrancheVault.sol";

interface IManagerFees {
    function claimFeeShares(uint64 productId, uint8 tranche, address to) external returns (uint256);
    function partnerPayouts(uint64 productId) external view returns (address[] memory partners, uint256[] memory cumulative);
    function vaultOf(uint64 productId, uint8 tranche) external view returns (address);
}

interface IPartnerShareToken {
    function vault() external view returns (address);
    function partner() external view returns (address);
    function feeRecipient() external view returns (address);
    function wrap(uint256 amount, address to) external;
}

/// @title  PartnerFeeSplitter
/// @notice Splits the curator's JR fee shares for one product in the order partners, then protocol, then curator.
///         One instance per product on the fee chain, whether or not the product has partners.
///         The hub's fee recipient for the product is set to this contract, so JR fee shares minted at FINALIZE
///         arrive here. The hub's global protocol rate is kept at 0; the protocol cut is taken here, per product.
///         Partner amounts are computed by the hub each round (JR fee shares x partner wrapped value / product NAV
///         x partnerRateBps, capped per partner by partnerRoundCap, total not above what this contract receives).
///         The Manager stores them as cumulative totals per partner (partnerPayouts); this contract pays only
///         cumulative minus already paid (`paid`) and does no rate math itself.
///           1. Partner i receives (cumulative_i - paid_i) out of the shares received. If the partner has a
///              registered JR PartnerShareToken, the shares are wrapped and the wrapped tokens sent to its
///              feeRecipient. Otherwise, or if wrapping fails, the amount is credited to `owed` for claim.
///           2. Remainder x protocolBps goes to protocol.
///           3. The rest goes to curator.
///         Protocol and curator collect their JR shares with claim.
///         The Manager only transfers shares here at FINALIZE and does not call this contract; if the transfer
///         fails the Manager holds them. Splitting happens in distribute() (anyone may call), which combines
///         the Manager-held shares (claimFeeShares) with the undistributed balance (balance - totalOwed).
///         Unpaid partner amounts from earlier rounds stay in the cumulative totals and are paid then.
///         `paid` lives in this contract, so upgrade it in place via the proxy rather than replacing it. A new
///         instance starts with paid = 0 and would pay past rounds again; use setPaid to copy values first.
contract PartnerFeeSplitter is Initializable {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;

    address public owner;
    address public pendingOwner;
    address public manager;
    uint64 public productId;
    uint8 public tranche;
    TrancheVault public vault;
    IERC20 public share;
    address public protocol;
    address public curator;
    uint16 public partnerPoolBps; // unused; kept to preserve storage layout
    uint16 public protocolBps;    // protocol cut of what remains after partner payouts, in bps
    mapping(address who => uint256) public owed; // JR shares claimable by each address
    uint256 public totalOwed; // sum of owed; share balance minus this is the undistributed amount
    mapping(address partner => uint256) public paid;         // total paid to each partner so far (wrapped or credited to owed)
    mapping(address partner => address) public partnerToken; // JR PartnerShareToken used to pay each partner; 0 = credit to owed

    event ProtocolBpsSet(uint16 protocolBps);
    event PartnerTokenSet(address indexed partner, address token);
    event PaidSet(address indexed partner, uint256 paid);
    event RecipientsSet(address protocol, address curator);
    event Distributed(uint256 received, uint256 toPartners, uint256 toProtocol, uint256 toCurator);
    event PartnerShare(address indexed partner, uint256 shares); // partner payout, wrapped or credited to owed
    event PartnerPaid(address indexed partner, address indexed token, address indexed feeRecipient, uint256 shares); // payout sent as wrapped tokens
    event Claimed(address indexed who, address indexed to, uint256 shares);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error ZeroAddress();
    error BadBps();
    error NothingOwed();
    error WrongTranche();
    error NotManager();
    error NothingToDistribute();
    error BadPartnerToken();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); }

    function initialize(address owner_, address manager_, uint64 productId_, address vault_, address protocol_, address curator_) external initializer {
        if (owner_ == address(0) || manager_ == address(0) || vault_ == address(0) || protocol_ == address(0) || curator_ == address(0)) revert ZeroAddress();
        owner = owner_;
        manager = manager_;
        productId = productId_;
        vault = TrancheVault(vault_);
        tranche = vault.tranche();
        share = IERC20(vault.share());
        protocol = protocol_;
        curator = curator_;
    }

    // ── distribution ──
    /// @notice Manager-only split entry point. The Manager does not currently call it (no external calls during
    ///         FINALIZE); use distribute(). Rejects anything other than this product's JR tranche.
    function onFeeShares(uint64 pid, uint8 t, uint256 amount) external {
        if (msg.sender != manager) revert NotManager();
        if (pid != productId || t != tranche) revert WrongTranche();
        _split(amount);
    }

    /// @notice Anyone may call. Pulls Manager-held fee shares and splits them together with the undistributed
    ///         balance already here (balance - totalOwed).
    function distribute() external returns (uint256 got) {
        uint256 held = share.balanceOf(address(this)) - totalOwed;
        try IManagerFees(manager).claimFeeShares(productId, tranche, address(this)) returns (uint256 g) { got = g; } catch {}
        got += held;
        if (got == 0) revert NothingToDistribute();
        _split(got);
    }

    function _split(uint256 got) private {
        (address[] memory partners, uint256[] memory cumulative) = IManagerFees(manager).partnerPayouts(productId);
        uint256 left = got;
        totalOwed += got; // reserve everything first and subtract only what leaves as wrapped tokens, so a reentrant distribute during wrap cannot split the same balance twice
        for (uint256 i = 0; i < partners.length && left > 0; i++) {
            uint256 paid_ = paid[partners[i]];
            uint256 due = cumulative[i] > paid_ ? cumulative[i] - paid_ : 0;
            if (due > left) due = left; // shortfall is paid on a later distribution
            if (due == 0) continue;
            paid[partners[i]] = paid_ + due;
            left -= due;
            if (_payWrapped(partners[i], due)) totalOwed -= due;
            else owed[partners[i]] += due;
            emit PartnerShare(partners[i], due);
        }
        uint256 toProtocol = left * protocolBps / BPS;
        owed[protocol] += toProtocol;
        owed[curator] += left - toProtocol;
        emit Distributed(got, got - left, toProtocol, left - toProtocol);
    }

    /// @dev Wraps JR shares into the partner's PartnerShareToken and sends the wrapped tokens to its feeRecipient.
    ///      Returns false if no token is registered or the lookup or wrap fails.
    function _payWrapped(address partner, uint256 amount) private returns (bool) {
        address token = partnerToken[partner];
        if (token == address(0)) return false;
        address to;
        try IPartnerShareToken(token).feeRecipient() returns (address r) { to = r; } catch { return false; }
        share.forceApprove(token, amount);
        try IPartnerShareToken(token).wrap(amount, to) {
            emit PartnerPaid(partner, token, to, amount);
            return true;
        } catch {
            share.forceApprove(token, 0);
            return false;
        }
    }

    /// @notice JR shares `who` can collect with claim.
    function claimable(address who) external view returns (uint256) { return owed[who]; }

    function claim(address to) external returns (uint256 amount) {
        amount = owed[msg.sender];
        if (amount == 0) revert NothingOwed();
        owed[msg.sender] = 0;
        totalOwed -= amount;
        share.safeTransfer(to, amount);
        emit Claimed(msg.sender, to, amount);
    }

    // ── admin ──
    /// @notice Recovers fee shares of another tranche (SR) that accrued to this address. The hub sends rated-tranche
    ///         fee shares to the same recipient, but distribute only splits JR, so without this they could never be
    ///         collected. Sends both the Manager-held amount and the balance here to `to`. JR goes only through distribute.
    function sweep(uint8 t, address to) external onlyOwner returns (uint256 got) {
        if (t == tranche) revert WrongTranche();
        try IManagerFees(manager).claimFeeShares(productId, t, to) returns (uint256 g) { got = g; } catch {}
        IERC20 s = IERC20(TrancheVault(IManagerFees(manager).vaultOf(productId, t)).share());
        uint256 here = s.balanceOf(address(this));
        if (here > 0) s.safeTransfer(to, here);
        got += here;
    }

    /// @notice Sets a partner's paid total. Used to carry over `paid` from a previous splitter instance.
    function setPaid(address partner, uint256 amount) external onlyOwner {
        paid[partner] = amount;
        emit PaidSet(partner, amount);
    }

    function setProtocolBps(uint16 protocolBps_) external onlyOwner {
        if (protocolBps_ > BPS) revert BadBps();
        protocolBps = protocolBps_;
        emit ProtocolBpsSet(protocolBps_);
    }

    /// @notice Registers the JR PartnerShareToken used to pay a partner; token 0 unregisters (payouts go to owed).
    ///         The token must be registered on this product's JR vault and belong to that partner.
    function setPartnerToken(address partner, address token) external onlyOwner {
        if (partner == address(0)) revert ZeroAddress();
        if (token != address(0) && (!vault.isPartnerToken(token) || IPartnerShareToken(token).vault() != address(vault) || IPartnerShareToken(token).partner() != partner)) revert BadPartnerToken();
        partnerToken[partner] = token;
        emit PartnerTokenSet(partner, token);
    }

    function setRecipients(address protocol_, address curator_) external onlyOwner {
        if (protocol_ == address(0) || curator_ == address(0)) revert ZeroAddress();
        (protocol, curator) = (protocol_, curator_);
        emit RecipientsSet(protocol_, curator_);
    }

    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }
}
