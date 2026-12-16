// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IInvestmentsV2 } from "./interfaces/IInvestmentsV2.sol";

/// @title  MsgCodec - single CCCP payload encoding (hub <-> EVM spokes)
/// @notice Every message is one abi.encode(CccpPayload), so off-chain indexers decode all kinds with a single ABI.
///         Only the settlement legs (3, 4, 5) use the chunk fields (COLLECT is always one chunk; tranches <= 10):
///         - chunkCount is fixed once at leg start as ceil(N / CHUNK_SIZE), identical in every chunk; retries keep
///           (chunkIndex, chunkCount).
///         - A FINALIZE leg has at most MAX_CHUNKS = 20 chunks (10 on Solana). A leg with more chunks than the hub chain
///           accepts can never complete (its registry keeps 32 records per slot, retries included). The hub defers
///           requests beyond a chain's per-round capacity (chunk size x chunk cap) or the round's total capacity
///           (MAX_ROUND_REQUESTS) to the next round (RequestOpsFacet._toNextRound, SettleCommon._pullNext).
library MsgCodec {
    // Kind numbers are shared with off-chain consumers; 6, 7, 8, 12, 14 are retired and must not be reused.
    // Assets do not pass through the hub; messages carry only the minimum transfer amount (only BRIDGE forwards assets).
    uint8 internal constant DEPOSIT_REQUEST     = 1;  // Spoke->Hub: deposit request (assets stay in the spoke's deposit hold)
    uint8 internal constant REDEEM_REQUEST      = 2;  // Spoke->Hub: redeem request
    uint8 internal constant SETTLEMENT_COLLECT  = 3;  // Hub->Spoke: one chunk (chunkIndex 0, chunkCount 1)
    uint8 internal constant SETTLEMENT_RESPONSE = 4;  // Spoke->Hub: chunked (unit: adapter valuations)
    uint8 internal constant SETTLEMENT_FINALIZE = 5;  // Hub->Spoke: chunked (unit: requests)
    uint8 internal constant WHITELIST_SYNC      = 9;  // Hub->Spoke
    uint8 internal constant ALLOCATION_SYNC     = 10; // Hub->Spoke
    uint8 internal constant PRODUCT_CONFIG      = 11; // Hub->Spoke: flag = tranche count, aux = minRequest,
                                                      //   addrs/nums = initial yield adapters and weights (may be empty), data = abi.encode(string[] names, string[] symbols)
    /// @dev ROUTE: spoke asset move order. Draws from one bucket on this chain (aux = BUCKET_*) and sends per legs:
    ///      nums = [chainId, amount, target bucket, ...]. Same chain: into that bucket; other chain: via the bridge in flag.
    ///      requestId = tracking ref (round id), amount = per-chain ROUTE sequence (starts at 1; the spoke uses it to
    ///      drop duplicates and match re-sends; 0 = no sequence).
    uint8 internal constant ROUTE               = 13;
    uint8 internal constant PRODUCT_DEPLOYED    = 15; // Spoke->Hub: flag = tranche count, addrs = [vault..., share..., mcAdapter]
    uint8 internal constant REQUEST_REFUND      = 17; // Hub->Spoke: returns a carried request instead of approving it (requestId, no body)
    uint8 internal constant BRIDGE              = 16; // Spoke->Hub->Spoke: carries product assets via CCCP (forwarded by the hub); flag = target bucket,
                                                      //   requestId = ref, aux = destination chainId (to hub) / source chainId (to spoke), amount = declared amount sent

    // Buckets (ROUTE source/target, and the target bucket in arrival messages and CCTP hookData)
    uint8 internal constant BUCKET_HOLD    = 1; // deposit hold (depositHold); draw only
    uint8 internal constant BUCKET_PAYOUT  = 2; // redeem payout funds (payoutAvail)
    uint8 internal constant BUCKET_ADAPTER = 3; // yield adapters (MultichainAdapter); draws only within this chain (withdraw into payout funds)

    // flag values for kind 9 action
    uint8 internal constant ACTION_REVOKE = 0;
    uint8 internal constant ACTION_GRANT  = 1;

    /// @notice Single payload used by every message kind. Field use per kind is listed below; unused fields are 0 or empty.
    struct CccpPayload {
        uint8   kind;          // kind constants above
        uint64  productId;     // always set: uint32 prefix | uint32 seq
        bytes32 requestId;     // 1, 2: request id; 17: request to return; 13, 16: tracking ref; 3, 4: collect attempt number
        uint256 settlementId;  // 3, 4, 5: round; 16: sender sequence (see encodeBridge)
        uint8   flag;          // 3: loss halt; 9: action; 11, 15: tranche count; 13: bridge type; 16: target bucket
        bytes32 account;       // 1, 2: investor; 9: subject; 11: product asset (0 = derived from bridge type). bytes32 address (Addr32)
        bytes32 vault;         // 1, 2, 9: vault address
        uint256 amount;        // 1: assets; 2: shares; 4: chainNav (last chunk); 5: payout total in this chunk; 11: bridge type; 13: ROUTE sequence; 16: declared amount sent
        uint256 aux;           // 3: rated deposit cap; 4: payout funds (last chunk); 5: fee units; 9: propagation nonce;
                               // 10: weightsVersion; 11: minRequest; 13: source bucket; 16: destination/source chainId
        bytes32[] addrs;       // 5: fee recipients; 10, 11: adapters; 15: [vault..., share..., mcAdapter]
        uint256[] nums;        // 3: lastPrices; 4: [cumulative sent, cumulative received, cumulative deposits, withdrawable] (last chunk);
                               // 5: sharePrices; 10, 11: weightBps; 13: legs [chainId, amount, bucket, ...]; 16: [payout portion] (empty if none)
        bytes   data;          // 3: abi.encode(CollectGate); 4: abi.encode(IInvestmentsV2.AdapterValuation[]) for this chunk;
                               // 5: abi.encode(SettleItem[], SettleItem[]) for this chunk;
                               // 11: abi.encode(string[] names, string[] symbols)
        uint32  chunkIndex;    // 3, 4, 5 only; 0-indexed (11: added-chain marker, see markAddedChain)
        uint32  chunkCount;    // 3, 4, 5 only; total chunks for this (settlementId, chainId, leg), same in every chunk, >= 1
    }

    struct SettleItem { bytes32 requestId; bytes32 investor; uint256 amount; } // deposit=shares / redeem=assets

    /// @dev COLLECT data: hub messages the spoke must have applied before responding: number of ROUTEs sent to this chain,
    ///      the last settle round FINALIZEd to this chain (0 = none) and its chunk count. The spoke does not respond until
    ///      all are applied (prevents reporting the previous round's payouts twice).
    struct CollectGate { uint256 routes; uint256 finSid; uint32 finChunks; }

    /// @dev Position returned by a yield adapter on its own chain (IMultiAssetAdapter.assetPositions).
    ///      Converted to IInvestmentsV2.AdapterValuation (bytes32 addresses) for messages and hub records.
    struct AssetPosition {
        address asset;
        uint256 amount;
        uint256 priceUsd; // 1e18
        uint256 usdValue; // base asset units
        bool    counted;
    }

    // Empty values
    function _noAddrs() private pure returns (bytes32[] memory a) { a = new bytes32[](0); }
    function _noNums() private pure returns (uint256[] memory n) { n = new uint256[](0); }

    // Encoders: all return abi.encode(CccpPayload). Non-settlement kinds leave chunk fields at 0.

    function encodeDepositReq(uint64 productId, bytes32 requestId, uint256 amount, address investor, address vault)
        internal pure returns (bytes memory)
    {
        return abi.encode(CccpPayload(DEPOSIT_REQUEST, productId, requestId, 0, 0, _b(investor), _b(vault), amount, 0, _noAddrs(), _noNums(), "", 0, 0));
    }

    function encodeRedeemReq(uint64 productId, bytes32 requestId, uint256 shares, address investor, address vault)
        internal pure returns (bytes memory)
    {
        return abi.encode(CccpPayload(REDEEM_REQUEST, productId, requestId, 0, 0, _b(investor), _b(vault), shares, 0, _noAddrs(), _noNums(), "", 0, 0));
    }

    /// @notice kind 3: collect order (one chunk). lastPrices = finalized prices in tranche (rank) order.
    /// @dev flag = JR loss halt (1), aux = rated tranche deposit cap for this chain (the spoke rejects requests above it),
    ///      requestId = collect attempt number (increases when the same round restarts, so the spoke discards older
    ///      snapshots), data = abi.encode(CollectGate).
    function encodeCollectNav(uint64 productId, uint256 settlementId, uint256[] memory lastPrices, bool halted, uint256 seniorCap,
        uint64 attempt, CollectGate memory gate) internal pure returns (bytes memory)
    {
        CccpPayload memory p;
        p.kind = SETTLEMENT_COLLECT;
        p.productId = productId;
        p.requestId = bytes32(uint256(attempt));
        p.settlementId = settlementId;
        p.flag = halted ? 1 : 0;
        p.aux = seniorCap;
        p.nums = lastPrices;
        p.data = abi.encode(gate);
        p.chunkCount = 1;
        return abi.encode(p);
    }

    /// @dev kind 5 requestId marking that the partner tail in fee chain chunk 0 holds final payout amounts (JR shares).
    ///      If 0, the spoke does not read the tail.
    bytes32 internal constant FINALIZE_PAYOUT_TAIL = bytes32(uint256(1));

    /// @dev kind 4 partner row = tranche (upper 8 bits) | wrapped supply for that tranche (lower 248 bits).
    function partnerRow(uint8 tranche, uint256 units) internal pure returns (uint256) { return (uint256(tranche) << 248) | units; }

    /// @dev kind 4 last-chunk report. partners/partnerVolume = rows of (partner address, partnerRow(tranche, that partner's
    ///      PartnerShareToken supply)) on this chain. One row per partner and tranche; zero supply omitted (equal lengths, empty if none).
    struct NavReport { uint256 nav; uint256 payoutAvail; uint256 moveOut; uint256 moveIn; uint256 depositCum; uint256 free; bytes32[] partners; uint256[] partnerVolume; }

    /// @notice kind 4: NAV response chunk (report only; the only assets carried are the minimum transfer amount).
    ///         Final values are in the last chunk only: amount = chain NAV, aux = payout funds on this chain (payoutAvail),
    ///         nums = [cumulative moved out, cumulative moved in, cumulative deposits, adapter withdrawable, partner rows
    ///         (partnerRow)...], addrs = partner addresses (paired with the tail of nums).
    ///         Cumulative deposits = all deposits this chain received and included in NAV; the hub uses it to exclude
    ///         deposits not yet issued shares. Adapter withdrawable = limit the batch ROUTE at round close can draw from
    ///         this chain's adapters. vals = adapter valuations for this chunk. requestId = collect attempt being answered.
    function encodeNavResponse(
        uint64 productId, uint256 settlementId, uint64 attempt,
        NavReport memory rep,
        IInvestmentsV2.AdapterValuation[] memory vals,
        uint32 chunkIndex, uint32 chunkCount
    ) internal pure returns (bytes memory)
    {
        CccpPayload memory p;
        p.kind = SETTLEMENT_RESPONSE;
        p.productId = productId;
        p.settlementId = settlementId;
        p.requestId = bytes32(uint256(attempt));
        p.data = abi.encode(vals);
        p.chunkIndex = chunkIndex;
        p.chunkCount = chunkCount;
        if (chunkIndex + 1 == chunkCount) {
            p.amount = rep.nav;
            p.aux = rep.payoutAvail;
            uint256 n = rep.partners.length;
            p.nums = new uint256[](4 + n);
            (p.nums[0], p.nums[1], p.nums[2], p.nums[3]) = (rep.moveOut, rep.moveIn, rep.depositCum, rep.free);
            for (uint256 i = 0; i < n; i++) p.nums[4 + i] = rep.partnerVolume[i];
            p.addrs = rep.partners;
        }
        return abi.encode(p);
    }

    /// @notice ROUTE: draw from bucket `from` and send per legs ([chainId, amount, target bucket, ...]). bridge = bridge type
    ///         for other-chain legs. seq = ROUTE sequence for that chain (amount); a re-send uses the same bytes and the
    ///         spoke applies each sequence once.
    function encodeRoute(uint64 productId, bytes32 ref, uint8 from, uint256[] memory legs, uint8 bridge, uint256 seq) internal pure returns (bytes memory) {
        CccpPayload memory p;
        p.kind = ROUTE;
        p.productId = productId;
        p.requestId = ref;
        p.amount = seq;
        p.flag = bridge;
        p.aux = from;
        p.nums = legs;
        return abi.encode(p);
    }
    function leg(uint64 chainId, uint256 amount, uint8 to) internal pure returns (uint256[] memory l) {
        l = new uint256[](3);
        (l[0], l[1], l[2]) = (chainId, amount, to);
    }

    // Spoke-to-spoke bridge type (per product, chosen by the curator). Sent to spokes in the ROUTE flag.
    uint8 internal constant BRIDGE_NONE = 0; // no moves: each chain invests only its own deposits and pays redeems from its own funds
    uint8 internal constant BRIDGE_CCTP = 1; // Circle CCTP V2, spoke to spoke directly
    uint8 internal constant BRIDGE_CCCP = 2; // CCCP, forwarded by the hub Orchestrator in the same delivery tx (only when the spoke asset is the CCCP token)
    uint8 internal constant BRIDGE_ROUTED = 3; // spoke route table: per destination chain, the method set by the spoke owner (CCTP or a registered bridge adapter); default asset only

    /// @dev Payout funds slack: withdrawals and moves are ordered this much above the expected redeem payout, so a settle
    ///      price above the request-time price (last finalized, e.g. accrued SR interest) does not leave the redeem carried
    ///      over indefinitely. Any excess stays in that chain's payout funds for later redeems.
    ///      Fixed 1%: if a single round's price increase exceeds it, the shortfall is withdrawn again next round (no halt).
    uint16 internal constant PAYOUT_SLACK_BPS = 100;
    function withSlack(uint256 x) internal pure returns (uint256) { return x * (10_000 + PAYOUT_SLACK_BPS) / 10_000; }

    /// @notice kind 16: CCCP arrival. Spoke->hub: aux = destination chain; hub->spoke: aux = source chain.
    ///         amount = original declared amount sent (for cumulative reconciliation).
    ///         flag = target bucket; carries the same (productId, bucket, ref) information as CCTP hookData.
    ///         nums = [payout portion]: the PAYOUT part of a combined move, the rest goes to the flag bucket (empty if 0).
    ///         settlementId = seq: the source spoke's cumulative amount sent for this product (including this move); the
    ///         receiver does not read it. Without it, two moves in the same round to the same chain with the same amount
    ///         and bucket would have identical bytes and the processed marker (CccpRetryLib.handled) could not tell them
    ///         apart: if one were applied and the other failed in the handler, recoverMessage would reject it with
    ///         AlreadyHandled. The cumulative value increases with every send.
    function encodeBridge(uint64 productId, uint8 to, bytes32 ref, uint64 chainId, uint256 amount, uint256 payoutPart, uint256 seq) internal pure returns (bytes memory) {
        CccpPayload memory p;
        p.kind = BRIDGE;
        p.settlementId = seq;
        p.productId = productId;
        p.flag = to;
        p.requestId = ref;
        p.aux = chainId;
        p.amount = amount;
        if (payoutPart > 0) { p.nums = new uint256[](1); p.nums[0] = payoutPart; }
        return abi.encode(p);
    }

    // CCTP hookData: same information as a CCCP arrival (kind 16), so the receiving Manager knows the target bucket.
    // Fixed 4 words / 128 bytes (relayers recognize our hook data by length 128). Layout: abi.encode(uint8 version = 1,
    // uint64 productId, uint256 bucketWord, bytes32 ref); bucketWord low byte = bucket, upper bits = payout portion.
    // One burn can carry both payout (PAYOUT) and placement (ADAPTER): the receiver credits the payout portion first,
    // then the rest to the bucket.
    function encodeCctpHook(uint64 productId, uint8 to, bytes32 ref, uint256 payoutPart) internal pure returns (bytes memory) {
        return abi.encode(uint8(1), productId, uint256(to) | (payoutPart << 8), ref);
    }
    function decodeCctpHook(bytes memory h) internal pure returns (uint64 productId, uint8 to, bytes32 ref, uint256 payoutPart) {
        uint256 w;
        (, productId, w, ref) = abi.decode(h, (uint8, uint64, uint256, bytes32));
        (to, payoutPart) = (uint8(w), w >> 8);
    }

    /// @notice kind 5: settlement result chunk. Fee chain chunk 0 also carries the JR fee share mint:
    ///         addrs = recipients (curator[, protocol]), aux = recipient0 units | recipient1 units << 128; other chunks
    ///         have empty arrays and 0. In a round with fees minted, flag = recipient count and nums = prices (tc) |
    ///         rated mints (tc - 1, or none). If partners are paid, partner addresses follow in addrs, per-partner final
    ///         payout amounts (JR shares) follow in nums, and requestId = FINALIZE_PAYOUT_TAIL; the spoke adds them to
    ///         per-partner totals and the distributor pays that amount.
    ///         payoutAmount = total payout of the redeems in this chunk; each chunk carries only its own part, and a
    ///         re-send has the same bytes. Idempotency key is (sid, chunkIndex).
    ///         The caller fills productId, settlementId, amount (payoutAmount), aux, addrs, nums (sharePrices),
    ///         data (abi.encode(deposits, redeems)), chunkIndex and chunkCount (passing them as arguments would hit stack too deep).
    function encodeSettleDistribute(CccpPayload memory p) internal pure returns (bytes memory) {
        p.kind = SETTLEMENT_FINALIZE;
        return abi.encode(p);
    }

    function encodeWhitelist(uint64 productId, bytes32 vaultAddress, bytes32 who, uint8 action, uint256 nonce)
        internal pure returns (bytes memory)
    {
        return abi.encode(CccpPayload(WHITELIST_SYNC, productId, 0, 0, action, who, vaultAddress, 0, nonce, _noAddrs(), _noNums(), "", 0, 0));
    }

    function encodeRefund(uint64 productId, bytes32 requestId) internal pure returns (bytes memory) {
        return abi.encode(CccpPayload(REQUEST_REFUND, productId, requestId, 0, 0, bytes32(0), bytes32(0), 0, 0, _noAddrs(), _noNums(), "", 0, 0));
    }

    function encodeSyncAllocation(uint64 productId, uint256 weightsVersion, bytes32[] memory adapters, uint16[] memory weightBps)
        internal pure returns (bytes memory)
    {
        uint256[] memory nums = new uint256[](weightBps.length);
        for (uint256 i = 0; i < weightBps.length; i++) nums[i] = weightBps[i];
        return abi.encode(CccpPayload(ALLOCATION_SYNC, productId, 0, 0, 0, bytes32(0), bytes32(0), 0, weightsVersion, adapters, nums, "", 0, 0));
    }

    /// @dev bridge = product's spoke-to-spoke bridge type (BRIDGE_*); the spoke derives the product asset from it (cccpAsset
    ///      for CCCP, otherwise the default asset). asset = explicit product asset on that chain (0 = use the rule above);
    ///      a product with an explicit asset must use BRIDGE_NONE (checked by the hub).
    function encodeProductConfig(
        uint64 productId, uint8 trancheCount, uint256 minRequest,
        bytes32[] memory adapters, uint16[] memory weightBps, string[] memory names, string[] memory symbols, uint8 bridge, bytes32 asset
    ) internal pure returns (bytes memory) {
        CccpPayload memory p; // filled field by field; constructing it in one expression hits stack too deep
        p.kind = PRODUCT_CONFIG;
        p.productId = productId;
        p.flag = trancheCount;
        p.aux = minRequest;
        p.amount = bridge;
        p.account = asset;
        p.addrs = adapters;
        p.nums = new uint256[](weightBps.length);
        for (uint256 i = 0; i < weightBps.length; i++) p.nums[i] = weightBps[i];
        p.data = abi.encode(names, symbols);
        return abi.encode(p);
    }

    function encodeProductDeployed(uint64 productId, address[] memory vaults, address[] memory shares, address mcAdapter)
        internal pure returns (bytes memory)
    {
        CccpPayload memory p;
        p.kind = PRODUCT_DEPLOYED;
        p.productId = productId;
        p.flag = uint8(vaults.length);
        p.addrs = new bytes32[](vaults.length * 2 + 1);
        for (uint256 i = 0; i < vaults.length; i++) { p.addrs[i] = _b(vaults[i]); p.addrs[vaults.length + i] = _b(shares[i]); }
        p.addrs[vaults.length * 2] = _b(mcAdapter);
        return abi.encode(p);
    }

    /// @dev Marks a PRODUCT_CONFIG as "chain added to a live product" (chunkIndex = 1, otherwise unused for this kind).
    ///      With the mark, the spoke rejects user deposits until it receives its first COLLECT.
    function markAddedChain(bytes memory m) internal pure returns (bytes memory) {
        CccpPayload memory p = abi.decode(m, (CccpPayload));
        p.chunkIndex = 1;
        return abi.encode(p);
    }

    // Decoders

    function decode(bytes memory m) internal pure returns (CccpPayload memory p) { p = abi.decode(m, (CccpPayload)); }

    function _b(address a) private pure returns (bytes32) { return bytes32(uint256(uint160(a))); }

    function decodeSettleItems(bytes memory data) internal pure returns (SettleItem[] memory deposits, SettleItem[] memory redeems)
    { (deposits, redeems) = abi.decode(data, (SettleItem[], SettleItem[])); }

    function decodeShareNames(bytes memory data) internal pure returns (string[] memory names, string[] memory symbols)
    { (names, symbols) = abi.decode(data, (string[], string[])); }

}
