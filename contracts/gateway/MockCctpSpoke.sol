// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ITokenMessengerV2, IMessageTransmitterV2 } from "../interfaces/ICctp.sol";
import { CctpMsg } from "../libraries/CctpMsg.sol";
import { MsgCodec } from "../MsgCodec.sol";

/// @title  MockCctpSpoke - EVM spoke stand-in for testing
/// @notice Minimal contract for exercising CCTP V2 USDC transfers between a non-EVM spoke and an EVM chain together with
///         a relayer, without a real spoke Manager. Keeps no product ledger.
///         - `send`: owner only. Same burn (`depositForBurnWithHook`) and same `CctpSent` event as Manager `_cctpSend`;
///           relayers watch this event for EVM burns.
///         - `receiveCctp`: anyone (relayer). Same source checks as Manager `CctpFacet.receiveCctp`; stores the hook
///           data after minting.
///         - A remote chain is registered with three addresses (mintRecipient, destinationCaller, sender), which can
///           differ from each other on non-EVM peers.
contract MockCctpSpoke {
    using SafeERC20 for IERC20;

    struct CctpChain { bool set; uint32 domain; bytes32 mintRecipient; bytes32 destinationCaller; bytes32 sender; }
    struct Received { uint64 productId; uint64 srcChain; uint8 to; bytes32 ref; uint256 amount; uint256 got; uint256 payoutPart; }

    address public owner;
    IERC20 public immutable usdc;
    address public immutable tokenMessenger;
    address public immutable messageTransmitter;
    mapping(uint64 => CctpChain) public cctpChains;
    mapping(uint32 => uint64) public chainOfDomain;
    /// @dev Circle TokenMessenger of the source domain, as carried in the message header's `sender`: the EVM
    ///      TokenMessengerV2 (left-padded) for EVM sources, a 32-byte address for non-EVM sources. The real
    ///      `CctpFacet._checkSource` compares with this chain's address, which only holds for EVM sources.
    mapping(uint32 => bytes32) public remoteTokenMessenger;
    Received[] public received;

    /// @dev Same signatures as Manager `ManagerBase.CctpSent` / `CctpFacet.CctpReceived` (relayers decode them).
    event CctpSent(uint64 indexed productId, uint64 indexed dstChainId, uint8 purpose, bytes32 ref, uint256 amount);
    event CctpReceived(uint64 indexed productId, uint64 indexed srcChainId, uint8 purpose, bytes32 ref, uint256 amount, uint256 got);
    event CctpChainSet(uint64 indexed chainId, uint32 domain, bytes32 mintRecipient, bytes32 destinationCaller, bytes32 sender, bytes32 remoteTokenMessenger);

    error NotOwner();
    error NoCctpRoute(uint64 chainId);
    error BadCctpSource(uint32 sourceDomain, bytes32 messageSender);
    error CctpMintMismatch(uint256 declared, uint256 got);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor(address usdc_, address tokenMessenger_, address messageTransmitter_) {
        owner = msg.sender;
        usdc = IERC20(usdc_);
        tokenMessenger = tokenMessenger_;
        messageTransmitter = messageTransmitter_;
    }

    function setCctpChain(uint64 chainId, uint32 domain, bytes32 mintRecipient, bytes32 destinationCaller, bytes32 sender, bytes32 remoteTokenMessenger_) external onlyOwner {
        cctpChains[chainId] = CctpChain(true, domain, mintRecipient, destinationCaller, sender);
        chainOfDomain[domain] = chainId;
        remoteTokenMessenger[domain] = remoteTokenMessenger_;
        emit CctpChainSet(chainId, domain, mintRecipient, destinationCaller, sender, remoteTokenMessenger_);
    }

    /// @notice Sends USDC held by this contract to the peer on `chainId` via CCTP (the owner plays the remote leg of a ROUTE).
    /// @param maxFee / minFinality  0 / 2000 = standard transfer (same as Manager); fast transfer is maxFee > 0 / 1000.
    function send(uint64 chainId, uint64 productId, uint256 amount, uint8 purpose, bytes32 ref, uint256 payoutPart, uint256 maxFee, uint32 minFinality) external onlyOwner {
        _burn(chainId, amount, MsgCodec.encodeCctpHook(productId, purpose, ref, payoutPart), maxFee, minFinality);
        emit CctpSent(productId, chainId, purpose, ref, amount);
    }

    function _burn(uint64 chainId, uint256 amount, bytes memory hook, uint256 maxFee, uint32 minFinality) internal {
        CctpChain memory c = cctpChains[chainId];
        if (!c.set) revert NoCctpRoute(chainId);
        usdc.forceApprove(tokenMessenger, amount);
        ITokenMessengerV2(tokenMessenger).depositForBurnWithHook(amount, c.domain, c.mintRecipient, address(usdc), c.destinationCaller, maxFee, minFinality, hook);
    }

    /// @notice Anyone, with a Circle attestation. Same checks as `CctpFacet.receiveCctp`: header sender = source domain's
    ///         TokenMessenger, mintRecipient and destinationCaller = this, registered sender for the source domain = body messageSender.
    function receiveCctp(bytes calldata message, bytes calldata attestation) external {
        CctpMsg.Burn memory b = CctpMsg.parse(message);
        bytes32 me = bytes32(uint256(uint160(address(this))));
        uint64 src = chainOfDomain[b.sourceDomain];
        if (b.sender != remoteTokenMessenger[b.sourceDomain] || b.mintRecipient != me || b.destinationCaller != me
            || src == 0 || cctpChains[src].sender != b.messageSender)
            revert BadCctpSource(b.sourceDomain, b.messageSender);
        (uint64 pid, uint8 purpose, bytes32 ref, uint256 payoutPart) = MsgCodec.decodeCctpHook(b.hookData);
        uint256 before = usdc.balanceOf(address(this));
        IMessageTransmitterV2(messageTransmitter).receiveMessage(message, attestation);
        uint256 got = usdc.balanceOf(address(this)) - before;
        if (got + b.feeExecuted != b.amount) revert CctpMintMismatch(b.amount, got);
        received.push(Received(pid, src, purpose, ref, b.amount, got, payoutPart));
        emit CctpReceived(pid, src, purpose, ref, b.amount, got);
    }

    function receivedCount() external view returns (uint256) { return received.length; }

    /// @notice Withdraws test USDC.
    function sweep(address to, uint256 amount) external onlyOwner { usdc.safeTransfer(to, amount); }
}
