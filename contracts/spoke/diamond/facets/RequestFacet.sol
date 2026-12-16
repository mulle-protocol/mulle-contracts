// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { MultichainAdapter } from "../../../MultichainAdapter.sol";
import { SettleApplyLib } from "../../../libraries/SettleApplyLib.sol";
import { ITrancheVault } from "../../../interfaces/ITrancheVault.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

interface IRedeemingToken {
    function redeemOwnerBalance() external view returns (uint256);
}

interface IShareGate {
    function detectTransferRestriction(address from, address to, uint256 value) external view returns (uint8);
    function hook() external view returns (address);
}

/// @title  RequestFacet
/// @notice User deposit and redeem requests, and draining of ASYNC withdrawals. The product is derived from the calling
///         vault. Money returned from adapters is counted by the increase in this Manager's balance, not by
///         MultichainAdapter return values; trusting return values would let an error in one product take another
///         product's cash.
contract RequestFacet is ManagerBase {
    using SafeERC20 for IERC20;

    /// @dev virtual only so a test facet (mocks/RequestFacetNoSeniorGate) can disable the senior gate.
    function _seniorNeedsHubCap() internal pure virtual returns (bool) { return true; }

    /// @notice Deposited assets are held by this Manager (depositHold) and only the request is sent to the hub. At round
    ///         close the hub sends per-chain ROUTEs: this chain's share goes to the adapter or payout funds, other chains'
    ///         shares go via the product's bridge mode (CCTP, or CCCP through the hub). With bridge mode NONE everything
    ///         stays on this chain.
    ///         Gates (deposits cannot be cancelled, so they are checked at request time): rejected before seeding, rejected
    ///         during a hub JR-loss halt, and rated tranches are limited to this chain's cap set by the hub (JR/SR buffer).
    function requestDeposit(address controller, address /*owner*/, uint256 assets) external nonReentrant {
        (uint64 pid, uint8 t, ManagerStorage.Product storage P) = _vault();
        _live(P);
        if (assets < P.minRequest) revert BelowMinRequest();
        if (P.maxRequest != 0 && assets > P.maxRequest) revert AboveMaxRequest(assets, P.maxRequest);
        _checkInvestor(controller); // a non-permitted deposit would be approved but then blocked at share claim (checkTransfer), locking funds; reject it here
        // minRequest 0 means the product needs no seed
        if (P.minRequest > 0 && !P.seeded) revert NotSeeded();
        if (P.depositsHalted) revert DepositsHalted();
        // A chain added to a running product receives the hub's deposit limits (JR-loss halt, SR cap) with its first COLLECT.
        // Deposits accepted before that cannot be cancelled and would bypass the limits.
        if (P.gateFirst && !P.gateSet) revert GateNotSet();
        if (t + 1 < P.trancheCount) {
            // Before the hub's SR cap (first COLLECT) arrives, SR deposits are refused; otherwise they would be approved regardless of JR size.
            if (!P.gateSet) { if (_seniorNeedsHubCap()) revert GateNotSet(); }
            else {
                if (assets > P.seniorCap) revert SeniorCapReached(P.seniorCap);
                P.seniorCap -= assets;
            }
        }
        _deposit(pid, t, P, controller, assets, msg.sender);
        _tankFloor(pid, P);
    }

    /// @dev User requests spend the product's feeTank for message costs (route minimum transfer). A request is rejected if
    ///      feeTank falls below twice the minimum transfer (two response chunks) afterwards, so repeated minimum-size
    ///      requests cannot drain feeTank and stop respond. respond, settlement and claims skip this check. At the floor
    ///      only new requests are blocked; anyone can top up with fundFeeTank.
    function _tankFloor(uint64 pid, ManagerStorage.Product storage P) internal view {
        uint256 need = 2 * _s().routeOf[_s().hubChainId].minAmount;
        if (P.feeTank < need) revert NoFeeTank(pid, need, P.feeTank);
    }

    /// @notice Seeds a product: deposits minRequest per tranche in this Manager's name. The controller is this Manager, so
    ///         nobody can claim and the shares are never minted, making the units non-redeemable. This keeps units from
    ///         approaching zero and prevents price spikes, ownerless NAV, and donation attacks that dilute the next depositor.
    ///         Once per chain, callable by anyone (the curator); user deposits are rejected until then.
    function seedProduct(uint64 productId) external nonReentrant {
        ManagerStorage.Product storage P = _deployed(productId);
        _live(P);
        if (P.seeded) revert AlreadySeeded();
        P.seeded = true;
        uint256 a = P.minRequest;
        IERC20(_assetOf(P)).safeTransferFrom(msg.sender, address(this), a * P.trancheCount);
        for (uint8 t = 0; t < P.trancheCount; t++) _deposit(productId, t, P, address(this), a, P.vaultOf[t]);
        emit ProductSeeded(productId, msg.sender, a);
    }

    function _deposit(uint64 pid, uint8 t, ManagerStorage.Product storage P, address controller, uint256 assets, address vault) internal {
        bytes32 requestId = _newRequestId(pid, P);
        _s().reqOf[requestId] = SettleApplyLib.Req(SettleApplyLib.PENDING, 1, t, controller, assets, 0);
        P.userDepReqs[t][controller].push(requestId);
        _cashIn(P, assets); // the vault has already transferred the assets to this Manager
        P.depositHold += assets;
        P.depositCum += assets;
        _toHub(pid, MsgCodec.encodeDepositReq(pid, requestId, assets, controller, vault), 0);
        emit DepositRequested(requestId, _s().localChainId, vault, controller, assets);
    }

    /// @notice Redeem request. Investors removed from the whitelist cannot redeem either: the share hook rejects the
    ///         transfer when the vault moves the shares to this Manager.
    function requestRedeem(address controller, address owner, uint256 shares) external nonReentrant {
        (uint64 pid, uint8 t, ManagerStorage.Product storage P) = _vault();
        _live(P);
        // The minimum is in asset terms (as for deposits); comparing share counts would stop minimum depositors from redeeming
        // when the price is above 1.
        // Full redemptions skip the check: after a price drop, a holder with only the minimum amount would fall below it (_holdsMore).
        // To request again they must deposit at least the minimum, and the feeTank floor (_tankFloor) still applies.
        uint256 px = P.lastSharePrice[t];
        uint256 value = px == 0 ? shares : shares * px / WAD;
        if (value < P.minRequest && _holdsMore(owner)) revert BelowMinRequest();
        // the max also applies to a full redeem; a large holding is redeemed in several requests
        if (P.maxRequest != 0 && value > P.maxRequest) revert AboveMaxRequest(value, P.maxRequest);
        bytes32 requestId = _newRequestId(pid, P);
        _s().reqOf[requestId] = SettleApplyLib.Req(SettleApplyLib.PENDING, 0, t, controller, shares, 0);
        P.userRedReqs[t][controller].push(requestId);

        // No withdrawal at request time; the hub orders it per chain at round close (deposit hold, then this chain's adapter, then other chains).
        _toHub(pid, MsgCodec.encodeRedeemReq(pid, requestId, shares, controller, msg.sender), 0);
        emit RedeemRequested(requestId, _s().localChainId, msg.sender, controller, shares);
        _tankFloor(pid, P);
    }

    /// @dev True if the owner still holds shares after this redemption (not a full exit). The vault has already moved the
    ///      shares, so an owner share balance of 0 means a full exit. If the owner is a registered PartnerShareToken, it
    ///      also holds other holders' shares, so the redeeming holder's wrapped token balance is used instead.
    function _holdsMore(address owner) private view returns (bool) {
        if (ITrancheVault(msg.sender).isPartnerToken(owner)) return IRedeemingToken(owner).redeemOwnerBalance() != 0;
        return IERC20(ITrancheVault(msg.sender).share()).balanceOf(owner) != 0;
    }

    /// @dev Checks the mint restriction on the vault's share in advance. It uses the same hook and registry the mint at
    ///      claim time uses, so an approved deposit is not blocked at claim (based on that share's own hook). Without a
    ///      share hook, the vault's gate (InvestorGate) checks investors; a vault with neither would accept anyone, so it
    ///      is refused.
    function _checkInvestor(address who) internal view {
        IShareGate sh = IShareGate(ITrancheVault(msg.sender).share());
        if (sh.hook() == address(0) && ITrancheVault(msg.sender).gate() == address(0)) revert NoInvestorCheck();
        if (sh.detectTransferRestriction(address(0), who, 0) != 0) revert NotWhitelisted(who);
    }

    /// @notice Drains ready ASYNC withdrawal tickets into this chain's payout funds (keeper or owner). Does not re-request
    ///         withdrawals that could not start (payoutOwed); respond (anyone) does that once per round, so repeated
    ///         permissionless calls cannot pile up queue tickets.
    function drainPayoutAsync(uint64 productId) external onlyKeeper nonReentrant {
        ManagerStorage.Product storage P = _deployed(productId);
        MultichainAdapter mc = MultichainAdapter(P.mcAdapter);
        uint256 before = _bal(P);
        mc.receiveReady(0);
        _creditPayout(productId, P, _bal(P) - before);
    }

    /// @dev requestId = productId (64 bits) | chainId (64 bits) | seq (128 bits, per product). Fixed encoding shared with the hub.
    function _newRequestId(uint64 pid, ManagerStorage.Product storage P) internal returns (bytes32) {
        return bytes32((uint256(pid) << 192) | (uint256(_s().localChainId) << 128) | uint256(++P.reqSeq));
    }
}
