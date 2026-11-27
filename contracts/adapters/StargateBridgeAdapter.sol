// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IBridgeAdapter, IBridgeReceiver } from "../interfaces/IBridgeAdapter.sol";
import { IStargate, ILayerZeroComposer, SendParam, MessagingFee, MessagingReceipt, OFTReceipt } from "../interfaces/IStargate.sol";

/// @title  StargateBridgeAdapter - bridge adapter for the spoke route table (BRIDGE_ROUTED) using a Stargate V2 pool
///         (one per chain, behind Proxy1967)
/// @notice Send: when the Manager calls send, the adapter pulls the amount and sends it with the pool's sendToken to the
///         paired adapter on the destination chain. composeMsg carries the amount the Manager sent and its hook data.
///         The native fee (quoteSend) is paid from this contract's balance; reverts if insufficient.
///         Receive: on the destination chain Stargate transfers tokens here and the LayerZero endpoint calls lzCompose.
///         After checking that the caller is the endpoint, the OApp that sent the tokens is the registered Stargate pool,
///         and the sender is the paired adapter for that chain, it calls
///         Manager.receiveBridged(source chain, amount sent, amount received, data).
///         If the Manager rejects (e.g. fee above limit), lzCompose reverts entirely; tokens stay here and the endpoint can
///         re-execute that compose (the endpoint lets a given compose succeed only once). Tokens that can never be passed
///         on are recovered by the owner with rescue.
///         The asset is the pool's single token; both chains' tokens must have the same decimals.
contract StargateBridgeAdapter is IBridgeAdapter, ILayerZeroComposer, Initializable {
    using SafeERC20 for IERC20;

    /// @dev Settings for one remote chain. peer = paired adapter on that chain. minOutBps = minimum received amount relative
    ///      to amount sent; if Stargate would deliver less, the send reverts on the source chain. Must match the Manager
    ///      route's maxFeeBps: minOutBps = 10000 - maxFeeBps.
    struct Route { uint32 eid; uint16 minOutBps; bytes32 peer; bytes options; }

    uint256 private constant BPS = 10_000;
    uint256 private constant COMPOSE_FROM_END = 76; // OFTComposeMsgCodec: nonce 8 | srcEid 4 | amountLD 32 | composeFrom 32

    address public owner;
    address public pendingOwner;
    address public manager;   // spoke Manager on this chain
    IStargate public stargate; // Stargate pool on this chain (single token)
    address public endpoint;  // LayerZero endpoint on this chain; the address that calls lzCompose
    IERC20 public asset;      // stargate.token()
    mapping(uint64 chainId => Route) internal routes;
    mapping(uint32 eid => uint64 chainId) public chainOfEid;

    event RouteSet(uint64 indexed chainId, uint32 eid, bytes32 peer, uint16 minOutBps, bytes options);
    event Sent(uint64 indexed dstChainId, bytes32 indexed guid, uint256 amount, uint256 expected, uint256 nativeFee);
    event Received(uint64 indexed srcChainId, bytes32 indexed guid, uint256 sent, uint256 received);
    event Rescued(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error NotManager();
    error NotEndpoint();
    error NotStargate(address from);
    error NotPeer(uint32 srcEid, bytes32 composeFrom);
    error NoRoute(uint64 chainId);
    error BadAsset(address asset);
    error BadRoute();
    error ZeroAddress();
    error NativeFeeShort(uint256 need, uint256 have);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); }

    function initialize(address owner_, address manager_, address stargate_, address endpoint_) external initializer {
        if (owner_ == address(0) || manager_ == address(0) || stargate_ == address(0) || endpoint_ == address(0)) revert ZeroAddress();
        (owner, manager, stargate, endpoint) = (owner_, manager_, IStargate(stargate_), endpoint_);
        asset = IERC20(IStargate(stargate_).token());
        emit OwnershipTransferred(address(0), owner_);
    }

    /// @dev Receives native balance for fees; Stargate fee refunds also arrive here.
    receive() external payable {}

    // Send (Manager)
    function send(uint64 dstChainId, address asset_, uint256 amount, bytes calldata data) external {
        if (msg.sender != manager) revert NotManager();
        if (asset_ != address(asset)) revert BadAsset(asset_);
        Route storage r = routes[dstChainId];
        if (r.peer == bytes32(0)) revert NoRoute(dstChainId);
        asset.safeTransferFrom(msg.sender, address(this), amount);
        SendParam memory p = SendParam({
            dstEid: r.eid,
            to: r.peer,
            amountLD: amount,
            minAmountLD: amount * r.minOutBps / BPS,
            extraOptions: r.options,
            composeMsg: abi.encode(amount, data), // the destination Manager records the amount the Manager sent
            oftCmd: ""
        });
        MessagingFee memory fee = stargate.quoteSend(p, false);
        // Revert rather than skip silently, which would leave only the Manager ledger debited; the ROUTE delivery reverts and can be retried after topping up
        if (address(this).balance < fee.nativeFee) revert NativeFeeShort(fee.nativeFee, address(this).balance);
        asset.forceApprove(address(stargate), amount);
        (MessagingReceipt memory m, OFTReceipt memory o, ) = stargate.sendToken{ value: fee.nativeFee }(p, fee, address(this));
        asset.forceApprove(address(stargate), 0); // if Stargate took less due to decimal rounding, the remainder stays here (rescue)
        emit Sent(dstChainId, m.guid, amount, o.amountReceivedLD, fee.nativeFee);
    }

    // Receive (LayerZero endpoint)
    function lzCompose(address from, bytes32 guid, bytes calldata message, address, bytes calldata) external payable {
        if (msg.sender != endpoint) revert NotEndpoint();
        if (from != address(stargate)) revert NotStargate(from);
        uint32 srcEid = uint32(bytes4(message[8:12]));
        uint256 received = uint256(bytes32(message[12:44]));
        bytes32 composeFrom = bytes32(message[44:COMPOSE_FROM_END]);
        uint64 srcChainId = chainOfEid[srcEid];
        if (composeFrom == bytes32(0) || routes[srcChainId].peer != composeFrom) revert NotPeer(srcEid, composeFrom);
        (uint256 sent, bytes memory data) = abi.decode(message[COMPOSE_FROM_END:], (uint256, bytes));
        asset.forceApprove(manager, received);
        IBridgeReceiver(manager).receiveBridged(srcChainId, sent, received, data);
        emit Received(srcChainId, guid, sent, received);
    }

    // Configuration (owner)
    /// @notice Sets the remote chain's endpoint id, paired adapter, minimum received ratio and LayerZero options. peer 0 removes the route.
    function setRoute(uint64 chainId, uint32 eid, bytes32 peer, uint16 minOutBps, bytes calldata options) external onlyOwner {
        if (minOutBps > BPS) revert BadRoute();
        uint32 old = routes[chainId].eid;
        if (old != 0) delete chainOfEid[old];
        if (peer == bytes32(0)) {
            delete routes[chainId];
        } else {
            if (eid == 0 || (chainOfEid[eid] != 0 && chainOfEid[eid] != chainId)) revert BadRoute(); // an endpoint id maps to one chain only
            routes[chainId] = Route(eid, minOutBps, peer, options);
            chainOfEid[eid] = chainId;
        }
        emit RouteSet(chainId, eid, peer, minOutBps, options);
    }

    function routeOf(uint64 chainId) external view returns (Route memory) { return routes[chainId]; }

    /// @notice Withdraws tokens the Manager did not accept and unused native balance (token 0 = native).
    function rescue(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (token == address(0)) { (bool ok, ) = to.call{ value: amount }(""); require(ok, "native send"); }
        else IERC20(token).safeTransfer(to, amount);
        emit Rescued(token, to, amount);
    }

    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }
}
