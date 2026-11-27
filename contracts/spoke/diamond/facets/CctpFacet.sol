// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IMessageTransmitterV2 } from "../../../interfaces/ICctp.sol";
import { CctpMsg } from "../../../libraries/CctpMsg.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { MultichainAdapter } from "../../../MultichainAdapter.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

/// @title  CctpFacet
/// @notice Receives USDC between spokes via Circle CCTP V2, and holds CCTP peer settings.
///         Anyone may call receiveCctp with the Circle attestation. destinationCaller is this Manager, so the message
///         cannot be minted through another path, and Circle prevents nonce reuse. Circle's sendMessage can be called by
///         anyone with an arbitrary body, so the source Manager in the body is trusted only when the header sender is the
///         TokenMessenger (a body produced by a real burn), and accounting uses the actual minted amount.
///         CCTP does not execute hookData automatically, so it is processed in the same tx by purpose: deposit
///         allocations go straight to the adapter, payout funds to this chain's payoutAvail.
contract CctpFacet is ManagerBase {
    using SafeERC20 for IERC20;

    function setCctp(address tokenMessenger, address messageTransmitter) external onlyOwner {
        (_s().tokenMessenger, _s().messageTransmitter) = (tokenMessenger, messageTransmitter);
        emit CctpConfigSet(tokenMessenger, messageTransmitter);
    }

    /// @notice Registers an EVM peer spoke: CCTP domain and that chain's Manager (bytes32). All three roles are the
    ///         Manager and the source TokenMessenger has the same address as on this chain (Circle uses the same address on
    ///         all EVM chains), so the other fields are 0.
    function setCctpChain(uint64 chainId, uint32 domain, bytes32 manager) external onlyOwner {
        _s().cctpChains[chainId] = ManagerStorage.CctpChain(true, domain, manager, 0, 0, 0, 0);
        _s().chainOfDomain[domain] = chainId;
        emit CctpChainSet(chainId, domain, manager);
    }

    /// @notice Registers a peer whose addresses differ by role (non-EVM chain with 32-byte addresses): mintRecipient
    ///         (receiving token account) and destinationCaller for burns, and on receive the expected body messageSender and
    ///         header sender (the source chain's Circle TokenMessenger program/contract).
    function setCctpPeer(uint64 chainId, uint32 domain, bytes32 mintRecipient, bytes32 destinationCaller, bytes32 sender, bytes32 remoteTokenMessenger)
        external onlyOwner
    {
        if (mintRecipient == 0 || destinationCaller == 0 || sender == 0 || remoteTokenMessenger == 0) revert BadCctpSource(domain, sender);
        _s().cctpChains[chainId] = ManagerStorage.CctpChain(true, domain, sender, mintRecipient, destinationCaller, sender, remoteTokenMessenger);
        _s().chainOfDomain[domain] = chainId;
        emit CctpPeerSet(chainId, domain, mintRecipient, destinationCaller, sender, remoteTokenMessenger);
    }

    function receiveCctp(bytes calldata message, bytes calldata attestation) external nonReentrant {
        CctpMsg.Burn memory b = CctpMsg.parse(message);
        uint64 src = _checkSource(b);
        (uint64 pid, uint8 purpose, bytes32 ref, uint256 payoutPart) = MsgCodec.decodeCctpHook(b.hookData);
        ManagerStorage.Product storage P = _deployed(pid);
        if (_assetOf(P) != _s().asset) revert BridgeUnsupported(MsgCodec.BRIDGE_CCTP); // CCTP carries only the base asset (Circle USDC); do not mix it into CCCP-asset products
        uint256 got = _mint(message, attestation);
        if (got + b.feeExecuted != b.amount) revert CctpMintMismatch(b.amount, got);
        _bridgeIn(pid, P, purpose, ref, b.amount, got, payoutPart);
        emit CctpReceived(pid, src, purpose, ref, b.amount, got);
    }

    /// @dev Checks that the message is a real burn by a registered peer via depositForBurn to this Manager; returns the source chainId.
    ///      The body is filled by the TokenMessenger (messageSender = caller on the source chain) only if the header sender
    ///      is the source chain's Circle TokenMessenger. That address can differ per source chain, so it is compared with the
    ///      peer's registered value; if none is registered (EVM peers), this chain's TokenMessenger address is used.
    function _checkSource(CctpMsg.Burn memory b) internal view returns (uint64 src) {
        ManagerStorage.Layout storage s = _s();
        bytes32 me = bytes32(uint256(uint160(address(this))));
        src = s.chainOfDomain[b.sourceDomain];
        ManagerStorage.CctpChain storage c = s.cctpChains[src];
        bytes32 messenger = c.remoteTokenMessenger != 0 ? c.remoteTokenMessenger : bytes32(uint256(uint160(s.tokenMessenger)));
        bytes32 sender = c.sender != 0 ? c.sender : c.manager;
        if (b.sender != messenger || b.mintRecipient != me || b.destinationCaller != me || src == 0 || sender != b.messageSender)
            revert BadCctpSource(b.sourceDomain, b.messageSender);
    }

    /// @dev Circle mint; the received amount is measured from the balance.
    function _mint(bytes calldata message, bytes calldata attestation) internal returns (uint256 got) {
        uint256 before = IERC20(_s().asset).balanceOf(address(this));
        IMessageTransmitterV2(_s().messageTransmitter).receiveMessage(message, attestation);
        got = IERC20(_s().asset).balanceOf(address(this)) - before;
    }
}
