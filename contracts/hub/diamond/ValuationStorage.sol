// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IInvestmentsV2 } from "../../interfaces/IInvestmentsV2.sol";
import { ITrancheSystemU } from "../../interfaces/ITrancheSystemU.sol";
import { ITranchePermissionsU } from "../../interfaces/ITranchePermissionsU.sol";
import { MsgCodec } from "../../MsgCodec.sol";
import { OrchestratorHub } from "../OrchestratorHub.sol";

/// @title  ValuationStorage
/// @notice Diamond storage for the hub's global Valuation, which serves all products. Split into a global area
///         (wiring, protocol settings, spoke chain registry) and a per-productId area (Product).
///         - The hub only keeps records: assets live on spokes; the hub prices tranches from spoke reports and
///           instructs asset movements.
///         - Valuation is the source of truth for product configuration (tranches, vaults, chain weights, APR,
///           adapters); the pallet (0x600) receives copies for record keeping.
///         - The pallet accepts all products from the single Valuation address, so its caller check does not
///           distinguish products. Writes must always go through the Product of the productId passed as argument.
///         - Spoke chain addresses (Manager, asset, vaults, adapters, investors) are bytes32 (Addr32); only hub-local
///           addresses are `address`.
library ValuationStorage {
    // ERC-7201 namespaced storage slot.
    bytes32 internal constant SLOT = 0x840aeddbd2dc966a4a49afe865b4123ca47fd424ed0e682b51d12c50400f8c00;

    /// @dev Max FINALIZE chunks per chain in one round. The hub chain registry accepts 32 records per leg slot (retries
    ///      included), so a leg must stay within that to complete; 20 leaves 12 for re-sends. EVM spokes track up to 256
    ///      chunk bits. The spoke RESPONSE chunk count check uses this value too.
    uint32 internal constant MAX_CHUNKS = 20;
    /// @dev Max FINALIZE chunks for a Solana chain; the Solana spoke tracks 16 chunk bits.
    uint32 internal constant MAX_SVM_CHUNKS = 10;

    uint8 internal constant PHASE_IDLE = 0;
    uint8 internal constant PHASE_COLLECTING = 1;
    uint8 internal constant PHASE_FINALIZING = 2;

    /// @dev Spoke chain VM; selects how product addresses are predicted (EVM: CREATE2, SVM: precompile-derived address).
    uint8 internal constant VM_EVM = 0;
    uint8 internal constant VM_SVM = 1;

    struct Tranche {
        uint256 units;
        uint256 lastPrice;
        uint256 principal;
        uint256 target;
        uint256 settlePrice;
        uint256 apr;          // rated tranche target annual rate (WAD), set by the curator and mirrored to the pallet
        uint8   trancheType;  // pallet convention: 0 = Junior, 1 = Senior
        // Rated tranche fees (JR uses Product.mgmtFeeBps, perfFeeBps, jrHwm). Paid by minting this tranche's shares,
        // so only this tranche is diluted.
        uint16  mgmtFeeBps;   // annual, on tranche NAV
        uint16  perfFeeBps;   // on price gains above feeHwm
        uint256 feeHwm;       // price high-water mark (WAD; 0 = unset, treated as 1.0)
    }

    /// @dev `state` is the decision made in a settle round (ResponseFacet._fundRedeems): REQ_OPEN undecided,
    ///      REQ_APPROVED approved this round (included in FINALIZE), REQ_CARRIED deferred to the next settle.
    ///      It shares a slot with orderType (still 5 slots), and is written in place instead of copying the request
    ///      (a copy costs about 104k gas per request).
    /// @dev `carried` = 1 once a settle has carried the request at least once; such a request can be refunded by the
    ///      owner (ChainAdminFacet.refundRequest). It shares the slot with `state` (size unchanged).
    struct PendingReq { bytes32 requestId; uint64 srcChain; uint8 tranche; bytes32 controller; uint256 amount; uint8 orderType; uint8 state; uint8 carried; }
    uint8 internal constant REQ_OPEN = 0;
    uint8 internal constant REQ_APPROVED = 1;
    uint8 internal constant REQ_CARRIED = 2;
    /// @dev PendingReq.carried bits: CARRIED_BIT = carried at least once (the owner can refund it), HELD_BIT = a JR
    ///      redeem held for coverage (no funds are withdrawn for it).
    uint8 internal constant CARRIED_BIT = 1;
    uint8 internal constant HELD_BIT = 2;
    /// @dev Minimum price for approving deposits (1e-6 in WAD). If a tranche's settled price is lower (near-total
    ///      loss), its pending deposits are deferred to the next settle. Minting at such a price would inflate units
    ///      so much that later prices move only in whole wei and recorded value could exceed assets.
    uint256 internal constant MIN_DEPOSIT_PX = 1e12;
    /// @dev Whether a deposit can be approved at this price: the price is at least MIN_DEPOSIT_PX and the minted
    ///      share amount (same formula as FinalizeFacet._approveDeposit) fits in uint64. FINALIZE to gateway chains
    ///      encodes amounts as u64, and an overflow would revert and stall the round. Applied to all chains, since it
    ///      only triggers near the minimum price with very large deposits.
    function depositFits(uint256 amount, uint256 px) internal pure returns (bool) {
        return px >= MIN_DEPOSIT_PX && amount * 1e18 / px <= type(uint64).max;
    }
    /// @dev Whether this settle approves the deposit: depositFits, and, for a rated tranche, the tranche meets its
    ///      target (otherwise every tranche below it has absorbed losses). Approving then would mint many shares at a
    ///      low price while the target grows only by the amount paid in, so new deposits would share in the existing
    ///      holders' recovery. The two +2 terms allow for price rounding: the recomputation after the rated fee mint
    ///      (_feeOn) can lower nav to units/1e18 + 1 wei, and a healthy tranche must not be carried (units > 1e18
    ///      included). The most a shortfall can be missed by is about 2*units/1e18 + 2 wei.
    function depositOk(Tranche storage tr, bool rated, uint256 amount) internal view returns (bool) {
        if (!depositFits(amount, tr.settlePrice)) return false;
        return !rated || tr.units == 0 || (tr.settlePrice + 2) * tr.units / 1e18 + 2 >= tr.target;
    }
    /// @dev Report validity window. After this long since collection started, the round's reports are not used to
    ///      set prices (neither automatically nor via acceptNav). Collection start is no later than the spoke
    ///      valuation time.
    uint64 internal constant NAV_MAX_AGE = 12 hours;
    uint16 internal constant MIN_NAV_MOVE_BPS = 50;   // lower bound for the NAV breaker limit (0.5%), so it cannot be set tight enough to halt every round
    uint256 internal constant MAX_APR = 0.5e18;       // max rated tranche target annual rate (WAD, 50%)
    uint16 internal constant MIN_CHUNK = 5;           // min FINALIZE chunk size
    /// @dev Max requests in one round's queue (pending), across all chains (30 per chunk x 20 chunks). This is within
    ///      the hub chain's per-round limit of 1,000 approval records. Some txs that cannot be split loop over all of
    ///      pending: the last response (relayer; redeem decisions and chunk planning, about 22M gas for 600 redeems) and
    ///      trySettle's deferral of young redeems (_deferYoungRedeems, about 100k gas each). With redeemLead on, more
    ///      than about 450 young redeems would take trySettle over 50M gas. Per-chain caps (chunk size x chunk count
    ///      cap) apply separately. A settle round close is split across continueFinalize calls (CLOSE_BUDGET).
    uint256 internal constant MAX_ROUND_REQUESTS = 600;
    /// @dev Work done in one settle round close call. One unit = clearing or compacting one queue entry (about 25k
    ///      gas); moving one next-round request costs 5 (5 new slots, about 125k gas). 1,000 units is about 25M gas plus
    ///      the final close work in the last call, within the 50M hub tx gas limit.
    uint256 internal constant CLOSE_BUDGET = 1000;
    uint256 internal constant CLOSE_MOVE_COST = 5;
    /// @dev Max requests a NAV round close moves from the next-round queue (it runs inside the relayer tx that delivers
    ///      the last response). The rest are moved by a later close.
    uint256 internal constant NAV_CLOSE_MOVES = 50;
    /// @dev Max FINALIZE chunk size for a product with a Solana chain. Above it the fee chunk (above 27, every chunk)
    ///      cannot be delivered to Solana. The old rule (chain count x chunk size <= 30) kept products with 2 or more
    ///      chains at 15 or less, which met this limit only by chance.
    uint16 internal constant MAX_SVM_CHUNK = 20;
    /// @dev Max chains per product; the same maximum the old rule (30 / min chunk 5) allowed.
    uint256 internal constant MAX_PRODUCT_CHAINS = 6;
    /// @dev Max length of `owes`. When full, closing a round does not order new cross-chain adapter withdrawals
    ///      until earlier entries are transferred. Price finalization scans the list once.
    uint256 internal constant MAX_OWES = 32;
    struct RespState { uint32 expected; uint32 receivedCount; uint256 receivedBits; }
    struct FinChunk {
        uint32 start; uint32 end;
        uint256 payout;       // total redeem payout in this chunk; retryFinalize sends the same value
        bool sent;
        uint32 depStart; uint32 depEnd;
        uint32 redStart; uint32 redEnd;
    }
    struct FeeMint { bytes32[] to; uint256 packed; uint256[] rated; // packed = JR units for recipient 0 | recipient 1 units << 128; rated[t] = same for rated tranche t (empty if none)
        // Partner volume snapshot (per partner, summed over chains). No longer written; kept so re-sends of older
        // rounds produce the same bytes.
        bytes32[] partners; uint256[] partnerVolume;
        // Partner payouts (JR shares) fixed in this round; sent in FINALIZE chunk 0 on the fee chain (PartnerLib.payouts).
        bytes32[] payoutPartners; uint256[] payouts; }
    /// @dev Per-chain sync point sent in COLLECT; the spoke responds only after it has applied at least this much.
    struct SpokeSync { uint256 routes; uint256 finSid; uint32 finChunks; } // ROUTE messages sent; last settlement FINALIZEd to the chain and its chunk count

    /// @dev Spoke chain registered by the protocol. For EVM spokes the hub predicts the product addresses the Manager
    ///      deploys with CREATE2 (Manager address + per-kind BeaconProxy init code hash).
    struct SpokeChain {
        bool    enabled;
        bytes32 manager;         // spoke Manager (CREATE2 deployer on EVM)
        bytes32 asset;           // spoke base asset (USDC); pallet tranche asset for non-CCCP products
        bytes32 vaultInitHash;
        bytes32 shareInitHash;
        bytes32 mcInitHash;
        uint256 ackCarrier;      // amount sent with the config message; the spoke uses it to pay for its deployment reply (spoke-to-hub minimum transfer amount)
        bytes32 cccpAsset;       // spoke CCCP token; pallet tranche asset for CCCP-bridge products (0 = use asset)
        uint8   vm;              // VM_EVM / VM_SVM. For SVM: manager = program id, init hashes unused, ackCarrier 0 (gateway transport)
    }

    /// @dev A product's spoke chain configuration. Element of the Product.chains dynamic array, so adding a field would
    ///      shift later elements: do not add fields.
    struct ChainCfg {
        uint64  chainId;
        uint16  weightBps;       // share of product capital on this chain (sum = 10_000)
        bytes32 mcAdapter;       // predicted address (the spoke's deployProduct deploys it there)
        uint256 weightsVersion;  // adapter allocation version for this chain; +1 per ALLOCATION_SYNC
        bytes32[] adapters;      // yield adapters on this chain (chosen by the curator; may be empty)
        uint16[]  adapterWeights;
    }

    struct Product {
        // ── Configuration ──
        address curator;                      // this product's ProductManager
        uint8   trancheCount;
        uint8   bridge;                       // cross-spoke transfer method (MsgCodec.BRIDGE_*); NONE = each chain invests only its own deposits
        bool    paused;
        bool    active;                       // all spokes confirmed deployment; no settlement before this
        uint8   liveCount;
        mapping(uint64 => bool) chainLive;
        ChainCfg[] chains;
        mapping(uint64 => bool) adapterOnly;  // true = no user vaults on that chain (adapters only, no requests)
        mapping(uint8 => Tranche) tr;
        mapping(uint64 => mapping(uint8 => bytes32)) vaultOf;     // chain => tranche => vault
        mapping(uint64 => mapping(bytes32 => uint8)) trancheOfP1; // chain => vault => tranche + 1 (0 = not registered)
        mapping(uint64 => mapping(bytes32 => uint256)) unitsOfVault;
        uint16  finalizeChunkSize;            // deposits + redeems per chunk; 0 = default 10

        // ── Curator terms ──
        uint32  timelock;                     // seconds; set by the curator, at least the protocol minTimelock
        mapping(bytes32 => uint64) queued;    // keccak256(abi.encode(pid, calldata)) => queue time (executable after the effective timelock; expires)
        uint16  mgmtFeeBps;                   // annual, on JR NAV
        uint16  perfFeeBps;                   // on JR price gains above jrHwm
        address feeRecipient;
        uint256 jrHwm;                        // JR price high-water mark (WAD)
        uint64  lastFeeAt;                    // last management fee accrual; fees are charged only in settle rounds
        uint64  lastAccrue;                   // last rated tranche target accrual
        uint16  minJrBps;                     // min JR/SR ratio; a JR redeem that would go below it is deferred to the next settle (0 = off)
        uint16  srBufferBps;                  // rated deposits allowed only while SR NAV <= JR NAV / buffer (0 = off)
        uint256 shortfallPx;                  // JR loss halt price (WAD, 0 = off)
        bool    depositsHalted;               // set when settled JR price <= shortfallPx; cleared by curator or guardian

        // ── Rounds and request queues ──
        uint256 settlementId;
        bool    settleRound;                  // true = settle round (approvals and FINALIZE), false = NAV-only round
        uint8   phase;
        PendingReq[] pending;
        uint256 pendingDepositAssets;
        PendingReq[] pendingNext;             // queue for the next round; only [nextHead, length) is valid, srcChain 0 = already moved
        uint256 pendingDepositAssetsNext;
        PendingReq[] carried;                 // unused; deferral uses REQ_CARRIED in pending. Leftover entries are drained once by FinalizeFacet._closeStep
        mapping(bytes32 => bool) heldOf;      // unused; kept for storage layout. Coverage holds use HELD_BIT in PendingReq.carried (no new slot writes)
        mapping(bytes32 => uint256) pulledOf; // unused; kept for storage layout
        mapping(bytes32 => bool) seenReq;     // accepted requestIds, so a request delivered twice is not approved twice

        // ── Collection (RESPONSE reports) ──
        uint64[] collectChains;
        mapping(uint64 => RespState) resp;
        uint256 respDoneCount;
        bytes[] navValsBuf;
        mapping(uint64 => uint256) navOf;
        mapping(uint64 => uint256) payoutAvailOf;  // per chain: funds available for redeem payouts
        mapping(uint64 => uint256) moveOutOf;      // per chain: cumulative amount sent out
        mapping(uint64 => uint256) moveInOf;       // per chain: cumulative amount received
        mapping(uint64 => uint256) depositCumOf;   // per chain: cumulative deposits
        mapping(uint64 => uint256) freeOf;         // per chain: amount withdrawable from adapters (reduced by this close's instructions)
        mapping(uint64 => uint256) approvedDepOf;  // per chain: cumulative approved deposits; depositCumOf minus this = deposits without shares yet

        // ── Movement instructions ──
        mapping(uint64 => uint256) holdOf;    // per chain: approved deposits not yet routed at close. Unapproved deposits stay as cash in the spoke depositHold
        uint256[] moves;                      // fund moves for this settle [from, to, amount, ...]; sent as ROUTE at close

        // ── Finalize plan and outputs (keyed by sid so retryFinalize works after close) ──
        mapping(uint256 => uint64[]) finChains;
        mapping(uint256 => mapping(uint64 => MsgCodec.SettleItem[])) finDeps;
        mapping(uint256 => mapping(uint64 => MsgCodec.SettleItem[])) finReds;
        mapping(uint256 => mapping(uint64 => FinChunk[])) finPlan;
        mapping(uint256 => FeeMint) feeMintOf; // sid => fee shares minted in that round
        uint256 finSentCount;
        uint256 finTotalCount;

        // ── Round gating and queues (append new fields at the end only) ──
        uint64  lastCloseAt;                  // last round close time; used for the NAV round interval
        uint64  collectStartedAt;             // current collection start time; lower bound for abort and restart
        uint64  collectAttempt;               // collection attempt number (monotonic per product); used as COLLECT/RESPONSE requestId
        uint256 nextHead;                     // read position in pendingNext
        uint256 nextSrDep;                    // sum of rated tranche deposits in pendingNext (for coverage)
        uint256 openRedeems;                  // number of unapproved redeems (pending, deferred and next round)
        mapping(uint64 => SpokeSync) syncOf;  // per-chain sync point for responses
        mapping(uint256 => uint256[]) finPrices; // sid => FINALIZE sharePrices, so re-sends of past rounds produce the same bytes
        mapping(uint64 => mapping(uint256 => bytes32)) routeHashOf; // chain => ROUTE sequence => message hash (checked by retryRoute)
        uint256 nextHoles;                    // number of emptied entries (srcChain 0) in pendingNext [nextHead, length)
        mapping(uint256 => uint64[]) finDeclared; // sid => FINALIZE chains declared in SettleStarted. Planning uses this list, so a chain whose redeems were all deferred still gets one empty chunk
        uint32  redeemLead;                   // seconds a redeem must wait after queueing before a settle round includes it (0 = off)
        uint16  maxNavMoveBps;                // curator NAV breaker (0 = protocol default); a larger move from the last settled NAV stops price finalization
        bool    navHold;                      // breaker tripped after the last response; cleared by acceptNav or abortCollect
        uint256 lastProductNav;               // breaker reference: last settled product NAV plus approved deposits minus approved redeem payouts (so flows alone do not trip it)
        mapping(bytes32 => uint64) redeemQueuedAt; // redeem requestId => time queued on the hub (for redeemLead)
        bytes32 feeRecipient32;               // 32-byte fee share recipient when the fee chain is SVM (EVM uses feeRecipient); 0 = unset
        mapping(uint8 => uint256) mgmtBpsSec; // per tranche: accrued management fee (bps x seconds) at the old rate when the rate changes; cleared when charged
        uint64  feeRollAt;                    // last time mgmtBpsSec was accrued (0 = since lastFeeAt)
        mapping(uint256 => uint8) stopsOf;    // sid => curator abort/restart count (up to MAX_STOPS), so the fee period cannot be extended
        mapping(uint64 => bytes32[]) partnersOf;                    // chain => partners reported in this collection (last RESPONSE chunk)
        mapping(uint64 => mapping(bytes32 => uint256)) partnerVolumeOf; // unused; kept for storage layout
        mapping(uint64 => mapping(bytes32 => mapping(uint8 => uint256))) partnerUnitsOf; // chain => partner => tranche => PartnerShareToken supply (last RESPONSE chunk)
        mapping(bytes32 => uint16) partnerRateBps;    // partner => fee rate (setPartnerTerms); 0 = no payout
        mapping(bytes32 => uint256) partnerRoundCap;  // partner => max JR shares paid per round; 0 = no payout
        // ── Redeem funding records ──
        // Spokes report only a total of payout funds (payoutAvailOf), not who they belong to. So per chain the hub
        // accumulates, in instruction order, the amounts it instructed to arrive in that chain's payout funds (inOf),
        // and records each amount owed to another chain as a range of that cumulative total (owes). An owed amount
        // counts as arrived once the chain's cumulative arrivals (reported funds + outOf) reach its range. Earlier
        // instructions are matched first, so later redeems cannot take funds reserved for earlier ones.
        // Funds reserved for a chain's own redeems are computed, not stored (RedeemLib.provOf):
        //   inOf - outOf - (owed from this chain to others) + (owed from others to this chain).
        // At close, only the pending redeem need minus this value is newly requested.
        mapping(uint64 => uint256) inOf;  // chain => cumulative amount instructed into its payout funds (local cash, adapter
                                          //         withdrawals, transfers from other chains). Raised to the spoke's reported
                                          //         cumulative arrivals if higher (untracked funds belong to that chain)
        mapping(uint64 => uint256) outOf; // chain => cumulative amount instructed out of its payout funds (approved payouts + transfers to other chains)
        Owe[] owes;                       // amounts withdrawn for another chain's redeems and not yet transferred, in instruction order; removed when done
        uint64  pendingChain;             // chain added by addProductChain awaiting the spoke's deployment reply (value stays after the reply; check chainLive). Target of cancelProductChain
        bool    feeRecipientLocked;       // owner locked feeRecipient/feeRecipient32, so with a fee splitter the curator cannot redirect fees around partner and protocol shares
        mapping(uint64 => bytes32) assetOf; // chain => asset chosen at product creation (0 = default: the chain's CCCP token for CCCP bridge, else the base asset)
        mapping(bytes32 => uint64) refundedTo; // request refunded by the owner => its chain (ChainAdminFacet.retryRefund re-sends it); appended at the end
        // Settle round close progress (FinalizeFacet._closeStep; appended at the end): 0 = not started, 1 = compact
        // carried requests, 2 = clear approved entries, 3 = promote the next-round queue.
        uint8  closeStage;
        uint32 closeRead;  // stage 1: next pending entry to read; stage 3: next pendingNext entry to scan
        uint32 closeWrite; // stages 1 and 2: number of carried requests kept (compacted into [0, closeWrite)); stage 3: skips still allowed
    }

    /// @dev Amount withdrawn from chain `from`'s adapters for chain `to`'s redeems and not yet transferred to `to`.
    ///      It is the range [end - left, end) of inOf[from]; the part reached by `from`'s cumulative arrivals has
    ///      arrived, and transfers consume the range from its start.
    struct Owe {
        uint64 from;
        uint64 to;
        uint256 left;
        uint256 end;
    }

    struct Layout {
        OrchestratorHub orchestrator;
        IInvestmentsV2 investments;      // investments precompile (0x...0301)
        ITrancheSystemU trancheSystem;   // tranche system precompile (0x...0600)
        ITranchePermissionsU permissions; // permissions precompile (0x...0602); ProductManager writes the investor whitelist
        address baseAsset;               // hub base asset (pallet ValuationInput.base_asset)
        address productManagerBeacon;    // beacon for ProductManager proxies
        address guardian;
        address protocolFeeRecipient;
        uint16  protocolFeeShareBps;     // protocol share of curator fees
        uint32  productPrefix;           // upper 32 bits of productId
        uint32  productSeq;              // lower 32 bits of productId; +1 per createProduct
        bool    paused;                  // global pause (guardian or owner)
        uint256 reentrancy;
        mapping(uint64 => SpokeChain) spokeChains;
        mapping(uint64 => uint8) bridgesOf;   // per chain: allowed bridge methods as bits (1 << BRIDGE_*)
        mapping(uint64 => Product) products;
        // ── Append new fields at the end only ──
        mapping(address => bool) keepers;     // may trigger rounds and re-sends (managed by owner)
        uint32  navGap;                       // min seconds between NAV rounds, from the last close (0 = default 1 hour)
        uint32  minTimelock;                  // min curator timelock (seconds)
        uint16  navBreakerDefaultBps;         // protocol default NAV breaker (0 = off); used when the curator value is 0
        uint16  navBreakerCeilBps;            // max curator breaker value (0 = no max); curators can only be stricter
        mapping(uint64 => bytes32) protocolFeeRecipientOf; // per SVM chain: protocol fee recipient used instead of protocolFeeRecipient when it is the fee chain; 0 = no protocol share
        mapping(uint64 => uint16) routedFeeBpsOf; // per chain: max fee (bps) on routed transfers into the chain, at least the largest spoke route maxFeeBps; payout records deduct this
        mapping(uint64 => uint256) routedMinOf; // per chain: min BRIDGE_ROUTED transfer amount (matches spoke BridgeRoute.minAmount); smaller payout transfers are not instructed
        mapping(uint64 => mapping(bytes32 => bool)) assetAllowed; // chain => token => allowed as a product asset (set by owner); base asset and CCCP token need no entry
    }

    function layout() internal pure returns (Layout storage s) {
        bytes32 slot = SLOT;
        assembly { s.slot := slot }
    }
}
