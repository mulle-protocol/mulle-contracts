// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IHook } from "../../cccp/CCCPTypes.sol";
import { SettleApplyLib } from "../../libraries/SettleApplyLib.sol";

/// @title  ManagerStorage
/// @notice Diamond storage for the spoke Manager. One Manager per chain serves all products. Storage is split into a
///         global part (wiring, CCCP, vault registry, request ledger) and a per-productId part (Product).
///         Isolation rules between products:
///         - Product balances (poolCash etc.) live only inside Product, and their total cashTotal stays <= the
///           actual asset balance.
///         - The vault => (productId, tranche) mapping is written only by deployProduct; message productIds are
///           derived from it.
///         - Only the MultichainAdapter created by deployProduct is used for a product, never an arbitrary adapter.
library ManagerStorage {
    /// @dev CCCP route and message cost settings per destination chain. Protocol-level; products cannot change them.
    struct Route { bytes4 chainIndex; bytes16 method; bytes32 tok0; bytes32 tok1; uint256 minAmount; uint256 maxTxFee; bool set; }
    /// @dev CCTP peer on another spoke. For EVM peers the three roles are all the remote Manager, so `manager` is enough.
    ///      Non-EVM peers (32-byte addresses) can use different accounts for the receiving token account, the receiving
    ///      executor and the burn caller, and a different Circle TokenMessenger on the source chain, so these are set
    ///      in the last four fields. A zero field falls back to `manager` / this chain's TokenMessenger.
    struct CctpChain {
        bool set; uint32 domain; bytes32 manager;
        bytes32 mintRecipient;         // mintRecipient for burns (0 => manager)
        bytes32 destinationCaller;     // destinationCaller for burns (0 => manager)
        bytes32 sender;                // checked against the body messageSender on receive (0 => manager)
        bytes32 remoteTokenMessenger;  // checked against the header sender on receive: source chain's Circle TokenMessenger (0 => this chain's tokenMessenger)
    }
    struct VaultInfo { uint64 productId; uint8 tranche; bool registered; }
    /// @dev Asset transfer route to another spoke, for products whose bridge mode is BRIDGE_ROUTED. kind =
    ///      MsgCodec.BRIDGE_CCTP (built-in CCTP) or BRIDGE_ROUTED (a registered IBridgeAdapter); 0 = no route.
    ///      The same entry, keyed by the remote chain id, is used for sending and receiving.
    ///      maxFeeBps = max shortfall on receipt relative to the amount sent. minAmount = transfers below this are
    ///      not sent and stay on this chain (keep equal to the hub's routedMinOf, below which the hub does not
    ///      order payout transfers).
    struct BridgeRoute { uint8 kind; uint16 maxFeeBps; address adapter; uint256 minAmount; }
    /// @dev Conditions for responding to a round's COLLECT: the latest collect attempt and the hub messages it requires
    ///      to have been applied (MsgCodec.CollectGate). builtAttempt = the attempt that built respHash[sid]; when the
    ///      attempt changes, respond re-evaluates.
    struct CollectReq { uint64 attempt; uint64 builtAttempt; uint32 finChunks; uint64 routes; uint256 finSid; } // first four fields share one slot to save COLLECT delivery gas

    uint8 internal constant STATUS_NONE = 0;
    uint8 internal constant STATUS_CONFIGURED = 1; // hub config message received; waiting for deployProduct
    uint8 internal constant STATUS_DEPLOYED = 2;

    struct Product {
        uint8   status;
        uint8   trancheCount;
        bool    paused;                           // product-level pause (guardian or owner)
        address mcAdapter;                        // this product's MultichainAdapter (created by deployProduct)
        uint256 minRequest;
        uint64  reqSeq;                           // requestId sequence
        // deployment parameters from the config message, used by deployProduct
        string[] shareNames;
        string[] shareSymbols;
        address[] initAdapters;
        uint16[]  initWeights;
        mapping(uint8 => address) vaultOf;
        mapping(uint8 => uint256) lastSharePrice;
        uint256 priceVersion;                     // settlement round reflected in lastSharePrice

        // ── deposit gate (hub COLLECT flag and aux fields) ──
        bool    seeded;                           // each tranche has a non-redeemable minRequest seed; user deposits are rejected until then
        bool    gateSet;                          // hub gate received at least once; SR cap not applied before that
        bool    depositsHalted;                   // hub JR-loss halt latch; rejects all JR and SR deposits
        uint256 seniorCap;                        // remaining rated-tranche deposit capacity for this chain; reduced on each deposit

        // ── request lists (records live in global reqOf; requestIds embed productId and are globally unique) ──
        mapping(uint8 => mapping(address => bytes32[])) userDepReqs;
        mapping(uint8 => mapping(address => bytes32[])) userRedReqs;

        // ── product cash accounting (total across products is Layout.cashTotal) ──
        // poolCash = all cash of this product. Earmarked portions within it: depositHold (deposits waiting for a
        // batch instruction), payoutAvail (payout funds, before approval), payoutReserve (approved redemptions
        // waiting for claim), refundOwed (refunded deposits waiting for claim; at the end of the struct).
        // owedAssets = approved redemptions not yet claimed.
        uint256 poolCash;
        uint256 owedAssets;
        uint256 payoutReserve;
        uint256 depositHold;
        uint256 payoutAvail;
        uint256 moveOutCum;                       // cumulative amount sent to other spokes (hub uses it for in-transit amounts)
        uint256 moveInCum;                        // cumulative amount received from other spokes (gross)
        uint256 depositCum;                       // cumulative deposits received on this chain; the hub excludes unapproved deposits from NAV
        uint256 feeTank;                          // prepaid balance for the minimum token amount sent with this product's messages (anyone may top up)
        uint256 hubCarrierIn;                     // minimum amounts that arrived with hub messages and were added to feeTank; returned in the next RESPONSE
        uint256 carrierOut;                       // cumulative minimum amounts sent to the hub (accrued in the hub's balance); offset when returned
        mapping(uint8 => mapping(address => uint256)) feeShares; // fee shares held by the Manager for each recipient, collected with claim

        // ── settlement ──
        mapping(uint256 => bool)    collected;    // COLLECT received for the round; respond is allowed
        uint256 latestCollectSid;
        mapping(uint256 => bytes[]) respChunks;   // unused; kept to preserve storage layout
        mapping(uint256 => uint256) respSentBits; // unused; kept to preserve storage layout
        mapping(uint256 => uint256) finApplied;   // applied FINALIZE chunk bits, so each chunk is applied once

        // ── respond gate (append new fields only at the end of the struct) ──
        uint256 routesIn;                         // ROUTE messages received; respond waits until the count COLLECT requires is reached
        mapping(uint256 => CollectReq) collectReq; // sid => conditions of the latest collect attempt
        mapping(uint256 => uint256) routeSeen;     // bitmap of applied ROUTE sequence numbers (seq >> 8 => word), so resends and duplicates apply once
        mapping(uint256 => bytes32[]) respHash;    // sid => keccak256 of each RESPONSE chunk for the current attempt; retryResponse may resend only these bytes
        address asset;                             // this product's asset: cccpAsset for CCCP-bridged products, otherwise Layout.asset; 0 = use Layout.asset
        // ── unused partner snapshot fields; kept to preserve storage layout ──
        uint256 partnerSnapSid;
        address[] snapPartners;
        mapping(address => uint256) snapVolume;
        // ── partner payouts (fee chain): cumulative per-partner JR share amounts from FINALIZE chunk 0; read by PartnerFeeSplitter ──
        address[] payoutPartners;                      // partners that have ever had a non-zero total
        mapping(address => uint256) partnerPayoutCum;  // partner => total confirmed payout so far (never decreases)
        bool    gateFirst;                             // chain added to a running product; user deposits are rejected until the hub gate (first COLLECT) arrives
        uint256 refundOwed;                            // refunded deposits not yet taken back with claimRefund; a separate portion of poolCash, kept apart from payout funds. Appended at the end
        uint256 maxRequest;                            // max amount (in assets) of one request: for a deposit the amount the Manager received, for a redeem the shares valued at the last settled price. 0 = no limit. Appended at the end
    }

    // ERC-7201 namespaced storage slot.
    bytes32 internal constant SLOT = 0x7ed8b7fe357e70c8846e4383607beb1b9efb725d0b26aa3b6551ae142dd0c700;

    struct Layout {
        // ── global wiring ──
        address asset;                 // base asset (USDC); non-zero marks the Manager as initialized
        uint64  localChainId;
        uint64  hubChainId;
        address hubOrchestrator;       // authenticated sender of hub messages
        bool    paused;                // global pause (guardian or owner)
        address guardian;              // can only pause; no access to funds or settings
        uint256 reentrancy;            // global lock so adapter callbacks cannot reenter through another product's path
        uint256 cashTotal;             // sum of product poolCash
        uint256 feeTankTotal;          // sum of product feeTank; surplus = balance - cashTotal - feeTankTotal

        // ── product deployment (BeaconProxy + CREATE2, salt = productId, tranche, kind) ──
        address vaultBeacon;
        address shareBeacon;
        address mcAdapterBeacon;
        address whitelistHook;         // global VaultWhitelistHook (mappings per share and vault)
        address feeSponsorHook;

        mapping(uint64 => Product) products;
        mapping(address => VaultInfo) vaultInfo;  // vault => product and tranche (written only by deployProduct)
        mapping(address => address) vaultOfShare; // share => vault

        // ── request ledger (global; modified by SettleApplyLib) ──
        mapping(bytes32 => SettleApplyLib.Req) reqOf;

        // ── whitelist (vaults are globally unique) ──
        mapping(address => mapping(address => uint256)) whitelistNonceOf;

        // ── CCCP ──
        IHook   hook;
        IERC20  cccpAsset;
        address cccpAdmin;
        mapping(uint64 => Route) routeOf;          // destination chain => route
        mapping(bytes4 => uint64) chainIdOfIndex;  // incoming ChainIndex => chainId

        // ── CCTP V2 (USDC transfers between spokes) ──
        address tokenMessenger;
        address messageTransmitter;
        mapping(uint64 => CctpChain) cctpChains;   // remote chain => CCTP domain and remote Manager
        mapping(uint32 => uint64) chainOfDomain;   // CCTP domain => chainId

        // ── append new fields only at the end of the struct ──
        mapping(address => bool) keepers;          // addresses allowed to call retryResponse (managed by owner)
        mapping(address => uint256) cashTotalOf;   // sum of product poolCash per asset, for surplus calculation when two assets are used (base and CCCP); cashTotal is the overall sum
        mapping(uint64 => BridgeRoute) bridgeRouteOf; // remote chain => asset transfer route (BRIDGE_ROUTED products)
    }

    function layout() internal pure returns (Layout storage s) {
        bytes32 slot = SLOT;
        assembly { s.slot := slot }
    }
}
