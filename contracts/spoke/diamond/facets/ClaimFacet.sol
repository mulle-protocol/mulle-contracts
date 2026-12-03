// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ITrancheVault } from "../../../interfaces/ITrancheVault.sol";
import { IShareToken } from "../../../interfaces/IShareToken.sol";
import { SettleApplyLib } from "../../../libraries/SettleApplyLib.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

/// @title  ClaimFacet
/// @notice Claims of settled requests and ERC-7540 views. Product and tranche are derived from the calling vault.
///         Views take (vault, controller), since one Manager serves all products and a tranche index alone is ambiguous.
contract ClaimFacet is ManagerBase {
    using SafeERC20 for IERC20;

    function claimDeposit(address controller, address receiver) external nonReentrant returns (uint256 shares) {
        (uint64 pid, uint8 t, ManagerStorage.Product storage P) = _vault();
        _live(P);
        (shares, ) = _drainClaimable(pid, P.userDepReqs[t][controller]);
        IShareToken(ITrancheVault(msg.sender).share()).mint(receiver, shares);
        emit DepositReceived(pid, _s().localChainId, msg.sender, controller, receiver, shares);
    }

    function claimRedeem(address controller, address receiver) external nonReentrant returns (uint256 assets) {
        (uint64 pid, uint8 t, ManagerStorage.Product storage P) = _vault();
        _live(P);
        uint256 escrowShares;
        (assets, escrowShares) = _drainClaimable(pid, P.userRedReqs[t][controller]);
        // pay only from this product's payoutReserve; revert if short (never from deposit hold, payout funds or other products' cash)
        if (assets > P.payoutReserve) revert PayoutShort(assets, P.payoutReserve);
        P.payoutReserve -= assets;
        P.owedAssets = P.owedAssets > assets ? P.owedAssets - assets : 0;
        IShareToken(ITrancheVault(msg.sender).share()).burn(address(this), escrowShares);
        _cashOut(P, assets);
        IERC20(_assetOf(P)).safeTransfer(receiver, assets);
        emit RedeemReceived(pid, _s().localChainId, msg.sender, controller, receiver, assets);
    }

    /// @notice Takes back a request the hub returned: assets for a deposit, the escrowed shares for a redeem. As with
    ///         claimRedeem, the controller (or an operator it approved on the vault) chooses the receiver: shares must
    ///         pass the whitelist hook, so a controller outside the whitelist cannot receive them directly.
    ///         Refunded requests do not appear in the ERC-7540 views (pendingDepositRequest, claimable*), and the vault
    ///         does not forward this function: a contract controller that only uses the vault interface must call this
    ///         Manager's claimRefund directly (find the request through the RequestRefundable event).
    function claimRefund(bytes32 requestId, address receiver) external nonReentrant {
        SettleApplyLib.Req memory r = _s().reqOf[requestId];
        if (r.status != SettleApplyLib.REFUNDABLE) revert NothingClaimable();
        uint64 pid = uint64(uint256(requestId) >> 192);
        ManagerStorage.Product storage P = _s().products[pid];
        _live(P);
        if (msg.sender != r.controller && !ITrancheVault(P.vaultOf[r.tranche]).isOperator(r.controller, msg.sender)) revert NotController();
        if (receiver == address(0)) revert NoReceiver();
        _drop(r.kind == 1 ? P.userDepReqs[r.tranche][r.controller] : P.userRedReqs[r.tranche][r.controller], requestId);
        delete _s().reqOf[requestId];
        if (r.kind == 1) {
            P.refundOwed -= r.outAmt; // _recvRefund added the same amount; kept apart from payout funds, so no other claim can take it first
            if (r.outAmt != 0) { // a refund the empty hold could not pay; the request still closes on a token that rejects zero transfers
                _cashOut(P, r.outAmt);
                IERC20(_assetOf(P)).safeTransfer(receiver, r.outAmt);
            }
        } else {
            IERC20(ITrancheVault(P.vaultOf[r.tranche]).share()).safeTransfer(receiver, r.outAmt);
        }
        emit RefundClaimed(requestId, pid, r.controller, receiver, r.kind, r.outAmt);
    }

    function _drop(bytes32[] storage list, bytes32 id) private {
        for (uint256 i = 0; i < list.length; i++) if (list[i] == id) { list[i] = list[list.length - 1]; list.pop(); return; }
    }

    /// @notice Claims fee shares held for msg.sender (curator or protocol). `to` must pass the share whitelist.
    function claimFeeShares(uint64 productId, uint8 tranche, address to) external nonReentrant returns (uint256 shares) {
        ManagerStorage.Product storage P = _deployed(productId);
        shares = P.feeShares[tranche][msg.sender];
        if (shares == 0) revert NothingClaimable();
        P.feeShares[tranche][msg.sender] = 0;
        IERC20(ITrancheVault(P.vaultOf[tranche]).share()).safeTransfer(to, shares);
        emit FeeSharesClaimed(productId, tranche, msg.sender, to, shares);
    }
    function feeSharesOf(uint64 productId, uint8 tranche, address who) external view returns (uint256) {
        return _s().products[productId].feeShares[tranche][who];
    }

    /// @dev Collects and removes all CLAIMABLE entries from the list and returns (sum outAmt, sum inAmt). Reverts by status if none.
    function _drainClaimable(uint64 pid, bytes32[] storage list) internal returns (uint256 outSum, uint256 inSum) {
        bool anyPending;
        for (uint256 i = list.length; i > 0; ) {
            i--;
            SettleApplyLib.Req storage r = _s().reqOf[list[i]];
            if (r.status == SettleApplyLib.CLAIMABLE) {
                outSum += r.outAmt;
                inSum += r.inAmt;
                emit RequestClaimed(list[i], pid, r.controller, r.inAmt, r.outAmt);
                delete _s().reqOf[list[i]];
                list[i] = list[list.length - 1]; // swap and pop
                list.pop();
            } else if (r.status == SettleApplyLib.PENDING) {
                anyPending = true;
            }
        }
        if (outSum == 0 && inSum == 0) {
            if (anyPending) revert NotSettled();
            revert NothingClaimable();
        }
    }

    // ── Views (ERC-7540), keyed by (vault, controller) ──
    function pendingDepositRequest(address vault, address c) external view returns (uint256) { return _sum(vault, c, true, SettleApplyLib.PENDING, false); }
    function claimableDepositShares(address vault, address c) external view returns (uint256) { return _sum(vault, c, true, SettleApplyLib.CLAIMABLE, true); }
    function claimableDepositAssets(address vault, address c) external view returns (uint256) { return _sum(vault, c, true, SettleApplyLib.CLAIMABLE, false); }
    function pendingRedeemRequest(address vault, address c) external view returns (uint256) { return _sum(vault, c, false, SettleApplyLib.PENDING, false); }
    function claimableRedeemAssets(address vault, address c) external view returns (uint256) { return _sum(vault, c, false, SettleApplyLib.CLAIMABLE, true); }
    function claimableRedeemShares(address vault, address c) external view returns (uint256) { return _sum(vault, c, false, SettleApplyLib.CLAIMABLE, false); }

    /// @notice Open request IDs of a user (kind: 1 = deposit, 0 = redeem).
    function userRequests(address vault, address c, uint8 kind) external view returns (bytes32[] memory) {
        ManagerStorage.VaultInfo memory vi = _s().vaultInfo[vault];
        ManagerStorage.Product storage P = _s().products[vi.productId];
        return kind == 1 ? P.userDepReqs[vi.tranche][c] : P.userRedReqs[vi.tranche][c];
    }

    function _sum(address vault, address c, bool dep, uint8 status_, bool outAmt_) internal view returns (uint256 sum) {
        ManagerStorage.VaultInfo memory vi = _s().vaultInfo[vault];
        if (!vi.registered) return 0;
        ManagerStorage.Product storage P = _s().products[vi.productId];
        bytes32[] storage list = dep ? P.userDepReqs[vi.tranche][c] : P.userRedReqs[vi.tranche][c];
        for (uint256 i = 0; i < list.length; i++) {
            SettleApplyLib.Req storage r = _s().reqOf[list[i]];
            if (r.status == status_) sum += outAmt_ ? r.outAmt : r.inAmt;
        }
    }
}
