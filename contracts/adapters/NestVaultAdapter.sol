// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IAdapter, SettleMode } from "../interfaces/IAdapter.sol";
import { MsgCodec } from "../MsgCodec.sol";

/// @notice Minimal Nest NestVault interface. Deposits are role-gated (roles 7 and 8); redemption (ERC-7540) is public.
interface INestVault {
    function asset() external view returns (address);
    function share() external view returns (address);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function previewDeposit(uint256 assets) external view returns (uint256);
    /// @dev kind: 0 instant redeem, 1 deposit, 2 queued redeem. Fee = flat + floor(gross * ratePpm / 1e6)
    function fees(uint8 kind) external view returns (uint32 ratePpm, uint256 flat);
    function instantRedeem(uint256 shares, address receiver, address owner) external returns (uint256 postFee, uint256 fee);
    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256);
    function pendingRedeemRequest(uint256, address controller) external view returns (uint256);
    function claimableRedeemRequest(uint256, address controller) external view returns (uint256); // fulfilled shares ready to claim
    function maxWithdraw(address controller) external view returns (uint256); // claimable assets (rate fixed at fulfillment)
    function redeem(uint256 shares, address receiver, address controller) external returns (uint256);
}

/// @notice Nest ComplianceProxy: the only deposit path open to arbitrary contracts. Requires a Predicate attestation
///         (bound to msg.sender and chainid, single use, valid about 1 hour; not bound to amount, receiver or vault).
interface INestComplianceProxy {
    function deposit(address asset, uint256 assets, address receiver, address vault, bytes calldata complianceData) external returns (uint256);
}

/// @title  NestVaultAdapter - adapter for a single Nest vault (e.g. nOPAL)
/// @notice Supply: requestSupply receives assets and holds them idle (valued at face), completing SYNC. Nest deposits need
///         a Predicate attestation and cannot be made inside the controller transaction, so a keeper obtains an
///         attestation for this address from Nest and deposits via depositIdle.
///         Withdraw: (1) from idle, (2) instant redeem (instantRedeem, when the fee is within the cap; on failure such as
///         insufficient buffer, fall through to 3), (3) queued redeem (requestRedeem, ASYNC); after the Nest operator
///         fulfills, claim sends directly to the controller.
///         The vault tracks only per-controller totals. A ticket is ready when "unclaimed shares up to this ticket <=
///         claimable shares", using claimable rather than pending: under ERC-7540 anyone can requestRedeem naming this
///         adapter as controller, so a pending-based check could be blocked forever by others inserting 1-share requests
///         (inserted shares only increase claimable).
///         Valuation = idle + (held + pending shares) x rate + claimable assets.
/// @dev    Used only behind Proxy1967 (initialize's msg.sender becomes owner). No share lock.
contract NestVaultAdapter is Initializable, IAdapter {
    using SafeERC20 for IERC20;

    uint8 internal constant FEE_INSTANT = 0;
    uint8 internal constant FEE_QUEUE = 2;

    IERC20 public assetToken;
    IERC20 public share;
    INestVault public vault;
    INestComplianceProxy public cp;
    address public owner;
    uint32 public maxInstantFeePpm; // max instant redeem fee allowed (ppm); 0 disables instant redeem (always queue)
    address public controller;      // MultichainAdapter
    address internal _retiredKeeper; // unused; kept for storage layout (see isKeeper)

    /// @dev Queued redeem ticket. end = cumulative requested shares through this ticket. shares = 0 means claimed.
    struct Req { uint128 shares; uint128 end; }
    Req[] internal _reqs;           // reqId = index + 1 (0 = SYNC)
    uint256 public requestedCum;    // cumulative requested shares
    uint256 public head;            // index of the first unclaimed ticket (all earlier tickets are claimed)
    mapping(address => bool) public isKeeper; // accounts allowed to call depositIdle
    address public pendingOwner; // two-step ownership transfer; appended at the end of storage

    event ControllerSet(address controller);
    event KeeperSet(address indexed keeper, bool enabled);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event MaxInstantFeeSet(uint32 ppm);
    event Supplied(bytes32 indexed requestId, uint256 assets);
    event Deposited(uint256 assets, uint256 shares);
    event WithdrawRequested(bytes32 indexed requestId, uint256 reqId, SettleMode mode, uint256 shares, uint256 realized);
    event Claimed(uint256 indexed reqId, uint256 shares, uint256 realized);

    error NotOwner();
    error NotPendingOwner();
    error NotController();
    error ControllerLocked();
    error NotKeeper();
    error NotReady(uint256 reqId);
    error ShortShares(uint256 got, uint256 min);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyController() { if (msg.sender != controller) revert NotController(); _; }

    constructor() { _disableInitializers(); } // implementation is used only behind Proxy1967

    function initialize(address vault_, address cp_) external initializer {
        vault = INestVault(vault_);
        cp = INestComplianceProxy(cp_);
        assetToken = IERC20(INestVault(vault_).asset());
        share = IERC20(INestVault(vault_).share());
        owner = msg.sender;
        maxInstantFeePpm = 2_000; // instant redeem allowed up to 0.2% fee; above that, redemptions use the queue
    }

    /// @notice Controller (the product's MultichainAdapter) can be set only once; otherwise the owner could point it at
    ///         itself and withdraw the position.
    function setController(address c) external onlyOwner {
        if (controller != address(0)) revert ControllerLocked();
        controller = c;
        emit ControllerSet(c);
    }
    function setKeeper(address k, bool enabled) external onlyOwner { isKeeper[k] = enabled; emit KeeperSet(k, enabled); }
    /// @notice Two-step ownership transfer: takes effect only when the new owner calls acceptOwnership (protects against
    ///         a mistyped address). address(0) cancels.
    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }
    function setMaxInstantFeePpm(uint32 ppm) external onlyOwner { maxInstantFeePpm = ppm; emit MaxInstantFeeSet(ppm); }

    function name() external view returns (string memory) { return IERC20Metadata(address(share)).name(); }
    function asset() external view returns (address) { return address(assetToken); }

    // Supply

    /// @notice Receives assets and holds them idle (SYNC). MultichainAdapter approves then calls (pull); with the
    ///         transfer-then-call pattern the assets are already here, so the pull is skipped when there is no approval.
    ///         Valuation uses the actual balance, so both are safe.
    function requestSupply(uint256 assets, bytes32 requestId, address, address) external onlyController returns (uint256, SettleMode) {
        if (assetToken.allowance(msg.sender, address(this)) >= assets) assetToken.safeTransferFrom(msg.sender, address(this), assets);
        emit Supplied(requestId, assets);
        return (0, SettleMode.SYNC);
    }

    /// @notice Deposits all idle funds into Nest (keeper or owner). `complianceData` = attestation issued by Nest's
    ///         compliance service for this address and chain. Reverts if missing, expired or reused; funds stay idle
    ///         (valued at face and withdrawable).
    function depositIdle(bytes calldata complianceData) external returns (uint256 shares) {
        if (!isKeeper[msg.sender] && msg.sender != owner) revert NotKeeper();
        uint256 amt = assetToken.balanceOf(address(this));
        if (amt == 0) return 0;
        uint256 minShares = vault.previewDeposit(amt); // the proxy has no minShares argument; use the same-tx preview as the floor
        uint256 s0 = share.balanceOf(address(this));
        assetToken.forceApprove(address(cp), amt);
        cp.deposit(address(assetToken), amt, address(this), address(vault), complianceData);
        assetToken.forceApprove(address(cp), 0);
        shares = share.balanceOf(address(this)) - s0;
        if (shares < minShares) revert ShortShares(shares, minShares);
        emit Deposited(amt, shares);
    }

    // Withdraw

    /// @notice (1) idle, (2) instant redeem (SYNC), (3) queued redeem (ASYNC). Proceeds go directly to the controller.
    ///         Idle is sent first and shares are used only for the remainder (so donated dust shares cannot take over the
    ///         payout). Fees are absorbed by redeeming extra shares: net received >= requested (queued redeems vary with the
    ///         rate at fulfillment). If shares are insufficient, only what is held is used. For ASYNC, realized = expected
    ///         net amount for the ticket (current rate and queue fee); if 0, no ticket is created.
    function requestWithdraw(uint256 assets, bytes32 requestId, address, address)
        external onlyController returns (uint256 reqId, SettleMode mode, uint256 realized)
    {
        uint256 idle = Math.min(assetToken.balanceOf(address(this)), assets);
        if (idle != 0) assetToken.safeTransfer(controller, idle);
        uint256 need = assets - idle;
        uint256 bal = share.balanceOf(address(this));
        if (need != 0 && bal != 0) {
            (uint32 rate, uint256 flat) = vault.fees(FEE_INSTANT);
            if (maxInstantFeePpm != 0 && rate <= maxInstantFeePpm) {
                uint256 s = Math.min(_sharesFor(need, rate, flat), bal);
                share.forceApprove(address(vault), s);
                try vault.instantRedeem(s, controller, address(this)) returns (uint256 net, uint256) {
                    emit WithdrawRequested(requestId, 0, SettleMode.SYNC, s, idle + net);
                    return (0, SettleMode.SYNC, idle + net);
                } catch {} // e.g. insufficient buffer (assets held by the share token): fall back to the queue
            }
            (rate, flat) = vault.fees(FEE_QUEUE);
            uint256 q = Math.min(_sharesFor(need, rate, flat), bal);
            uint256 gross = vault.convertToAssets(q);
            uint256 fee = Math.mulDiv(gross, rate, 1e6, Math.Rounding.Ceil) + flat;
            uint256 payout = gross > fee ? Math.min(gross - fee, need) : 0;
            if (payout != 0) {
                share.forceApprove(address(vault), q);
                vault.requestRedeem(q, address(this), address(this));
                requestedCum += q;
                _reqs.push(Req(SafeCast.toUint128(q), SafeCast.toUint128(requestedCum)));
                reqId = _reqs.length;
                emit WithdrawRequested(requestId, reqId, SettleMode.ASYNC, q, idle);
                return (reqId, SettleMode.ASYNC, payout);
            }
        }
        emit WithdrawRequested(requestId, 0, SettleMode.SYNC, 0, idle);
        return (0, SettleMode.SYNC, idle);
    }

    /// @dev Shares needed to net `assets`: same inversion as Nest calculatePreFeeAmount, then convertToShares (rounded down) + 1 to round up.
    function _sharesFor(uint256 assets, uint32 rate, uint256 flat) internal view returns (uint256) {
        uint256 gross = assets + flat;
        if (rate != 0) gross = Math.mulDiv(gross - 1, 1e6, 1e6 - rate) + 1;
        return vault.convertToShares(gross) + 1;
    }

    /// @notice Whether all requests up to this ticket are fulfilled (fulfillment is done by the Nest operator, not by time).
    function isReady(uint256 reqId) public view returns (bool) {
        if (reqId == 0 || reqId > _reqs.length) return false;
        if (_reqs[reqId - 1].shares == 0) return false;
        uint256 need;
        for (uint256 i = head; i < reqId; i++) need += _reqs[i].shares;
        return need <= vault.claimableRedeemRequest(0, address(this));
    }

    /// @notice Claims a fulfilled ticket, sent directly to the controller. Paid pro rata by shares from the claimable pool
    ///         (average rate if fulfilled over several rounds).
    function claim(uint256 reqId) public onlyController returns (uint256 realized) {
        if (!isReady(reqId)) revert NotReady(reqId);
        Req storage r = _reqs[reqId - 1];
        uint256 s = r.shares;
        r.shares = 0;
        uint256 n = _reqs.length;
        uint256 h = head;
        while (h < n && _reqs[h].shares == 0) h++;
        head = h;
        realized = vault.redeem(s, controller, address(this));
        emit Claimed(reqId, s, realized);
    }

    function claimBatch(uint256[] calldata reqIds) external returns (uint256 total) {
        for (uint256 i; i < reqIds.length; i++) total += claim(reqIds[i]);
    }

    function pendingRequests() external view returns (uint256[] memory) { return _open(); }
    function pendingWithdraws() external view returns (uint256[] memory) { return _open(); }
    function pendingSupplies() external pure returns (uint256[] memory) { return new uint256[](0); } // supply is SYNC (idle)

    function _open() internal view returns (uint256[] memory ids) {
        uint256 n = _reqs.length;
        uint256 c;
        for (uint256 i = head; i < n; i++) if (_reqs[i].shares != 0) c++;
        ids = new uint256[](c);
        c = 0;
        for (uint256 i = head; i < n; i++) if (_reqs[i].shares != 0) ids[c++] = i + 1;
    }

    // Valuation

    /// @notice idle + (held + pending shares) x rate + claimable. The rate comes from the vault's accountant
    ///         (getRateInQuoteSafe), which reverts while paused so NAV is never reported from a stale rate.
    function totalAssets() public view returns (uint256) {
        uint256 s = share.balanceOf(address(this)) + vault.pendingRedeemRequest(0, address(this));
        return assetToken.balanceOf(address(this)) + vault.convertToAssets(s) + vault.maxWithdraw(address(this));
    }

    /// @notice A single asset position; same value as the MultichainAdapter.adapterValuations fallback, without a failing call frame.
    function assetPositions() external view returns (MsgCodec.AssetPosition[] memory pos) {
        uint256 amt = totalAssets();
        pos = new MsgCodec.AssetPosition[](1);
        pos[0] = MsgCodec.AssetPosition(address(assetToken), amt, 1e18, amt, true);
    }

    /// @notice Pre-settlement hook from pokeAdapters. No-op: deposits need an attestation (keeper), and the rate is read live.
    function rebalance() external {}
}
