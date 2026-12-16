// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {
    IHook, IFeeSponsor, User_Request, Instruction, Task_Params, Variants,
    ChainIndex, RBCmethod, Asset_Index, IERC165, ICCCP_Receiver, SocketMessage
} from "../cccp/CCCPTypes.sol";
import { CccpRetryLib } from "../libraries/CccpRetryLib.sol";
import { MsgCodec } from "../MsgCodec.sol";
import { IMessageGateway, IGatewayReceiver } from "../gateway/IMessageGateway.sol";

interface IValuationHub {
    function spokeManagerOf(uint64 productId, uint64 chainId) external view returns (address);
    function spokeManager32Of(uint64 productId, uint64 chainId) external view returns (bytes32);
    function onDepositReq(uint64 srcChain, bytes calldata message) external;
    function onRedeemReq(uint64 srcChain, bytes calldata message) external;
    function onNavResponse(uint64 srcChain, bytes calldata message) external;
    function onProductDeployed(uint64 srcChain, bytes calldata message) external;
}

/// @title  OrchestratorHub
/// @notice Hub-side cross-chain messaging endpoint (one global instance). Forwards incoming messages to the global
///         Valuation and sends outgoing messages on its behalf. The hub only keeps records and does not hold product
///         assets: the only tokens it receives are the per-message minimum transfer amount (credited to the product's
///         hub fee tank) and CCCP bridge transfers, which are forwarded to the destination spoke in the same tx.
///         Sender authentication: a message is accepted only from the Manager registered in Valuation for the
///         product and chain that the message names.
///         Routes, minimum transfer amounts and fee caps are protocol settings per destination chain, not per product.
///         Storage uses a single ERC-7201 namespace; new fields may only be appended to the end of Layout.
///         Each destination chain uses one transport: CCCP (default, can carry assets) or GATEWAY (MessageGateway,
///         for chains without CCCP; messages only, no asset and no fee).
contract OrchestratorHub is Initializable, IERC165, IGatewayReceiver {
    using SafeERC20 for IERC20;

    struct Route { bytes4 chainIndex; bytes16 method; bytes32 tok0; bytes32 tok1; uint256 minAmount; uint256 maxTxFee; bool set; }

    uint8 public constant TRANSPORT_CCCP = 0;
    uint8 public constant TRANSPORT_GATEWAY = 1;

    struct Layout {
        address owner;
        address cccpAdmin;                 // sets routes and recovers stuck messages
        IERC20  asset;                     // hub CCCP token (USDC)
        IHook   hook;                      // CCCP hook: entry point for sends, caller for receives
        uint64  localChainId;
        IValuationHub valuation;           // global Valuation: registry of products and spoke Managers
        address permissionsU;              // permissions precompile; the only caller allowed to use sendWhitelist
        address feeSponsorHook;            // covers the shortfall when fees reduce a received amount
        uint256 reentrancy;
        mapping(uint64 => Route) routeOf;              // destination chainId => route
        mapping(bytes4 => uint64) chainIdOfIndex;      // CCCP ChainIndex => chainId
        mapping(uint64 => uint256) hubFeeTank;         // productId => balance reserved for message minimum transfer amounts
        uint256 hubFeeTankTotal;
        mapping(uint64 => mapping(uint64 => uint256)) whitelistNonce; // productId => chainId => WHITELIST message sequence number
        address pendingOwner;              // two-step ownership transfer; set until acceptOwnership
        IMessageGateway gateway;           // hub MessageGateway for GATEWAY chains (0 = gateway transport disabled)
        address relayFeeTo;                // unused; kept to preserve storage layout
        mapping(uint64 => uint8) transportOf; // destination chainId => TRANSPORT_* (default CCCP)
    }

    // ERC-7201 namespaced storage slot.
    bytes32 internal constant SLOT = 0x8ec3286bb38858bbe3a3152291ad78f1c255d2d63dd69023a8f0c3309fbbd100;

    function _s() internal pure returns (Layout storage s) {
        bytes32 slot = SLOT;
        assembly { s.slot := slot }
    }

    // Emitted on every send and receive. `message` is the raw MsgCodec payload, decoded off-chain by kind.
    event CccpSent(uint64 indexed dstChainId, address indexed to, uint256 amount, bytes message);
    event CccpReceived(uint64 indexed srcChainId, address indexed sender, uint256 declared, uint256 received, bytes message);
    event RouteSet(uint64 indexed dstChainId, bytes4 chainIndex, bytes16 method, bytes32 tok0, bytes32 tok1, uint256 minAmount, uint256 maxTxFee);
    event ValuationSet(address valuation);
    event PermissionsUSet(address permissions);
    event FeeSponsorHookSet(address hook);
    event Swept(address indexed to, uint256 amount);
    event HubFeeTankFunded(uint64 indexed productId, address indexed from, uint256 amount);
    event HubFeeTankChanged(uint64 indexed productId, int256 delta, uint256 balance);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event CccpAdminSet(address admin);
    event BridgeRelayed(uint64 indexed productId, uint64 indexed srcChainId, uint64 indexed dstChainId, uint256 amount);
    /// @dev Same parameters as the spoke Manager's WhitelistApplied event, so both ends can be matched.
    event WhitelistRequested(uint64 chainId, bytes32 indexed vault, bytes32 indexed who, bool grant, uint256 nonce);
    event GatewaySet(address gateway);
    event TransportSet(uint64 indexed chainId, uint8 transport);

    error NotOwner();
    error NotCccpAdmin();
    error NotHook();
    error NotValuation();
    error NotPermissions();
    error NotRegisteredSpoke();
    error UnknownTag(uint8 tag);
    error NoReceiver();
    error NoRoute();
    error Reentrancy();
    error SweepExceedsFree();
    error NoHubFeeTank(uint64 productId, uint256 need, uint256 have);
    error NotPendingOwner();
    error ZeroAddress();
    error NoFloat(uint256 need, uint256 free);
    error BadToken(address token);
    error NotGateway();
    error NoGateway();
    error BadTransport(uint8 transport);
    /// @dev The gateway transport carries messages only; a send that carries assets cannot go to a GATEWAY chain.
    error GatewayCarriesNoAsset(uint64 dstChainId, uint256 amount);

    modifier onlyOwner() { if (msg.sender != _s().owner) revert NotOwner(); _; }
    modifier onlyCccpAdmin() { if (msg.sender != _s().cccpAdmin) revert NotCccpAdmin(); _; }
    modifier nonReentrant() {
        Layout storage s = _s();
        if (s.reentrancy == 2) revert Reentrancy();
        s.reentrancy = 2;
        _;
        s.reentrancy = 1;
    }

    constructor() { _disableInitializers(); } // implementation is used only behind an ERC-1967 proxy

    /// @dev reinitializer(2) works both on a fresh proxy and on one that already ran version 1. Only the ERC-1967 proxy
    ///      admin may call it (inside upgradeToAndCall), so no one else can initialize and take ownership first.
    function initialize(address asset_, address hook_, uint64 localChainId_, address valuation_, address permissionsU_, address feeSponsorHook_)
        external reinitializer(2)
    {
        if (msg.sender != ERC1967Utils.getAdmin()) revert NotOwner();
        Layout storage s = _s();
        (s.owner, s.cccpAdmin) = (msg.sender, msg.sender);
        (s.asset, s.hook, s.localChainId) = (IERC20(asset_), IHook(hook_), localChainId_);
        (s.valuation, s.permissionsU, s.feeSponsorHook) = (IValuationHub(valuation_), permissionsU_, feeSponsorHook_);
        s.reentrancy = 1;
        emit ValuationSet(valuation_);
        emit PermissionsUSet(permissionsU_);
        emit FeeSponsorHookSet(feeSponsorHook_);
    }

    // ── Admin ──
    function setValuation(address v) external onlyOwner { _s().valuation = IValuationHub(v); emit ValuationSet(v); }
    function setPermissionsU(address p) external onlyOwner { _s().permissionsU = p; emit PermissionsUSet(p); }
    function setFeeSponsorHook(address h) external onlyOwner { _s().feeSponsorHook = h; emit FeeSponsorHookSet(h); }
    function setCccpAdmin(address a) external onlyOwner {
        if (a == address(0)) revert ZeroAddress();
        _s().cccpAdmin = a;
        emit CccpAdminSet(a);
    }

    /// @notice Two-step ownership transfer; takes effect when newOwner calls acceptOwnership. address(0) cancels.
    function transferOwnership(address newOwner) external onlyOwner {
        _s().pendingOwner = newOwner;
        emit OwnershipTransferStarted(_s().owner, newOwner);
    }
    function acceptOwnership() external {
        Layout storage s = _s();
        if (msg.sender != s.pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(s.owner, msg.sender);
        (s.owner, s.pendingOwner) = (msg.sender, address(0));
    }

    /// @notice Sets the route and message cost (minimum transfer amount, fee cap) for a destination chain, and the reverse ChainIndex mapping.
    function setRoute(uint64 dstChainId, bytes4 chainIndex, bytes16 method, bytes32 tok0, bytes32 tok1, uint256 minAmount, uint256 maxTxFee)
        external onlyCccpAdmin
    {
        _s().routeOf[dstChainId] = Route(chainIndex, method, tok0, tok1, minAmount, maxTxFee, true);
        _s().chainIdOfIndex[chainIndex] = dstChainId;
        emit RouteSet(dstChainId, chainIndex, method, tok0, tok1, minAmount, maxTxFee);
    }

    /// @notice Sets the hub MessageGateway. 0 disables the gateway transport (sends to and receives from GATEWAY chains revert).
    function setGateway(address gateway_) external onlyOwner {
        _s().gateway = IMessageGateway(gateway_);
        emit GatewaySet(gateway_);
    }

    /// @notice Sets the transport for a chain. A GATEWAY chain does not need a CCCP route.
    function setTransport(uint64 chainId, uint8 transport) external onlyCccpAdmin {
        if (transport > TRANSPORT_GATEWAY) revert BadTransport(transport);
        _s().transportOf[chainId] = transport;
        emit TransportSet(chainId, transport);
    }

    /// @notice Withdraws untracked funds, capped at balance minus hubFeeTankTotal.
    function sweep(address to, uint256 amount) external onlyOwner {
        uint256 bal = _s().asset.balanceOf(address(this));
        uint256 free = bal > _s().hubFeeTankTotal ? bal - _s().hubFeeTankTotal : 0;
        if (amount > free) revert SweepExceedsFree();
        _s().asset.safeTransfer(to, amount);
        emit Swept(to, amount);
    }

    // ── Receive ──
    /// @notice CCCP receive entry point; callable only by the hook. `message` is the abi-encoded Variants, whose
    ///         v.message holds (declared amount, inner payload).
    function receiveMessage(ChainIndex sourceChain, address sender, address token, uint256 amount, bytes calldata message)
        external payable nonReentrant
    {
        Layout storage s = _s();
        if (msg.sender != address(s.hook)) revert NotHook();
        if (token != address(0) && token != address(s.asset)) revert BadToken(token); // never mix a different token into the fee tanks (token 0 is accepted)
        uint64 src = s.chainIdOfIndex[ChainIndex.unwrap(sourceChain)];
        Variants memory v = abi.decode(message, (Variants));
        (uint256 declared, bytes memory inner) = abi.decode(v.message, (uint256, bytes));
        // If fees reduced the amount below the declared amount, pull the difference from the fee sponsor and treat the
        // declared amount as received. A missing or empty sponsor is not fatal.
        uint256 received = amount;
        if (amount < declared && s.feeSponsorHook != address(0)) {
            try IFeeSponsor(s.feeSponsorHook).sponsor(declared - amount) { amount = declared; } catch {}
        }
        emit CccpReceived(src, sender, declared, received, inner);
        // Mark as handled so recoverMessage refuses to reprocess it (the hook's processedRequests does not distinguish success from failure).
        CccpRetryLib.markHandled(ChainIndex.unwrap(sourceChain), sender, declared, keccak256(inner));
        _handleMessage(src, sender, amount, inner);
    }

    /// @notice Recovers a stuck message. The message is verified against the Socket record. A rolled-back send is
    ///         re-sent; a delivery whose handler failed is reprocessed. Once per request id.
    ///         A re-send is limited to free funds (balance minus hubFeeTankTotal, where refunds and sponsor top-ups land).
    ///         A reprocess credits what was actually received (delivered amount plus this top-up), capped at the
    ///         declared amount and at free funds.
    function recoverMessage(SocketMessage calldata m) external onlyCccpAdmin nonReentrant {
        uint256 b0 = _s().asset.balanceOf(address(this));
        (uint8 mode, bytes4 idx, address peer, uint256 amt, bytes memory message,) =
            CccpRetryLib.verifyAndUnwrap(address(_s().hook), _s().feeSponsorHook, m);
        uint64 chainId = _s().chainIdOfIndex[idx];
        uint256 bal = _s().asset.balanceOf(address(this));
        uint256 free = bal > _s().hubFeeTankTotal ? bal - _s().hubFeeTankTotal : 0;
        if (mode == 0) {
            if (amt > free) revert NoFloat(amt, free);
            _send(MsgCodec.decode(message).productId, chainId, peer, amt, message);
        } else {
            uint256 got = m.params.amount + bal - b0; // delivered amount + sponsor top-up
            if (got > amt) got = amt;
            // Cap at free funds: if a different token was delivered or the amount was already withdrawn, there are no
            // free funds, and crediting more would spend other products' fee tanks.
            if (got > free) got = free;
            emit CccpReceived(chainId, peer, amt, got, message);
            _handleMessage(chainId, peer, got, message);
        }
    }

    /// @notice The hook checks this via IERC165 before delivery.
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(ICCCP_Receiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    function _handleMessage(uint64 sourceChain, address sender, uint256 amount, bytes memory message) internal {
        MsgCodec.CccpPayload memory p = MsgCodec.decode(message);
        uint64 pid = p.productId;
        IValuationHub v = _s().valuation;
        if (sender == address(0) || sender != v.spokeManagerOf(pid, sourceChain)) revert NotRegisteredSpoke();
        if (p.kind == MsgCodec.BRIDGE) return _relay(sourceChain, amount, p);
        if (amount > 0) _tankIn(pid, amount); // minimum transfer amount goes to the product's fee tank
        _toValuation(sourceChain, p.kind, message);
    }

    /// @notice Gateway receive entry point; callable only by the MessageGateway, which has already checked envelope,
    ///         signatures and replay. `message` is abi.encode(CccpPayload). Same sender rule as CCCP, using the
    ///         32-byte Manager address (for non-EVM chains). No assets are carried.
    function receiveFromGateway(uint64 srcChain, bytes32 sender, bytes calldata message) external nonReentrant {
        Layout storage s = _s();
        if (msg.sender != address(s.gateway) || msg.sender == address(0)) revert NotGateway();
        MsgCodec.CccpPayload memory p = MsgCodec.decode(message);
        if (sender == bytes32(0) || sender != s.valuation.spokeManager32Of(p.productId, srcChain)) revert NotRegisteredSpoke();
        _toValuation(srcChain, p.kind, message); // BRIDGE carries assets and is not valid here (UnknownTag)
    }

    /// @dev Dispatches a spoke-to-hub message to the Valuation handler for its kind. Shared by both transports.
    function _toValuation(uint64 sourceChain, uint8 tag, bytes memory message) internal {
        IValuationHub v = _s().valuation;
        if (tag == MsgCodec.DEPOSIT_REQUEST) v.onDepositReq(sourceChain, message);
        else if (tag == MsgCodec.REDEEM_REQUEST) v.onRedeemReq(sourceChain, message);
        else if (tag == MsgCodec.SETTLEMENT_RESPONSE) v.onNavResponse(sourceChain, message);
        else if (tag == MsgCodec.PRODUCT_DEPLOYED) v.onProductDeployed(sourceChain, message);
        else revert UnknownTag(tag);
    }

    /// @dev Relays a CCCP asset transfer: forwards the received assets to the destination spoke in the same tx.
    ///      Reverts with GatewayCarriesNoAsset if the destination is a GATEWAY chain.
    function _relay(uint64 srcChain, uint256 amount, MsgCodec.CccpPayload memory p) internal {
        uint64 dst = uint64(p.aux);
        uint256 payoutPart = p.nums.length > 0 ? p.nums[0] : 0;
        _dispatch(p.productId, dst, amount, MsgCodec.encodeBridge(p.productId, p.flag, p.requestId, srcChain, p.amount, payoutPart, p.settlementId)); // keep the source spoke's requestId so each transfer is marked handled separately on the destination
        emit BridgeRelayed(p.productId, srcChain, dst, amount);
    }

    // ── Send ──
    /// @notice Sends a message for Valuation (COLLECT, FINALIZE, ROUTE, ALLOCATION, PRODUCT_CONFIG). `amount` is paid
    ///         from the product's fee tank; 0 means the route's minimum transfer amount (also from the fee tank).
    ///         GATEWAY chains accept only amount 0.
    function sendMessage(uint64 pid, uint64 chainId, uint256 amount, bytes calldata message) external {
        if (msg.sender != address(_s().valuation)) revert NotValuation();
        _payCarrier(pid, amount);
        _dispatch(pid, chainId, amount, message);
    }

    /// @notice Propagates an investor grant or revoke from the permissions precompile (selector 0x86aeb8fa).
    function sendWhitelist(uint64 chainId, uint64 productId, bytes32 vaultAddress, bytes32 who, uint8 action) external {
        if (msg.sender != _s().permissionsU || msg.sender == address(0)) revert NotPermissions();
        uint256 n = ++_s().whitelistNonce[productId][chainId]; // lets the spoke drop out-of-order deliveries; CCCP does not guarantee order
        emit WhitelistRequested(chainId, vaultAddress, who, action == MsgCodec.ACTION_GRANT, n);
        _dispatch(productId, chainId, 0, MsgCodec.encodeWhitelist(productId, vaultAddress, who, action, n));
    }

    /// @dev Sends via the destination chain's transport. The transport is checked first because GATEWAY chains have no CCCP route.
    function _dispatch(uint64 pid, uint64 dstChainId, uint256 amount, bytes memory message) internal {
        if (_s().transportOf[dstChainId] == TRANSPORT_GATEWAY) _sendGateway(pid, dstChainId, amount, message);
        else _send(pid, dstChainId, _s().valuation.spokeManagerOf(pid, dstChainId), amount, message);
    }

    /// @dev Gateway send: message only, no fee tank charge. The receiver is the product's 32-byte Manager address on
    ///      that chain. The gateway builds the envelope, sequence number and event.
    function _sendGateway(uint64 pid, uint64 dstChainId, uint256 amount, bytes memory message) internal {
        if (amount != 0) revert GatewayCarriesNoAsset(dstChainId, amount);
        Layout storage s = _s();
        IMessageGateway g = s.gateway;
        if (address(g) == address(0)) revert NoGateway();
        bytes32 to = s.valuation.spokeManager32Of(pid, dstChainId);
        if (to == bytes32(0)) revert NoReceiver();
        g.send(dstChainId, to, message);
    }

    /// @dev CCCP send. If amount is 0, the route's minimum transfer amount is paid from the product's fee tank.
    function _send(uint64 pid, uint64 dstChainId, address to, uint256 amount, bytes memory message) internal {
        if (to == address(0)) revert NoReceiver();
        Layout storage s = _s();
        Route memory r = s.routeOf[dstChainId];
        if (!r.set) revert NoRoute();
        uint256 amt = amount;
        if (amt == 0) { amt = r.minAmount; _payCarrier(pid, amt); }
        s.asset.forceApprove(address(s.hook), amt);
        // Include the declared amount so the receiver can cover any fee shortfall from its FeeSponsorHook.
        bytes memory variants = abi.encode(Variants({
            sender: address(this), receiver: to, refund: address(this), max_tx_fee: r.maxTxFee, message: abi.encode(amt, message)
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

    // ── Fee tank ──
    function fundHubFeeTank(uint64 pid, uint256 amount) external nonReentrant {
        _s().asset.safeTransferFrom(msg.sender, address(this), amount);
        _tankIn(pid, amount);
        emit HubFeeTankFunded(pid, msg.sender, amount);
    }

    /// @notice Called by Valuation during createProduct to fund the fee tank from the curator (who must approve this contract).
    function fundHubFeeTankFor(uint64 pid, address from, uint256 amount) external {
        if (msg.sender != address(_s().valuation)) revert NotValuation();
        _s().asset.safeTransferFrom(from, address(this), amount);
        _tankIn(pid, amount);
        emit HubFeeTankFunded(pid, from, amount);
    }

    function _tankIn(uint64 pid, uint256 amount) internal {
        Layout storage s = _s();
        s.hubFeeTank[pid] += amount;
        s.hubFeeTankTotal += amount;
        emit HubFeeTankChanged(pid, int256(amount), s.hubFeeTank[pid]);
    }

    function _payCarrier(uint64 pid, uint256 amt) internal {
        if (amt == 0) return;
        Layout storage s = _s();
        uint256 have = s.hubFeeTank[pid];
        if (have < amt) revert NoHubFeeTank(pid, amt, have);
        s.hubFeeTank[pid] = have - amt;
        s.hubFeeTankTotal -= amt;
        emit HubFeeTankChanged(pid, -int256(amt), have - amt);
    }

    // ── Views ──
    function owner() external view returns (address) { return _s().owner; }
    function pendingOwner() external view returns (address) { return _s().pendingOwner; }
    function cccpAdmin() external view returns (address) { return _s().cccpAdmin; }
    function asset() external view returns (address) { return address(_s().asset); }
    function hook() external view returns (address) { return address(_s().hook); }
    function localChainId() external view returns (uint64) { return _s().localChainId; }
    function valuation() external view returns (address) { return address(_s().valuation); }
    function permissionsU() external view returns (address) { return _s().permissionsU; }
    function feeSponsorHook() external view returns (address) { return _s().feeSponsorHook; }
    function routeOf(uint64 dstChainId) external view returns (Route memory) { return _s().routeOf[dstChainId]; }
    function hubFeeTank(uint64 pid) external view returns (uint256) { return _s().hubFeeTank[pid]; }
    function hubFeeTankTotal() external view returns (uint256) { return _s().hubFeeTankTotal; }
    function whitelistNonce(uint64 pid, uint64 chainId) external view returns (uint256) { return _s().whitelistNonce[pid][chainId]; }
    function gateway() external view returns (address) { return address(_s().gateway); }
    function transportOf(uint64 chainId) external view returns (uint8) { return _s().transportOf[chainId]; }
}
