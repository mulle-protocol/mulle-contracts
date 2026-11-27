// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { PackedCodec } from "./PackedCodec.sol";
import { IMessageGateway, IGatewayReceiver } from "./IMessageGateway.sol";

/// @dev Product tranche count, needed to pack a fee FINALIZE; read from the Orchestrator's Valuation.
interface IOrchestratorValuation { function valuation() external view returns (address); }
interface IValuationTrancheCount { function trancheCount(uint64 pid) external view returns (uint8); }

/// @title  MessageGateway - message gateway between the hub and non-CCCP chains
/// @dev    Hub integration and transport selection are in OrchestratorHub (setGateway, setTransport).
/// @notice A message = 185-byte envelope + packed payload + attester signatures. The envelope fixes the lane (both
///         chains, both gateways, sender, receiver) and `payload_hash`; attesters sign
///         `keccak256(SIGNING_DOMAIN | envelope)` with secp256k1. Anyone may deliver (the signatures are the
///         authorization); each (src, nonce) is processed once. Verification, replay marking and the handler call happen
///         in one transaction, so if the handler reverts nothing is recorded and the same signed message can be
///         delivered again. The non-EVM side applies the same verification rules.
///
///         Administration: the attester set, peer gateways and abandon are executed by the owner only after
///         `schedule(id)` and `timelockDelay`. pause (guardian or owner) blocks delivery only and does not invalidate
///         signed messages. Attesters publish signatures via `attest`; relayers collect `Attested` events and deliver.
///         Deployed behind Proxy1967 via `initialize` (initial attesters are set without timelock).
contract MessageGateway is Initializable, IMessageGateway {
    // Fixed 16-byte prefix of every signed envelope.
    bytes16 internal constant SIGNING_DOMAIN = hex"4f6d6e694669476174657761792f7631";
    uint8 internal constant ENVELOPE_VERSION = 1;
    uint256 internal constant ENVELOPE_LEN = 1 + 8 + 8 + 32 + 32 + 8 + 32 + 32 + 32; // 185
    /// @dev secp256k1 n/2; signatures with a larger s are malleable and rejected (same rule on both sides).
    uint256 internal constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    uint256 internal constant MAX_ATTESTERS = 16;

    // Storage is append-only (proxy upgrades).
    address public owner;
    address public pendingOwner;
    address public guardian;
    address public override orchestrator;
    uint64 public override localChain;
    bool public paused;
    uint256 public timelockDelay;

    address[] internal _attesters;
    mapping(address => bool) public isAttester;
    uint8 public threshold;

    mapping(uint64 chain => bytes32 gateway) public override peer;
    /// @dev Unused: the gateway path has no relay fee (relay and delivery costs are borne by the protocol). Kept to preserve storage layout.
    mapping(uint64 chain => uint256) internal relayFee;
    mapping(uint64 dst => uint64) public override outNonce;
    /// @dev Legacy replay record keyed by (source chain, nonce); no longer written. Applies only to messages from legacyPeerOf. Use isProcessed for current state.
    mapping(uint64 src => mapping(uint64 nonce => bool)) public processed;
    /// @dev Hash of each sent envelope, for re-sending and verification (envelope authenticity can be checked even without the GatewaySent log).
    mapping(uint64 dst => mapping(uint64 nonce => bytes32)) public sentHash;
    /// @dev Timelock: action id -> earliest execution time.
    mapping(bytes32 id => uint256 eta) public scheduledAt;
    /// @dev Replay protection keyed by (source chain, source gateway, nonce). Including the gateway means that after setPeer
    ///      the new peer's nonces 1..N are not blocked by the old peer's records, and switching back restores the old peer's records.
    mapping(uint64 src => mapping(bytes32 gateway => mapping(uint64 nonce => bool))) internal _processedBy;
    /// @dev Owner of the legacy `processed` records: the peer at the time of the first setPeer for that chain. Until then, the current peer.
    mapping(uint64 src => bytes32) public legacyPeerOf;
    mapping(uint64 src => bool) public legacyPeerSet;

    // Events (in addition to IMessageGateway)
    event AttestersSet(address[] attesters, uint8 threshold);
    /// @dev `srcChain`, `dstChain` and `nonce` are informational and not verified; relayers look up signatures by the digest of their own envelope.
    event Attested(bytes32 indexed digest, address indexed attester, uint64 srcChain, uint64 dstChain, uint64 nonce, bytes sig);
    event PeerSet(uint64 indexed chain, bytes32 gateway);
    event PausedSet(bool paused);
    event GuardianSet(address guardian);
    event OrchestratorSet(address orchestrator);
    event Scheduled(bytes32 indexed id, uint256 eta);
    event Cancelled(bytes32 indexed id);
    event OwnershipTransferStarted(address indexed from, address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotGuardian();
    error NotOrchestrator();
    error NotPendingOwner();
    error IsPaused();
    error NoPeer(uint64 chain);
    error BadEnvelope();
    error WrongLane();
    error PayloadHashMismatch();
    error AlreadyProcessed(uint64 src, uint64 nonce);
    error Threshold(uint256 have, uint8 want);
    error BadSignature(uint256 index);
    error UnsortedSigners(uint256 index);
    error UnknownSigner(address who);
    error NotAttester(address who);
    error BadAttesters();
    error NotScheduled(bytes32 id);
    error TimelockPending(bytes32 id, uint256 eta);
    error ZeroAddress();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyOrchestrator() { if (msg.sender != orchestrator) revert NotOrchestrator(); _; }
    modifier whenNotPaused() { if (paused) revert IsPaused(); _; }

    constructor() { _disableInitializers(); }

    /// @param orchestrator_  OrchestratorHub proxy: the only sender and the `receiver` of every inbound envelope
    /// @param localChain_    hub chain id (checked against envelope `dst_chain`)
    /// @param timelockDelay_ delay in seconds for attester, peer and abandon changes (may be 0 on dev networks)
    /// @param attesters_     initial attesters (any order); threshold_ >= 1
    function initialize(address orchestrator_, uint64 localChain_, uint256 timelockDelay_, address[] calldata attesters_, uint8 threshold_)
        external initializer
    {
        if (orchestrator_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        guardian = msg.sender;
        orchestrator = orchestrator_;
        localChain = localChain_;
        timelockDelay = timelockDelay_;
        _setAttesters(attesters_, threshold_);
    }

    // Send (Orchestrator)

    function send(uint64 dstChain, bytes32 receiver, bytes calldata abiMessage) external override onlyOrchestrator returns (uint64 nonce) {
        bytes32 dstGateway = peer[dstChain];
        if (dstGateway == bytes32(0)) revert NoPeer(dstChain);
        PackedCodec.Payload memory p = abi.decode(abiMessage, (PackedCodec.Payload));
        // A FINALIZE fee chunk carries rated-tranche fee mints after the prices; only the product's tranche count
        // splits them. It is fixed at product creation (RegistryFacet), so read it here.
        uint256 tc;
        if (p.kind == PackedCodec.SETTLEMENT_FINALIZE && p.addrs.length > 0) {
            tc = IValuationTrancheCount(IOrchestratorValuation(orchestrator).valuation()).trancheCount(p.productId);
        }
        bytes memory payload = PackedCodec.encode(p, tc);
        nonce = ++outNonce[dstChain];
        bytes memory envelope = encodeEnvelope(
            localChain, dstChain, bytes32(uint256(uint160(address(this)))), dstGateway, nonce,
            bytes32(uint256(uint160(msg.sender))), receiver, keccak256(payload)
        );
        sentHash[dstChain][nonce] = keccak256(envelope);
        emit GatewaySent(dstChain, nonce, receiver, envelope, payload);
    }

    // Deliver (anyone)

    struct Env {
        uint64 srcChain; uint64 dstChain; bytes32 srcGateway; bytes32 dstGateway;
        uint64 nonce; bytes32 sender; bytes32 receiver; bytes32 payloadHash;
    }

    function deliver(bytes calldata envelope, bytes calldata payload, bytes[] calldata sigs) external override whenNotPaused {
        Env memory e = _checkLane(envelope);
        if (keccak256(payload) != e.payloadHash) revert PayloadHashMismatch();
        if (_seen(e.srcChain, e.srcGateway, e.nonce)) revert AlreadyProcessed(e.srcChain, e.nonce);
        _verifySignatures(digestOf(envelope), sigs);
        _processedBy[e.srcChain][e.srcGateway][e.nonce] = true;

        PackedCodec.Payload memory p = PackedCodec.decode(payload);
        IGatewayReceiver(orchestrator).receiveFromGateway(e.srcChain, e.sender, abi.encode(p));
        emit GatewayDelivered(e.srcChain, e.nonce, e.sender, p.kind, p.productId);
    }

    /// @dev Checks envelope length, version and lane (this chain, this gateway, registered peer, Orchestrator as receiver).
    function _checkLane(bytes calldata envelope) internal view returns (Env memory e) {
        if (envelope.length != ENVELOPE_LEN || uint8(envelope[0]) != ENVELOPE_VERSION) revert BadEnvelope();
        e = decodeEnvelope(envelope);
        bytes32 me = bytes32(uint256(uint160(address(this))));
        bytes32 expectedPeer = peer[e.srcChain];
        if (
            e.dstChain != localChain || expectedPeer == bytes32(0) || e.srcGateway != expectedPeer || e.dstGateway != me
                || e.receiver != bytes32(uint256(uint160(orchestrator)))
        ) revert WrongLane();
    }

    /// @dev m-of-n: signer addresses strictly ascending (no duplicates), all attesters, low-s, v in {27, 28}.
    function _verifySignatures(bytes32 digest, bytes[] calldata sigs) internal view {
        if (sigs.length < threshold || threshold == 0) revert Threshold(sigs.length, threshold);
        address last;
        for (uint256 i = 0; i < sigs.length; i++) {
            address who = recoverAttester(digest, sigs[i]);
            if (who == address(0)) revert BadSignature(i);
            if (who <= last) revert UnsortedSigners(i);
            if (!isAttester[who]) revert UnknownSigner(who);
            last = who;
        }
    }

    // Signature publication (attester)

    struct Attestation { bytes32 digest; uint64 srcChain; uint64 dstChain; uint64 nonce; bytes sig; }

    /// @notice A hub attester publishes its signatures as events. The caller must be an attester and every signature must be
    ///         its own; any mismatch reverts the whole call. Writes no state. Accepted while paused (publishing is harmless,
    ///         and new attesters can post signatures ahead of time during recovery). Signatures for outbound messages must
    ///         come from the destination chain's attester set, so the hub set must include it.
    function attest(Attestation[] calldata items) external {
        if (!isAttester[msg.sender]) revert NotAttester(msg.sender);
        for (uint256 i = 0; i < items.length; i++) {
            Attestation calldata a = items[i];
            if (recoverAttester(a.digest, a.sig) != msg.sender) revert BadSignature(i);
            emit Attested(a.digest, msg.sender, a.srcChain, a.dstChain, a.nonce, a.sig);
        }
    }

    // Envelope and signature helpers (view)

    /// @notice Digest signed by attesters.
    function digestOf(bytes calldata envelope) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(SIGNING_DOMAIN, envelope));
    }

    /// @notice Recovers the signer from a 65-byte `r|s|v` signature. Returns address(0) if malformed or high-s.
    function recoverAttester(bytes32 digest, bytes calldata sig) public pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if ((v != 27 && v != 28) || uint256(s) > HALF_N) return address(0);
        return ecrecover(digest, v, r, s);
    }

    /// @notice Pre-check for relayers: evaluates delivery conditions (lane, hash, replay, signatures) without state changes; failures revert.
    function check(bytes calldata envelope, bytes calldata payload, bytes[] calldata sigs) external view returns (uint64 srcChain, uint64 nonce) {
        Env memory e = _checkLane(envelope);
        if (keccak256(payload) != e.payloadHash) revert PayloadHashMismatch();
        if (_seen(e.srcChain, e.srcGateway, e.nonce)) revert AlreadyProcessed(e.srcChain, e.nonce);
        _verifySignatures(digestOf(envelope), sigs);
        PackedCodec.decode(payload);
        return (e.srcChain, e.nonce);
    }

    function encodeEnvelope(
        uint64 srcChain, uint64 dstChain, bytes32 srcGateway, bytes32 dstGateway,
        uint64 nonce, bytes32 sender, bytes32 receiver, bytes32 payloadHash
    ) public pure returns (bytes memory) {
        return abi.encodePacked(ENVELOPE_VERSION, srcChain, dstChain, srcGateway, dstGateway, nonce, sender, receiver, payloadHash);
    }

    function decodeEnvelope(bytes calldata envelope) public pure returns (Env memory e) {
        if (envelope.length != ENVELOPE_LEN) revert BadEnvelope();
        e.srcChain = uint64(bytes8(envelope[1:9]));
        e.dstChain = uint64(bytes8(envelope[9:17]));
        e.srcGateway = bytes32(envelope[17:49]);
        e.dstGateway = bytes32(envelope[49:81]);
        e.nonce = uint64(bytes8(envelope[81:89]));
        e.sender = bytes32(envelope[89:121]);
        e.receiver = bytes32(envelope[121:153]);
        e.payloadHash = bytes32(envelope[153:185]);
    }

    function attesters() external view returns (address[] memory) { return _attesters; }

    // Administration

    // Timelock
    function attestersId(address[] calldata addrs, uint8 threshold_) public pure returns (bytes32) { return keccak256(abi.encode("attesters", addrs, threshold_)); }
    function peerId(uint64 chain, bytes32 gateway) public pure returns (bytes32) { return keccak256(abi.encode("peer", chain, gateway)); }
    function abandonId(uint64 srcChain, uint64 nonce) public pure returns (bytes32) { return keccak256(abi.encode("abandon", srcChain, nonce)); }
    function orchestratorId(address o) public pure returns (bytes32) { return keccak256(abi.encode("orchestrator", o)); }

    function schedule(bytes32 id) external onlyOwner {
        uint256 eta = block.timestamp + timelockDelay;
        scheduledAt[id] = eta;
        emit Scheduled(id, eta);
    }

    function cancel(bytes32 id) external onlyOwner { delete scheduledAt[id]; emit Cancelled(id); }

    function _consume(bytes32 id) internal {
        uint256 eta = scheduledAt[id];
        if (eta == 0) revert NotScheduled(id);
        if (block.timestamp < eta) revert TimelockPending(id, eta);
        delete scheduledAt[id];
    }

    /// @notice Replaces the attester set (owner, timelocked).
    function setAttesters(address[] calldata addrs, uint8 threshold_) external onlyOwner {
        _consume(attestersId(addrs, threshold_));
        _setAttesters(addrs, threshold_);
    }

    function _setAttesters(address[] calldata addrs, uint8 threshold_) internal {
        if (threshold_ == 0 || addrs.length < threshold_ || addrs.length > MAX_ATTESTERS) revert BadAttesters();
        for (uint256 i = 0; i < _attesters.length; i++) isAttester[_attesters[i]] = false;
        delete _attesters;
        for (uint256 i = 0; i < addrs.length; i++) {
            if (addrs[i] == address(0) || isAttester[addrs[i]]) revert BadAttesters();
            isAttester[addrs[i]] = true;
            _attesters.push(addrs[i]);
        }
        threshold = threshold_;
        emit AttestersSet(addrs, threshold_);
    }

    /// @notice Sets the gateway on the remote chain (32-byte address on non-EVM chains). 0 closes the lane to that chain. Owner, timelocked.
    function setPeer(uint64 chain, bytes32 gateway) external onlyOwner {
        _consume(peerId(chain, gateway));
        if (!legacyPeerSet[chain]) (legacyPeerSet[chain], legacyPeerOf[chain]) = (true, peer[chain]); // pin the owner of the legacy records
        peer[chain] = gateway;
        emit PeerSet(chain, gateway);
    }

    /// @notice Marks a permanently failing message as processed without executing it (owner, timelocked).
    function abandon(uint64 srcChain, uint64 nonce) external onlyOwner {
        _consume(abandonId(srcChain, nonce));
        bytes32 g = peer[srcChain];
        if (g == bytes32(0)) revert NoPeer(srcChain);
        if (_seen(srcChain, g, nonce)) revert AlreadyProcessed(srcChain, nonce);
        _processedBy[srcChain][g][nonce] = true;
        emit GatewayAbandoned(srcChain, nonce);
    }

    /// @notice Whether the message was processed, for the current peer.
    function isProcessed(uint64 srcChain, uint64 nonce) external view override returns (bool) { return _seen(srcChain, peer[srcChain], nonce); }

    function _seen(uint64 src, bytes32 gw, uint64 nonce) internal view returns (bool) {
        if (_processedBy[src][gw][nonce]) return true;
        bytes32 legacy = legacyPeerSet[src] ? legacyPeerOf[src] : peer[src];
        return gw == legacy && processed[src][nonce];
    }

    // Immediate (owner / guardian)
    function setGuardian(address g) external onlyOwner { guardian = g; emit GuardianSet(g); }

    /// @notice Pauses or resumes delivery. send is not blocked since it does not depend on attesters.
    function pause(bool on) external {
        if (msg.sender != guardian && msg.sender != owner) revert NotGuardian();
        paused = on;
        emit PausedSet(on);
    }

    /// @notice Replaces the Orchestrator proxy (owner, timelocked). It is the only allowed sender and the receiver of every
    ///         inbound envelope, so it has the same delay as attester and peer changes.
    function setOrchestrator(address o) external onlyOwner {
        if (o == address(0)) revert ZeroAddress();
        _consume(orchestratorId(o));
        orchestrator = o;
        emit OrchestratorSet(o);
    }

    function transferOwnership(address to) external onlyOwner { pendingOwner = to; emit OwnershipTransferStarted(owner, to); }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }
}
