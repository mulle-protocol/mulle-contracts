// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IHook, ICCCP_Receiver, IERC165 } from "../../../cccp/CCCPTypes.sol";
import { LibDiamond } from "../../../diamond/libraries/LibDiamond.sol";
import { TrancheAssetsView } from "../../../libraries/TrancheAssetsView.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { MultichainAdapter } from "../../../MultichainAdapter.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

/// @title  AdminFacet
/// @notice Spoke Manager wiring, protocol settings and guardian functions. Products are not configured here; they are
///         created only by hub config messages (PRODUCT_CONFIG) and deployProduct. Everything here is protocol-level
///         (routes, beacons, hooks, pause).
contract AdminFacet is ManagerBase {
    using SafeERC20 for IERC20;

    /// @notice One-time wiring after the diamond cut; owner only. Also registers the ERC-165 interfaces the CCCP hook checks on the receiver.
    function initialize(address asset_, address hook_, uint64 localChainId_, uint64 hubChainId_, address hubOrchestrator_)
        external onlyOwner
    {
        ManagerStorage.Layout storage s = _s();
        if (s.asset != address(0)) revert AlreadyInitialized();
        if (asset_ == address(0) || hook_ == address(0) || hubOrchestrator_ == address(0)) revert ZeroAddress();
        LibDiamond.DiamondStorage storage ds = LibDiamond.diamondStorage();
        ds.supportedInterfaces[type(ICCCP_Receiver).interfaceId] = true;
        ds.supportedInterfaces[type(IERC165).interfaceId] = true;
        s.asset = asset_;
        s.hook = IHook(hook_);
        s.cccpAsset = IERC20(asset_);
        s.localChainId = localChainId_;
        s.hubChainId = hubChainId_;
        s.hubOrchestrator = hubOrchestrator_;
        s.cccpAdmin = msg.sender;
        s.reentrancy = 1;
    }

    // ── protocol settings ──
    function setBeacons(address vaultBeacon, address shareBeacon, address mcAdapterBeacon) external onlyOwner {
        (_s().vaultBeacon, _s().shareBeacon, _s().mcAdapterBeacon) = (vaultBeacon, shareBeacon, mcAdapterBeacon);
        emit BeaconsSet(vaultBeacon, shareBeacon, mcAdapterBeacon);
    }
    /// @notice The whitelist hook cannot be replaced by a different hook: existing shares keep the hook set at deployment,
    ///         so grants would go to a hook they do not read. Clearing it to 0 is allowed (new shares get no hook and
    ///         investor eligibility is checked at the vault). Existing shares are released separately with
    ///         share.setHook(0). The fee sponsor hook can be changed at any time.
    function setHooks(address whitelistHook, address feeSponsorHook) external onlyOwner {
        address cur = _s().whitelistHook;
        if (cur != address(0) && cur != whitelistHook && whitelistHook != address(0)) revert WhitelistHookLocked(cur);
        (_s().whitelistHook, _s().feeSponsorHook) = (whitelistHook, feeSponsorHook);
        emit HooksSet(whitelistHook, feeSponsorHook);
    }
    function setGuardian(address g) external onlyOwner { _s().guardian = g; emit GuardianSet(g); }
    /// @notice Emergency (owner): removes a retired adapter from the MultichainAdapter list when its totalAssets() reverts
    ///         and blocks respond and withdrawals on this chain. Assets left in that adapter drop out of the chain NAV
    ///         (recorded as a loss next round, which may trip the circuit breaker). Prefer fixing the adapter if possible.
    function dropRetiredAdapter(uint64 productId, address adapter) external onlyOwner {
        MultichainAdapter(_deployed(productId).mcAdapter).dropRetired(adapter);
        emit RetiredAdapterDropped(productId, adapter);
    }
    /// @notice Emergency (owner): marks a ROUTE that can never be applied (keeps reverting, not recoverable) as applied,
    ///         opening the respond gate. Only for sequence numbers up to what the latest COLLECT requires and not yet
    ///         applied. Try the hub's retryRoute and recoverMessage first.
    ///         message = bytes of the hub's RouteSent event for that sequence number. The hub has already booked the
    ///         instruction, so the spoke settles it within this chain, in the same buckets, without the failed external
    ///         calls (adapter supply or transfer):
    ///         1. Adapter => payout leg: added to MultichainAdapter.payoutOwed so the next respond withdraws it, capped at
    ///            freeAssets (cash + adapter value - unrealized tickets - existing payoutOwed) so bad bytes cannot create
    ///            debt that does not exist. The amount actually added is reported in RouteSkipApplied.
    ///         2. Hold => payout leg (any chain): credited to this chain's payout funds. If it was for another chain, the
    ///            hub's provision is already on the receiving chain; the hub's next settlement moves the funds, or the
    ///            hub re-aligns with resetProvision if redemptions are carried over on this chain.
    ///         3. Hold => adapter leg (any chain): sent as cash to the MultichainAdapter (no supply call); it counts toward
    ///            NAV and withdrawable assets and is used first for redemptions.
    ///         4. Payout => another chain's payout (settlement transfer): stays in payout funds. Same as case 2 on the hub
    ///            side; if the receiving chain's redemptions carry over unfunded, use the hub's resetProvision.
    ///         Only product, kind and sequence number are checked; the spoke does not know the hub's hash. The owner is
    ///         trusted here (same party that controls diamond cuts).
    function skipRoute(uint64 productId, uint256 seq, bytes calldata message) external onlyOwner {
        ManagerStorage.Product storage P = _deployed(productId);
        MsgCodec.CccpPayload memory p = MsgCodec.decode(message);
        if (p.kind != MsgCodec.ROUTE || p.productId != productId || p.amount != seq) revert RouteMismatch(seq);
        if (seq == 0 || seq > P.collectReq[P.latestCollectSid].routes || !_markRoute(P, seq)) revert RouteNotDue(seq);
        P.routesIn++;
        uint8 from = uint8(p.aux);
        (uint256 toPayout, uint256 toCash, uint256 owed) = (0, 0, 0);
        for (uint256 i = 0; i + 2 < p.nums.length; i += 3) {
            uint256 a = p.nums[i + 1];
            if (from == MsgCodec.BUCKET_ADAPTER) { owed += a; continue; }
            if (from != MsgCodec.BUCKET_HOLD) continue; // case 4
            if (a > P.depositHold) a = P.depositHold;
            P.depositHold -= a;
            if (uint8(p.nums[i + 2]) == MsgCodec.BUCKET_PAYOUT) toPayout += a; else toCash += a;
        }
        if (owed != 0) {
            uint256 free = MultichainAdapter(P.mcAdapter).freeAssets();
            if (owed > free) owed = free;
            if (owed != 0) MultichainAdapter(P.mcAdapter).addPayoutOwed(owed);
        }
        P.payoutAvail += toPayout; // hold and payout are both product cash (poolCash); only the bucket changes
        if (toCash != 0) { _cashOut(P, toCash); IERC20(_assetOf(P)).safeTransfer(P.mcAdapter, toCash); }
        emit RouteSkipped(productId, seq);
        emit RouteSkipApplied(productId, seq, toPayout, toCash, owed);
    }

    /// @notice Addresses allowed to call retryResponse; several may be registered. respond itself is open to anyone.
    function setKeeper(address k, bool enabled) external onlyOwner { _s().keepers[k] = enabled; emit KeeperSet(k, enabled); }
    /// @notice Changes the account that sets routes and recovers stuck messages (diamond owner only).
    function setCccpAdmin(address a) external onlyOwner {
        if (a == address(0)) revert ZeroAddress();
        _s().cccpAdmin = a;
        emit CccpAdminSet(a);
    }

    /// @notice Token carried by CCCP; by default the base asset. Set separately when the CCCP token differs from the CCTP USDC.
    ///         feeTank is held in this token, so it can only be changed while all feeTanks are empty.
    function setCccpAsset(address token) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (_s().feeTankTotal != 0) revert FeeTankNotEmpty();
        // cannot change while products use the current token as their asset; their BRIDGE and ROUTE would all fail with BridgeUnsupported
        address cur = address(_s().cccpAsset);
        if (cur != _s().asset && _s().cashTotalOf[cur] != 0) revert CccpAssetInUse(cur);
        _s().cccpAsset = IERC20(token);
        emit CccpAssetSet(token);
    }

    /// @notice Pause by guardian or owner; unpause by owner only. productId 0 = all products.
    function setPaused(uint64 productId, bool p) external onlyGuardian {
        if (!p && msg.sender != LibDiamond.contractOwner()) revert NotOwner();
        if (productId == 0) _s().paused = p;
        else _s().products[productId].paused = p;
        emit PausedSet(productId, p);
    }

    /// @notice Route to a destination chain and message cost (minimum transfer, max tx fee). Protocol-level, not per product.
    function setRoute(uint64 dstChainId, bytes4 chainIndex, bytes16 method, bytes32 tok0, bytes32 tok1, uint256 minAmount, uint256 maxTxFee)
        external onlyCccpAdmin
    {
        _s().routeOf[dstChainId] = ManagerStorage.Route(chainIndex, method, tok0, tok1, minAmount, maxTxFee, true);
        _s().chainIdOfIndex[chainIndex] = dstChainId;
        emit RouteSet(dstChainId, chainIndex, method, tok0, tok1, minAmount, maxTxFee);
    }

    /// @notice One-time initialization of cashTotalOf for the base asset when per-asset totals are introduced on a Manager
    ///         whose products all use the base asset (owner or diamondCut init). Without it, _cashOut underflows
    ///         cashTotalOf[asset] and _free() counts product cash as surplus.
    ///         Idempotent: base asset total = cashTotal - CCCP token total (when the tokens differ). Intended to run in
    ///         the diamondCut init; safe to call again.
    function migrateCashTotalOf() external onlyOwner {
        ManagerStorage.Layout storage s = _s();
        uint256 other = address(s.cccpAsset) != s.asset ? s.cashTotalOf[address(s.cccpAsset)] : 0;
        uint256 want = s.cashTotal - other;
        if (s.cashTotalOf[s.asset] == want) return;
        s.cashTotalOf[s.asset] = want;
        emit CashTotalMigrated(s.asset, want);
    }

    /// @notice Withdraws base asset surplus outside product cash (owner). Cannot touch product poolCash.
    function sweepDust(address to, uint256 amount) external onlyOwner {
        if (amount > _free()) revert SweepExceedsDust();
        IERC20(_s().asset).safeTransfer(to, amount);
        emit DustSwept(to, amount);
    }

    /// @notice Recovers tokens sent by mistake (owner). The base asset and CCCP asset are tracked, so use sweepDust for them.
    ///         For tokens used as a product asset, only the surplus outside those products' cash can be withdrawn.
    function sweepToken(address token, address to, uint256 amount) external onlyOwner {
        if (token == _s().asset || token == address(_s().cccpAsset)) revert BadToken(token);
        if (amount > _freeOf(token)) revert SweepExceedsDust();
        IERC20(token).safeTransfer(to, amount);
        emit TokenSwept(token, to, amount);
    }

    // ── views called by vaults and shares ──
    function vaultFor(address share_, address asset_) external view returns (address) {
        address v = _s().vaultOfShare[share_];
        if (v == address(0)) return address(0);
        return asset_ == _assetOf(_s().products[_s().vaultInfo[v].productId]) ? v : address(0);
    }
    /// @notice Backs TrancheVault.totalAssets(): local shares x last settled price.
    function trancheAssets(address vault) external view returns (uint256) {
        ManagerStorage.VaultInfo memory vi = _s().vaultInfo[vault];
        if (!vi.registered) return 0;
        return TrancheAssetsView.trancheAssets(vault, _s().products[vi.productId].lastSharePrice[vi.tranche]);
    }
}
