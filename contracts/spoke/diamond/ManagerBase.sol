// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MultichainAdapter } from "../../MultichainAdapter.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    User_Request, Instruction, Task_Params, Variants,
    ChainIndex, RBCmethod, Asset_Index
} from "../../cccp/CCCPTypes.sol";
import { LibDiamond } from "../../diamond/libraries/LibDiamond.sol";
import { ManagerStorage } from "./ManagerStorage.sol";
import { ITokenMessengerV2 } from "../../interfaces/ICctp.sol";
import { MsgCodec } from "../../MsgCodec.sol";
import { BridgeRouteLib } from "../../libraries/BridgeRouteLib.sol";

/// @title  ManagerBase
/// @notice Shared base for spoke Manager facets: events, errors, guards, cash accounting and outgoing transfers.
///         One Manager serves every product on its chain, so settlement and balance events carry an indexed
///         productId. Events that carry a requestId or vault identify the product through those.
abstract contract ManagerBase {
    using SafeERC20 for IERC20;
    uint256 internal constant WAD = 1e18;

    // ── product deployment ──
    event ProductConfigured(uint64 indexed productId, uint8 trancheCount);
    event ProductAssetSet(uint64 indexed productId, address asset, uint8 bridge); // product asset chosen from the config message's bridge mode
    event CashTotalMigrated(address asset, uint256 total); // one-time migration of per-asset cash totals
    event ProductDeployed(uint64 indexed productId, address[] vaults, address[] shares, address mcAdapter);
    /// @dev Deployment did not complete in the config message delivery tx; anyone may finish it with deployProduct.
    event ProductDeployDeferred(uint64 indexed productId);
    /// @dev Owner corrected the initial adapter allocation of a CONFIGURED product (when the config values make deployment fail).
    event InitAllocationSet(uint64 indexed productId, address[] adapters, uint16[] weightBps);

    // ── requests and claims (product identified by requestId or vault) ──
    event DepositRequested(bytes32 indexed requestId, uint64 chainId, address indexed vault, address indexed controller, uint256 assets);
    event RedeemRequested(bytes32 indexed requestId, uint64 chainId, address indexed vault, address indexed controller, uint256 shares);
    event DepositReceived(uint64 indexed productId, uint64 chainId, address indexed vault, address indexed controller, address receiver, uint256 shares);
    event RedeemReceived(uint64 indexed productId, uint64 chainId, address indexed vault, address indexed controller, address receiver, uint256 assets);
    /// @dev A request the hub returned instead of approving it (REQUEST_REFUND). amount = what can be taken back: assets
    ///      for a kind 1 deposit (less than requested if the hold was short, see RefundShort), escrowed shares for a
    ///      kind 0 redeem.
    event RequestRefundable(bytes32 indexed requestId, uint64 indexed productId, address indexed controller, uint8 kind, uint256 amount);
    event RefundClaimed(bytes32 indexed requestId, uint64 indexed productId, address indexed controller, address receiver, uint8 kind, uint256 amount);
    /// @dev A refunded deposit is paid `shortfall` less because the deposit hold was short: a sign that the books are
    ///      off (the hold is a product total, so it does not mean this request caused it). The deposit total drops by
    ///      the whole request, so the shortfall shows up as a hub NAV increase at the next settle (it goes to the
    ///      existing holders if the missing cash is still somewhere in the product). The owner makes the controller
    ///      whole separately; after the claim, the unpaid amount is recorded only in this log.
    ///      depositShort = the amount by which the deposit total had to be clamped to zero (0 with correct books); the
    ///      hub's unapproved deposit figure is off by the same amount.
    event RefundShort(bytes32 indexed requestId, uint64 indexed productId, uint256 shortfall, uint256 depositShort);
    /// @dev A ROUTE asked for `wanted` from a bucket (`from`: deposit hold or payout funds) that held less, so only
    ///      `taken` moved: a sign that the books are off.
    event RouteShort(uint64 indexed productId, uint8 from, uint256 wanted, uint256 taken);
    /// @dev A claim collects all CLAIMABLE requests of a controller (ERC-7540 requestId 0). Emitted once per request,
    ///      before DepositReceived/RedeemReceived in the same tx. inAmt = requested amount (deposit assets or
    ///      redeem shares), outAmt = amount received (shares or assets).
    event RequestClaimed(bytes32 indexed requestId, uint64 indexed productId, address indexed controller, uint256 inAmt, uint256 outAmt);
    event WhitelistApplied(uint64 chainId, address indexed vault, address indexed who, bool grant, uint256 nonce);
    event WhitelistStale(uint64 chainId, address indexed vault, address indexed who, uint256 nonce, uint256 latest);
    /// @dev Whitelist message dropped because there is nowhere to apply it (no global share hook and no gate on the vault).
    ///      The nonce is not advanced, so the message can be applied when resent after a gate is set.
    event WhitelistDropped(uint64 chainId, address indexed vault, address indexed who, bool grant, uint256 nonce);
    event RetiredAdapterDropped(uint64 indexed productId, address adapter); // owner removed a retired adapter from the MultichainAdapter list

    // ── settlement ──
    /// @dev Emitted once after respond() fixes the NAV. respChunkCount = number of RESPONSE chunks.
    event NavReported(uint64 indexed productId, uint256 indexed settlementId, uint256 chainNav, uint32 respChunkCount);
    /// @dev Emitted per FINALIZE chunk. requestIds = only the requests that became CLAIMABLE in this delivery.
    event SettleApplied(uint64 indexed productId, uint256 indexed settlementId, uint256 depositCount, uint256 redeemCount, uint32 chunkIndex, uint32 chunkCount, bytes32[] requestIds);
    event PayoutRealized(uint64 indexed productId, uint256 realized);
    event DustAccrued(uint64 indexed productId, uint8 tag, uint256 amount);
    /// @dev Non-redeemable seed deposit of `amount` per tranche. The controller is this Manager, so the shares are never claimed or minted.
    event ProductSeeded(uint64 indexed productId, address indexed from, uint256 amount);
    event DepositGateSet(uint64 indexed productId, uint256 indexed settlementId, bool halted, uint256 seniorCap);

    // ── admin ──
    /// @dev productId 0 = global pause.
    event PausedSet(uint64 indexed productId, bool paused);
    event GuardianSet(address guardian);
    event RequestLimitsSet(uint64 indexed productId, uint256 minRequest, uint256 maxRequest);
    event BeaconsSet(address vaultBeacon, address shareBeacon, address mcAdapterBeacon);
    event CccpAssetSet(address token);
    event HooksSet(address whitelistHook, address feeSponsorHook);
    event CccpAdminSet(address admin);
    event DustSwept(address indexed to, uint256 amount);
    event TokenSwept(address indexed token, address indexed to, uint256 amount);
    event FeeTankFunded(uint64 indexed productId, address indexed from, uint256 amount);
    event FeeTankCharged(uint64 indexed productId, uint256 amount);
    event FeeSharesMinted(uint64 indexed productId, uint8 tranche, address indexed recipient, uint256 shares);
    event FeeSharesClaimed(uint64 indexed productId, uint8 tranche, address indexed recipient, address to, uint256 shares);
    event FeeSharesPushed(uint64 indexed productId, uint8 tranche, address indexed recipient, uint256 shares);  // sent directly to a contract recipient; it splits them in its own distribute()
    event PartnerReportSkipped(uint64 indexed productId, uint256 indexed settlementId);                         // respond could not read partner volumes and reported an empty list
    event CccpSent(uint64 indexed dstChainId, address indexed to, uint256 amount, bytes message);
    event CccpReceived(uint64 indexed srcChainId, address indexed sender, uint256 declared, uint256 received, bytes message);
    event CctpSent(uint64 indexed productId, uint64 indexed dstChainId, uint8 purpose, bytes32 ref, uint256 amount);
    event CctpReceived(uint64 indexed productId, uint64 indexed srcChainId, uint8 purpose, bytes32 ref, uint256 amount, uint256 received);
    event CccpBridgeSent(uint64 indexed productId, uint64 indexed dstChainId, uint8 purpose, bytes32 ref, uint256 amount);
    event CccpBridgeReceived(uint64 indexed productId, uint64 indexed srcChainId, uint8 purpose, bytes32 ref, uint256 amount, uint256 received);
    /// @dev Sent / received through a route table bridge adapter (BRIDGE_ROUTED). BridgeSent is emitted by BridgeRouteLib
    ///      and declared here so it appears in the ABI. If received < amount, the difference is the bridge fee:
    ///      cumulative totals record amount, cash increases only by received.
    event BridgeSent(uint64 indexed productId, uint64 indexed dstChainId, uint8 purpose, bytes32 ref, uint256 amount, address adapter);
    event BridgeReceived(uint64 indexed productId, uint64 indexed srcChainId, uint8 purpose, bytes32 ref, uint256 amount, uint256 received, address adapter);
    event BridgeRouteSet(uint64 indexed chainId, uint8 kind, address adapter, uint16 maxFeeBps, uint256 minAmount);
    /// @dev Amount was below the minimum transfer and was kept on this chain (allocations go to this chain's adapter,
    ///      payout funds to this chain's payout balance). Applies to CCCP and route table adapters.
    event BridgeKeptLocal(uint64 indexed productId, uint64 indexed dstChainId, uint8 purpose, bytes32 ref, uint256 amount);
    event CctpConfigSet(address tokenMessenger, address messageTransmitter);
    event CctpChainSet(uint64 indexed chainId, uint32 domain, bytes32 manager);
    event CctpPeerSet(uint64 indexed chainId, uint32 domain, bytes32 mintRecipient, bytes32 destinationCaller, bytes32 sender, bytes32 remoteTokenMessenger);
    event KeeperSet(address indexed keeper, bool enabled);
    event PartnerPayoutsApplied(uint64 indexed productId, uint256 indexed settlementId, uint256 partnerCount); // per-partner payout amounts from FINALIZE chunk 0 added to the cumulative totals
    /// @dev A new collect attempt arrived for the same round; the next respond rebuilds the response snapshot.
    event CollectRestarted(uint64 indexed productId, uint256 indexed settlementId, uint64 attempt);
    /// @dev An already applied ROUTE sequence number arrived again (resend or duplicate delivery); ignored.
    event RouteDuplicate(uint64 indexed productId, uint256 seq);
    /// @dev Owner marked an unappliable ROUTE as applied; its funds stay where they were.
    event RouteSkipped(uint64 indexed productId, uint256 seq);
    event RouteSkipApplied(uint64 indexed productId, uint256 seq, uint256 holdToPayout, uint256 holdToAdapterCash, uint256 payoutOwedAdded);
    event RouteSet(uint64 indexed dstChainId, bytes4 chainIndex, bytes16 method, bytes32 tok0, bytes32 tok1, uint256 minAmount, uint256 maxTxFee);

    // ── errors ──
    error NotOwner();
    error NotGuardian();
    error NotHub();
    error NotHook();
    error NotVault();
    error NotCccpAdmin();
    error NotKeeper();
    /// @dev respond gate: no response until all ROUTE and FINALIZE messages the hub sent for earlier rounds are applied.
    error RoutesPending(uint256 applied, uint256 required);
    error FinalizePending(uint256 sid, uint256 appliedBits, uint32 chunkCount);
    error PayoutShort(uint256 owed, uint256 reserve);
    error UnknownTag(uint8 tag);
    error Paused();
    error Reentrancy();
    error ZeroAddress();
    error AlreadyInitialized();
    error NoReceiver();
    error NoRoute();
    error NoFloat(uint256 need, uint256 free);   // surplus cannot cover the minimum transfer for a protocol (productId 0) message
    error NoFeeTank(uint64 productId, uint256 need, uint256 have); // product feeTank too low; only that product is blocked
    error BadProductStatus(uint64 productId, uint8 status);
    error BadAllocation(); // setInitAllocation adapter and weight lengths differ
    error BadTranche();
    error BelowMinRequest();
    error AboveMaxRequest(uint256 assets, uint256 maxRequest);
    error BadRequestLimits();
    error NotWhitelisted(address who);
    error NoInvestorCheck(); // vault has neither a share hook nor a gate; requests are refused without an investor check
    error NotSeeded();
    error AlreadySeeded();
    error DepositsHalted();
    error SeniorCapReached(uint256 cap);
    error NotSettled();
    error NotController();
    error NothingClaimable();
    error SweepExceedsDust();
    error FeeTankNotEmpty();
    error ChunkOutOfRange(uint32 chunkIndex, uint32 chunkCount);
    error ResponseMismatch(uint32 chunkIndex); // retryResponse bytes differ from the chunk respond sent
    error CollectIncomplete(uint256 sid);
    error StaleSettlement(uint256 sid, uint256 latest);
    error NoCctpRoute(uint64 chainId);
    error BadCctpSource(uint32 domain, bytes32 sender);
    error CctpMintMismatch(uint256 burned, uint256 minted);
    error BridgeUnsupported(uint8 bridge);
    error BadBridge(uint8 bridge);
    error GateNotSet();                                    // added chain has not yet received the hub gate (first COLLECT)
    error NotBridgeAdapter();                              // caller is not the adapter registered for that source chain's route
    error BridgeFeeTooHigh(uint256 sent, uint256 received); // received amount is below the sent amount by more than the route limit (or above it)
    error CccpAssetInUse(address token);
    error AssetDecimalsMismatch(address token, uint8 got, uint8 want);
    error BadToken(address token);
    error BadRoute(uint8 from, uint8 to);
    error RouteNotDue(uint256 seq);
    error RouteMismatch(uint256 seq); // skipRoute bytes are not the ROUTE for that product and sequence number
    error WhitelistHookLocked(address current);

    modifier onlyOwner() { if (msg.sender != LibDiamond.contractOwner()) revert NotOwner(); _; }
    modifier onlyCccpAdmin() { if (msg.sender != _s().cccpAdmin) revert NotCccpAdmin(); _; }
    modifier onlyKeeper() { if (!_s().keepers[msg.sender] && msg.sender != LibDiamond.contractOwner()) revert NotKeeper(); _; }
    modifier onlyGuardian() { if (msg.sender != _s().guardian && msg.sender != LibDiamond.contractOwner()) revert NotGuardian(); _; }
    modifier nonReentrant() {
        ManagerStorage.Layout storage s = _s();
        if (s.reentrancy == 2) revert Reentrancy();
        s.reentrancy = 2;
        _;
        s.reentrancy = 1;
    }

    /// @dev Marks a ROUTE sequence number as seen; returns true the first time.
    function _markRoute(ManagerStorage.Product storage P, uint256 seq) internal returns (bool) {
        uint256 bit = uint256(1) << (seq & 255);
        uint256 w = P.routeSeen[seq >> 8];
        if (w & bit != 0) return false;
        P.routeSeen[seq >> 8] = w | bit;
        return true;
    }

    function _s() internal pure returns (ManagerStorage.Layout storage) { return ManagerStorage.layout(); }

    /// @dev Returns a deployed product; reverts otherwise. Required for message and request handling.
    function _deployed(uint64 pid) internal view returns (ManagerStorage.Product storage P) {
        P = _s().products[pid];
        if (P.status != ManagerStorage.STATUS_DEPLOYED) revert BadProductStatus(pid, P.status);
    }

    /// @dev Calling vault => (product, tranche). Only deployProduct writes this mapping, so it cannot be forged.
    function _vault() internal view returns (uint64 pid, uint8 t, ManagerStorage.Product storage P) {
        ManagerStorage.VaultInfo memory vi = _s().vaultInfo[msg.sender];
        if (!vi.registered) revert NotVault();
        (pid, t) = (vi.productId, vi.tranche);
        P = _s().products[pid];
    }

    function _live(ManagerStorage.Product storage P) internal view {
        if (_s().paused || P.paused) revert Paused();
    }

    /// @dev Product asset, set from the config message's bridge mode (cccpAsset for CCCP, otherwise the base asset).
    ///      An unset value (0) means the base asset.
    function _assetOf(ManagerStorage.Product storage P) internal view returns (address a) {
        a = P.asset;
        if (a == address(0)) a = _s().asset;
    }
    function _bal(ManagerStorage.Product storage P) internal view returns (uint256) { return IERC20(_assetOf(P)).balanceOf(address(this)); }

    // ── product cash: change poolCash only through these two functions to keep cashTotal and cashTotalOf[asset] in sync ──
    function _cashIn(ManagerStorage.Product storage P, uint256 x) internal {
        P.poolCash += x; _s().cashTotal += x; _s().cashTotalOf[_assetOf(P)] += x;
    }
    function _cashOut(ManagerStorage.Product storage P, uint256 x) internal {
        P.poolCash -= x; _s().cashTotal -= x; _s().cashTotalOf[_assetOf(P)] -= x;
    }

    /// @dev Balance of `token` not owned by products (cash or feeTank); belongs to the protocol. feeTank is held only in
    ///      the CCCP token. Products may use different assets (base or CCCP), so only cash of products using
    ///      `token` is subtracted.
    function _freeOf(address token) internal view returns (uint256) {
        ManagerStorage.Layout storage s = _s();
        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 owned = s.cashTotalOf[token] + (address(s.cccpAsset) == token ? s.feeTankTotal : 0);
        return bal > owned ? bal - owned : 0;
    }

    /// @dev Base asset surplus (sweepDust).
    function _free() internal view returns (uint256) { return _freeOf(_s().asset); }

    /// @dev CCCP token surplus; pays the minimum transfer for protocol messages (productId 0).
    function _cccpFree() internal view returns (uint256) { return _freeOf(address(_s().cccpAsset)); }

    function _tankIn(uint64 pid, uint256 x) internal {
        _s().products[pid].feeTank += x;
        _s().feeTankTotal += x;
    }

    /// @dev Sends a CCCP message. `amount` must already be removed from product cash by the caller (_cashOut).
    ///      If amount is 0, the route's minimum transfer is paid from the product's feeTank, so one product's
    ///      messages cannot spend other products' or protocol funds. productId 0 (protocol message) pays from surplus.
    function _send(uint64 productId, uint64 dstChainId, address to, uint256 amount, bytes memory message) internal {
        if (to == address(0)) revert NoReceiver();
        ManagerStorage.Layout storage s = _s();
        ManagerStorage.Route memory r = s.routeOf[dstChainId];
        if (!r.set) revert NoRoute();
        uint256 amt = amount;
        if (amt == 0 && r.minAmount > 0) {
            amt = r.minAmount;
            if (productId == 0) {
                uint256 free = _cccpFree();
                if (amt > free) revert NoFloat(amt, free);
            } else {
                ManagerStorage.Product storage P = s.products[productId];
                if (P.feeTank < amt) revert NoFeeTank(productId, amt, P.feeTank);
                P.feeTank -= amt;
                s.feeTankTotal -= amt;
                P.carrierOut += amt;
                emit FeeTankCharged(productId, amt);
            }
        }
        s.cccpAsset.forceApprove(address(s.hook), amt);
        bytes memory variants = abi.encode(Variants({
            sender: address(this), receiver: to, refund: address(this),
            max_tx_fee: r.maxTxFee, message: abi.encode(amt, message)
        }));
        s.hook.request(r.maxTxFee, User_Request({
            ins_code: Instruction({ chain: ChainIndex.wrap(r.chainIndex), method: RBCmethod.wrap(r.method) }),
            params: Task_Params({
                tokenIDX0: Asset_Index.wrap(r.tok0), tokenIDX1: Asset_Index.wrap(r.tok1),
                refund: address(this), to: to, amount: amt, variants: variants
            })
        }));
        emit CccpSent(dstChainId, to, amt, message);
    }

    /// @dev Adds realized redemption proceeds to product cash and payout funds on this chain (the hub decides where they go at settlement).
    function _creditPayout(uint64 pid, ManagerStorage.Product storage P, uint256 realized) internal {
        if (realized == 0) return;
        _cashIn(P, realized);
        P.payoutAvail += realized;
        emit PayoutRealized(pid, realized);
    }

    /// @dev Moves assets to the same product on another spoke, using the bridge mode the hub specifies (chosen per product).
    ///      The cumulative total is the same regardless of bridge mode. With CCCP, the hub Orchestrator forwards the
    ///      funds to the destination spoke in the same delivery tx, so the carried token must be the product asset.
    ///      `purpose` = destination bucket on the receiving chain (MsgCodec.BUCKET_ADAPTER or BUCKET_PAYOUT).
    ///      The caller has already removed `amount` from product cash.
    ///      payoutPart = portion for the payout bucket when legs to the same chain are combined; the rest goes to `purpose`.
    function _move(uint64 pid, ManagerStorage.Product storage P, uint64 chainId, uint256 amount, uint8 purpose, bytes32 ref, uint8 bridge, uint256 payoutPart) internal {
        bool keep; // below minimum transfer: keep on this chain instead of sending
        if (bridge == MsgCodec.BRIDGE_ROUTED) {
            // Spoke route table: owner-set method per destination chain. For adapter routes the library sends and updates accounting.
            uint8 r = BridgeRouteLib.send(P, pid, chainId, amount, purpose, ref, payoutPart);
            if (r == BridgeRouteLib.SENT) return;
            if (r == BridgeRouteLib.USE_CCTP) bridge = MsgCodec.BRIDGE_CCTP; else keep = true;
        }
        if (bridge == MsgCodec.BRIDGE_CCTP) {
            if (_assetOf(P) != _s().asset) revert BridgeUnsupported(bridge); // CCTP carries only the base asset (Circle USDC)
            return _cctpSend(pid, P, chainId, amount, purpose, ref, payoutPart);
        }
        if (!keep) {
            if (bridge != MsgCodec.BRIDGE_CCCP || address(_s().cccpAsset) != _assetOf(P)) revert BridgeUnsupported(bridge);
            // Below the minimum transfer the relayer fee cannot be paid and delivery stalls, so keep it in the same bucket
            // on this chain (NAV is unchanged; only the allocation drifts slightly).
            keep = amount < _s().routeOf[_s().hubChainId].minAmount;
        }
        if (keep) {
            // Without an adapter allocation on this chain (vault-only chain), supplyAll would revert, blocking the ROUTE and
            // the next response. Keep it as payout funds instead; the next response reports it and the hub counts it
            // toward this chain's payouts.
            uint8 to = purpose == MsgCodec.BUCKET_ADAPTER && MultichainAdapter(P.mcAdapter).allocation().adapters.length == 0 ? MsgCodec.BUCKET_PAYOUT : purpose;
            _landSplit(pid, P, to, ref, amount, payoutPart);
            emit BridgeKeptLocal(pid, chainId, to, ref, amount);
            return;
        }
        _cccpOut(pid, P, chainId, amount, purpose, ref, payoutPart);
    }

    /// @dev Sends a CCCP transfer. Increments the cumulative total and uses it as the message sequence number
    ///      (MsgCodec.encodeBridge seq), so two transfers of the same amount in the same round have different bytes.
    ///      Separate function to avoid stack-too-deep in _move.
    function _cccpOut(uint64 pid, ManagerStorage.Product storage P, uint64 chainId, uint256 amount, uint8 purpose, bytes32 ref, uint256 payoutPart) private {
        uint256 seq = (P.moveOutCum += amount);
        _toHub(pid, MsgCodec.encodeBridge(pid, purpose, ref, chainId, amount, payoutPart, seq), amount);
        emit CccpBridgeSent(pid, chainId, purpose, ref, amount);
    }

    /// @dev Applies assets arriving from another spoke (CCTP or CCCP). The cumulative total uses the declared gross
    ///      amount so it matches the sender's total and the hub's in-transit amount returns to 0 (fees are a cost).
    ///      CCTP arrives only when minted + fee = burned; CCCP arrives with the amount declared in a BRIDGE message
    ///      authenticated by the hub Orchestrator.
    ///      payoutPart = payout portion of a combined transfer; credited to payout first, the rest to `to`.
    function _bridgeIn(uint64 pid, ManagerStorage.Product storage P, uint8 to, bytes32 ref, uint256 gross, uint256 got, uint256 payoutPart) internal {
        P.moveInCum += gross;
        _landSplit(pid, P, to, ref, got, payoutPart);
    }

    /// @dev Credits payoutPart (capped at amount) to payout funds first, the rest to `to`.
    function _landSplit(uint64 pid, ManagerStorage.Product storage P, uint8 to, bytes32 ref, uint256 amount, uint256 payoutPart) internal {
        uint256 pay = payoutPart < amount ? payoutPart : amount;
        _land(pid, P, MsgCodec.BUCKET_PAYOUT, ref, pay);
        _land(pid, P, to, ref, amount - pay);
    }

    /// @dev Places assets that are outside product cash into a bucket: supplied to the adapter, or credited as payout funds.
    function _land(uint64 pid, ManagerStorage.Product storage P, uint8 to, bytes32 ref, uint256 amount) internal {
        if (amount == 0) return;
        if (to == MsgCodec.BUCKET_ADAPTER) {
            IERC20(_assetOf(P)).forceApprove(P.mcAdapter, amount);
            MultichainAdapter(P.mcAdapter).supplyAll(amount, ref);
        } else {
            _creditPayout(pid, P, amount);
        }
    }

    /// @dev Sends USDC via CCTP V2 to the Manager on another spoke (same product). destinationCaller is the remote
    ///      Manager so only it can execute the receive. Standard transfer (max fee 0, finalized).
    ///      The caller has already removed `amount` from product cash.
    function _cctpSend(uint64 pid, ManagerStorage.Product storage P, uint64 chainId, uint256 amount, uint8 purpose, bytes32 ref, uint256 payoutPart) internal {
        _burn(chainId, amount, MsgCodec.encodeCctpHook(pid, purpose, ref, payoutPart));
        P.moveOutCum += amount;
        emit CctpSent(pid, chainId, purpose, ref, amount);
    }

    function _burn(uint64 chainId, uint256 amount, bytes memory hook) internal {
        ManagerStorage.Layout storage s = _s();
        ManagerStorage.CctpChain storage c = s.cctpChains[chainId];
        if (!c.set || s.tokenMessenger == address(0)) revert NoCctpRoute(chainId);
        // Receiving token account and receive executor: both the remote Manager for EVM peers (fields 0);
        // set explicitly for non-EVM peers with 32-byte addresses
        bytes32 recipient = c.mintRecipient != 0 ? c.mintRecipient : c.manager;
        bytes32 caller = c.destinationCaller != 0 ? c.destinationCaller : c.manager;
        IERC20(s.asset).forceApprove(s.tokenMessenger, amount);
        ITokenMessengerV2(s.tokenMessenger).depositForBurnWithHook(amount, c.domain, recipient, s.asset, caller, 0, 2000, hook);
    }

    function _toHub(uint64 productId, bytes memory message, uint256 amount) internal {
        _send(productId, _s().hubChainId, _s().hubOrchestrator, amount, message);
    }
}
