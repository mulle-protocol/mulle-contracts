// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  PackedCodec - converts between gateway packed bytes and the ABI `Payload`
/// @notice Kinds and field meanings match `MsgCodec.CccpPayload` (ROUTE 13, buckets, FINALIZE fees, COLLECT gate).
///         BRIDGE (16) carries assets and has no packed form (non-EVM spokes move assets via CCTP only).
///         Format: 55-byte header + fixed packed body per kind.
///         `MessageGateway` converts at both ends with this library, so the Orchestrator and off-chain indexers see only ABI.
///         Rules: integers are big-endian, arrays are `u8 count` + items, strings are `u8 length` + UTF-8. Decoding is
///         strict: bad version or kind, array limits exceeded, flag/body mismatch, or trailing bytes after the body all
///         revert. Encoding reverts with `Overflow` if an ABI value exceeds its packed width.
///         Non-EVM spokes implement the same format.
library PackedCodec {
    // Kinds (same values as MsgCodec; 6, 7, 8, 12, 14 are retired; 16 BRIDGE carries assets and has no packed form)
    uint8 internal constant DEPOSIT_REQUEST     = 1;
    uint8 internal constant REDEEM_REQUEST      = 2;
    uint8 internal constant SETTLEMENT_COLLECT  = 3;
    uint8 internal constant SETTLEMENT_RESPONSE = 4;
    uint8 internal constant SETTLEMENT_FINALIZE = 5;
    uint8 internal constant WHITELIST_SYNC      = 9;
    uint8 internal constant ALLOCATION_SYNC     = 10;
    uint8 internal constant PRODUCT_CONFIG      = 11;
    uint8 internal constant ROUTE               = 13;
    uint8 internal constant PRODUCT_DEPLOYED    = 15;
    uint8 internal constant REQUEST_REFUND      = 17; // Hub->Spoke: requestId = the request to return, no body

    uint8 internal constant CODEC_VERSION = 1;
    uint256 internal constant HEADER_LEN = 1 + 1 + 8 + 32 + 8 + 1 + 2 + 2; // 55

    // Limits (must match the non-EVM implementation)
    uint256 internal constant MAX_TRANCHES = 10;
    uint256 internal constant MAX_ADAPTERS = 8;
    uint256 internal constant MAX_VALUATIONS_PER_CHUNK = 20;
    uint256 internal constant MAX_POSITIONS = 16;
    uint256 internal constant MAX_SETTLE_ITEMS = 64;
    /// @dev FINALIZE fee recipients: the hub packs up to two into one `aux` word (units0 | units1 << 128).
    uint256 internal constant MAX_FEE_RECIPIENTS = 2;
    uint256 internal constant MAX_LEGS = 16;
    uint256 internal constant MAX_STR = 64;

    error Truncated();
    error Trailing();
    error BadVersion(uint8 got);
    error UnknownKind(uint8 kind);
    error TooLong();
    error BadBool();
    error FlagMismatch();
    error BadChunk();
    /// @dev An ABI value exceeds its packed field width (u8/u16/u32/u64/u128).
    error Overflow();
    /// @dev `nums`/`addrs`/`data` do not match the kind's shape (e.g. RESPONSE nums length is neither 0 nor 4).
    error BadShape();

    // ABI structs (same as MsgCodec)

    /// @notice Same as MsgCodec `CccpPayload`. Per-kind field meanings are documented on each kind's encoder.
    struct Payload {
        uint8     kind;
        uint64    productId;
        bytes32   requestId;
        uint256   settlementId;
        uint8     flag;
        bytes32   account;
        bytes32   vault;
        uint256   amount;
        uint256   aux;
        bytes32[] addrs;
        uint256[] nums;
        bytes     data;
        uint32    chunkIndex;
        uint32    chunkCount;
    }

    /// @dev FINALIZE item: deposit = shares, redeem = assets.
    struct SettleItem { bytes32 requestId; bytes32 investor; uint256 amount; }

    /// @dev COLLECT `data` (`MsgCodec.CollectGate`): number of ROUTEs sent to this chain, last FINALIZE round and its chunk count.
    struct CollectGate { uint256 routes; uint256 finSid; uint32 finChunks; }

    struct AssetPosition {
        bytes32 asset;
        uint256 amount;
        uint256 priceUsd; // 1e18
        uint256 usdValue; // base asset units
        bool    counted;
    }

    struct AdapterValuation {
        uint64  chainId;
        bytes32 adapter;
        uint256 epochId;
        uint64  valuationCutoff;
        uint256 principal;
        AssetPosition[] positions;
    }

    // ABI `data` field helpers (public so hub code can reuse them)

    /// @dev kind 11 `data` = abi.encode(names, symbols) (`MsgCodec.decodeShareNames`).
    function decodeProductConfigData(bytes memory data) internal pure returns (string[] memory names, string[] memory symbols) {
        (names, symbols) = abi.decode(data, (string[], string[]));
    }

    /// @dev kind 3 `data` = abi.encode(CollectGate).
    function decodeCollectGate(bytes memory data) internal pure returns (CollectGate memory g) { g = abi.decode(data, (CollectGate)); }

    function decodeValuations(bytes memory data) internal pure returns (AdapterValuation[] memory vals) {
        if (data.length == 0) return vals;
        vals = abi.decode(data, (AdapterValuation[]));
    }

    function decodeSettleItems(bytes memory data) internal pure returns (SettleItem[] memory deposits, SettleItem[] memory redeems) {
        if (data.length == 0) return (deposits, redeems);
        (deposits, redeems) = abi.decode(data, (SettleItem[], SettleItem[]));
    }

    // encode: ABI -> packed

    function encode(Payload memory p) internal pure returns (bytes memory out) {
        return encode(p, 0);
    }

    /// @param trancheCount the product's tranche count (`Valuation.trancheCount`). Only a FINALIZE fee chunk
    ///        (`addrs` non-empty) needs it: the hub appends rated-tranche fee mints to `nums` after the prices
    ///        (`FinalizeFacet._sendChunk`), and only the tranche count tells them apart. 0 = no tail.
    function encode(Payload memory p, uint256 trancheCount) internal pure returns (bytes memory out) {
        _validateChunk(p.kind, p.chunkIndex, p.chunkCount);
        out = bytes.concat(
            bytes1(CODEC_VERSION), bytes1(p.kind), bytes8(p.productId), p.requestId,
            bytes8(_u64(p.settlementId)), bytes1(p.flag), bytes2(_u16(p.chunkIndex)), bytes2(_u16(p.chunkCount))
        );
        uint8 k = p.kind;
        if (k == DEPOSIT_REQUEST || k == REDEEM_REQUEST) {
            // 1: amount = assets; 2: amount = shares
            out = bytes.concat(out, p.account, p.vault, bytes8(_u64(p.amount)));
        } else if (k == SETTLEMENT_COLLECT) {
            out = bytes.concat(out, _encCollect(p));
        } else if (k == SETTLEMENT_RESPONSE) {
            out = bytes.concat(out, _encResponse(p));
        } else if (k == SETTLEMENT_FINALIZE) {
            out = bytes.concat(out, _encFinalize(p, trancheCount));
        } else if (k == WHITELIST_SYNC) {
            out = bytes.concat(out, p.account, p.vault, bytes8(_u64(p.aux))); // flag = action, aux = nonce
        } else if (k == ALLOCATION_SYNC) {
            out = bytes.concat(out, bytes8(_u64(p.aux)), _encAdapters(p.addrs, p.nums)); // aux = weightsVersion
        } else if (k == PRODUCT_CONFIG) {
            out = bytes.concat(out, _encProductConfig(p));
        } else if (k == ROUTE) {
            // aux = slot to draw from, amount = per-chain ROUTE sequence (lets the spoke drop duplicates), nums = [chainId, amount, slot, ...]
            out = bytes.concat(out, bytes1(_u8(p.aux)), bytes8(_u64(p.amount)), _encLegs(p.nums));
        } else if (k == PRODUCT_DEPLOYED) {
            out = bytes.concat(out, _encProductDeployed(p));
        } else if (k == REQUEST_REFUND) {
            // header only (requestId)
        } else {
            revert UnknownKind(k);
        }
    }

    /// @dev kind 3: flag = loss halt, aux = rated deposit cap, nums = lastPrices (tranche order), data = abi.encode(CollectGate),
    ///      requestId = collect attempt number. Always one chunk. The cap saturates at u64: the hub sends "no cap" as
    ///      type(uint256).max (one tranche, zero buffer), and deposit amounts on the packed side are u64, so the u64 max
    ///      means "no cap". Other fields stay strict (Overflow).
    function _encCollect(Payload memory p) private pure returns (bytes memory out) {
        CollectGate memory g = decodeCollectGate(p.data);
        out = bytes.concat(
            bytes8(_sat64(p.aux)), _encU128List(p.nums, MAX_TRANCHES),
            bytes8(_u64(g.routes)), bytes8(_u64(g.finSid)), bytes4(g.finChunks)
        );
    }

    /// @dev kind 4: amount = chainNav, aux = payoutAvail, nums = [cumulative moved out, cumulative moved in, cumulative
    ///      deposits, adapter withdrawable amount] (last chunk only, exactly 4; otherwise empty with amount and aux 0),
    ///      data = abi.encode(AdapterValuation[]), requestId = collect attempt being answered.
    function _encResponse(Payload memory p) private pure returns (bytes memory out) {
        uint256[4] memory cum;
        if (p.nums.length == 4) {
            (cum[0], cum[1], cum[2], cum[3]) = (p.nums[0], p.nums[1], p.nums[2], p.nums[3]);
        } else if (p.nums.length != 0) {
            revert BadShape();
        }
        out = bytes.concat(
            bytes8(_u64(p.amount)), bytes8(_u64(p.aux)),
            bytes8(_u64(cum[0])), bytes8(_u64(cum[1])), bytes8(_u64(cum[2])), bytes8(_u64(cum[3]))
        );
        AdapterValuation[] memory vals = decodeValuations(p.data);
        out = bytes.concat(out, _count(vals.length, MAX_VALUATIONS_PER_CHUNK));
        for (uint256 i = 0; i < vals.length; i++) out = bytes.concat(out, _encValuation(vals[i]));
    }

    function _encValuation(AdapterValuation memory v) private pure returns (bytes memory out) {
        out = bytes.concat(
            bytes8(v.chainId), v.adapter, bytes8(_u64(v.epochId)), bytes8(v.valuationCutoff), bytes8(_u64(v.principal)),
            _count(v.positions.length, MAX_POSITIONS)
        );
        for (uint256 j = 0; j < v.positions.length; j++) {
            AssetPosition memory a = v.positions[j];
            out = bytes.concat(out, a.asset, bytes8(_u64(a.amount)), bytes16(_u128(a.priceUsd)), bytes8(_u64(a.usdValue)), bytes1(a.counted ? 1 : 0));
        }
    }

    /// @dev kind 5: amount = total payout in this chunk, nums = sharePrices (followed by per-rated-tranche fee mints in a
    ///      fee chunk), data = abi.encode(deposits, redeems), addrs = fee recipients (<= 2, fee chain chunk 0 only),
    ///      aux = JR recipient0 units | recipient1 units << 128. The hub appends rated-tranche fee mints after the prices
    ///      in tranche order (value = recipient0 | recipient1 << 128). Packed form keeps them as a separate `rated` list,
    ///      split using the tranche count tc (either no mint entries or tc - 1).
    function _encFinalize(Payload memory p, uint256 tc) private pure returns (bytes memory out) {
        (SettleItem[] memory deps, SettleItem[] memory reds) = decodeSettleItems(p.data);
        if (deps.length + reds.length > MAX_SETTLE_ITEMS) revert TooLong();
        uint256 np = p.nums.length;
        // A fee chunk's nums is [per-tranche prices..., per-rated-tranche fee mints...]; only the tranche count (tc) marks the boundary.
        // Encoding without tc (0) would serialize the mints as prices and the receiver would misread the tranche count, so it is rejected.
        if (p.addrs.length > 0 && tc == 0 && np > 0) revert BadShape();
        if (p.addrs.length > 0 && tc > 0) {
            if (np != tc && np != 2 * tc - 1) revert BadShape();
            np = tc;
        }
        uint256[] memory prices = new uint256[](np);
        for (uint256 i = 0; i < np; i++) prices[i] = p.nums[i];
        out = bytes.concat(
            bytes8(_u64(p.amount)), _encU128List(prices, MAX_TRANCHES), _encItems(deps), _encItems(reds),
            _encFees(p.addrs, p.aux), _encRated(p.nums, np, p.addrs.length)
        );
    }

    /// @dev Rated-tranche fee mints nums[from..]: per tranche (recipient0 units u64, recipient1 units u64).
    function _encRated(uint256[] memory nums, uint256 from, uint256 recipients) private pure returns (bytes memory out) {
        uint256 n = nums.length - from;
        out = bytes.concat(_count(n, MAX_TRANCHES - 1));
        for (uint256 i = 0; i < n; i++) {
            uint256 v = nums[from + i];
            if (recipients < 2 && (v >> 128) != 0) revert BadShape();
            out = bytes.concat(out, bytes8(_u64(uint128(v))), bytes8(_u64(v >> 128)));
        }
    }

    function _encItems(SettleItem[] memory items) private pure returns (bytes memory out) {
        out = bytes.concat(_count(items.length, MAX_SETTLE_ITEMS));
        for (uint256 i = 0; i < items.length; i++) out = bytes.concat(out, items[i].requestId, items[i].investor, bytes8(_u64(items[i].amount)));
    }

    function _encFees(bytes32[] memory to, uint256 packed) private pure returns (bytes memory out) {
        out = bytes.concat(_count(to.length, MAX_FEE_RECIPIENTS));
        if (to.length == 0) {
            if (packed != 0) revert BadShape();
            return out;
        }
        if (to.length == 1 && (packed >> 128) != 0) revert BadShape();
        for (uint256 i = 0; i < to.length; i++) {
            uint256 n = i == 0 ? uint128(packed) : packed >> 128;
            out = bytes.concat(out, to[i], bytes8(_u64(n)));
        }
    }

    /// @dev kind 11: flag = tranche count (0 = adapter-only chain), aux = minRequest, addrs/nums = adapters/weightBps,
    ///      data = abi.encode(names, symbols).
    function _encProductConfig(Payload memory p) private pure returns (bytes memory out) {
        (string[] memory names, string[] memory symbols) = decodeProductConfigData(p.data);
        if (names.length != symbols.length || names.length != p.flag) revert FlagMismatch();
        if (names.length > MAX_TRANCHES) revert TooLong();
        // amount = product bridge type (BRIDGE_*); the spoke derives the product asset from it
        out = bytes.concat(bytes8(_u64(p.aux)), bytes1(_u8(p.amount)), _encAdapters(p.addrs, p.nums));
        for (uint256 i = 0; i < names.length; i++) out = bytes.concat(out, _encStr(names[i]), _encStr(symbols[i]));
    }

    /// @dev kind 15: flag = tranche count, addrs = vaults | shares | mc.
    function _encProductDeployed(Payload memory p) private pure returns (bytes memory out) {
        uint256 n = p.flag;
        if (p.addrs.length != 2 * n + 1) revert FlagMismatch();
        if (n > MAX_TRANCHES) revert TooLong();
        out = bytes.concat(_count(n, MAX_TRANCHES));
        for (uint256 i = 0; i < n; i++) out = bytes.concat(out, p.addrs[i]);
        out = bytes.concat(out, _count(n, MAX_TRANCHES));
        for (uint256 i = 0; i < n; i++) out = bytes.concat(out, p.addrs[n + i]);
        out = bytes.concat(out, p.addrs[2 * n]);
    }

    function _encAdapters(bytes32[] memory addrs, uint256[] memory nums) private pure returns (bytes memory out) {
        if (addrs.length != nums.length) revert BadShape();
        out = bytes.concat(_count(addrs.length, MAX_ADAPTERS));
        for (uint256 i = 0; i < addrs.length; i++) out = bytes.concat(out, addrs[i], bytes2(_u16(nums[i])));
    }

    /// @dev ROUTE legs: nums = [chainId, amount, slot to deposit into] x n.
    function _encLegs(uint256[] memory nums) private pure returns (bytes memory out) {
        if (nums.length % 3 != 0) revert BadShape();
        uint256 n = nums.length / 3;
        out = bytes.concat(_count(n, MAX_LEGS));
        for (uint256 i = 0; i < n; i++) {
            out = bytes.concat(out, bytes8(_u64(nums[3 * i])), bytes8(_u64(nums[3 * i + 1])), bytes1(_u8(nums[3 * i + 2])));
        }
    }

    function _encU128List(uint256[] memory xs, uint256 max) private pure returns (bytes memory out) {
        out = bytes.concat(_count(xs.length, max));
        for (uint256 i = 0; i < xs.length; i++) out = bytes.concat(out, bytes16(_u128(xs[i])));
    }

    function _encStr(string memory s) private pure returns (bytes memory) {
        bytes memory b = bytes(s);
        return bytes.concat(_count(b.length, MAX_STR), b);
    }

    function _count(uint256 n, uint256 max) private pure returns (bytes1) {
        if (n > max) revert TooLong();
        return bytes1(uint8(n));
    }

    function _u8(uint256 x) private pure returns (uint8) { if (x > type(uint8).max) revert Overflow(); return uint8(x); }
    function _u16(uint256 x) private pure returns (uint16) { if (x > type(uint16).max) revert Overflow(); return uint16(x); }
    function _u64(uint256 x) private pure returns (uint64) { if (x > type(uint64).max) revert Overflow(); return uint64(x); }
    /// @dev For cap values only (COLLECT rated deposit cap): saturates at u64 max. Not used for amounts, where truncation would be a silent error.
    function _sat64(uint256 x) private pure returns (uint64) { return x > type(uint64).max ? type(uint64).max : uint64(x); }
    function _u128(uint256 x) private pure returns (uint128) { if (x > type(uint128).max) revert Overflow(); return uint128(x); }

    function _validateChunk(uint8 kind, uint32 index, uint32 count) private pure {
        if (kind == SETTLEMENT_COLLECT || kind == SETTLEMENT_RESPONSE || kind == SETTLEMENT_FINALIZE) {
            if (count == 0 || index >= count) revert BadChunk();
        } else if (index != 0 || count != 0) {
            revert BadChunk();
        }
    }

    // decode: packed -> ABI

    struct Cur { bytes buf; uint256 pos; uint256 prices; }

    /// @notice Reads only the header (for dispatching on kind/productId). Does not validate the rest.
    function peek(bytes memory packed) internal pure returns (uint8 kind, uint64 productId) {
        if (packed.length < HEADER_LEN) revert Truncated();
        if (uint8(packed[0]) != CODEC_VERSION) revert BadVersion(uint8(packed[0]));
        kind = uint8(packed[1]);
        productId = uint64(_uintAt(packed, 2, 8));
    }

    function decode(bytes memory packed) internal pure returns (Payload memory p) {
        (p, ) = decodeWithPriceCount(packed);
    }

    /// @dev `decode` plus the FINALIZE price count (= tranche count when a rated tail is present), which
    ///      `encode(p, trancheCount)` needs to rebuild the same bytes. 0 for other kinds.
    function decodeWithPriceCount(bytes memory packed) internal pure returns (Payload memory p, uint256 prices) {
        Cur memory c = Cur(packed, 0, 0);
        uint8 ver = _rd8(c);
        if (ver != CODEC_VERSION) revert BadVersion(ver);
        p.kind = _rd8(c);
        p.productId = uint64(_uN(c, 8));
        p.requestId = _b32(c);
        p.settlementId = _uN(c, 8);
        p.flag = _rd8(c);
        p.chunkIndex = uint32(_uN(c, 2));
        p.chunkCount = uint32(_uN(c, 2));
        _validateChunk(p.kind, p.chunkIndex, p.chunkCount);
        _decodeBody(c, p);
        if (c.pos != c.buf.length) revert Trailing();
        prices = c.prices;
    }

    function _decodeBody(Cur memory c, Payload memory p) private pure {
        uint8 k = p.kind;
        if (k == DEPOSIT_REQUEST || k == REDEEM_REQUEST || k == WHITELIST_SYNC) {
            p.account = _b32(c);
            p.vault = _b32(c);
            if (k == WHITELIST_SYNC) p.aux = _uN(c, 8);
            else p.amount = _uN(c, 8);
        } else if (k == SETTLEMENT_COLLECT) {
            p.aux = _uN(c, 8);
            p.nums = _decU128List(c, MAX_TRANCHES);
            CollectGate memory g;
            g.routes = _uN(c, 8);
            g.finSid = _uN(c, 8);
            g.finChunks = uint32(_uN(c, 4));
            p.data = abi.encode(g);
        } else if (k == SETTLEMENT_RESPONSE) {
            _decResponse(c, p);
        } else if (k == SETTLEMENT_FINALIZE) {
            _decFinalize(c, p);
        } else if (k == ALLOCATION_SYNC) {
            p.aux = _uN(c, 8);
            (p.addrs, p.nums) = _decAdapters(c);
        } else if (k == PRODUCT_CONFIG) {
            _decProductConfig(c, p);
        } else if (k == ROUTE) {
            p.aux = _rd8(c);
            p.amount = _uN(c, 8);
            uint256 n = _cnt(c, MAX_LEGS);
            p.nums = new uint256[](3 * n);
            for (uint256 i = 0; i < n; i++) {
                p.nums[3 * i] = _uN(c, 8);
                p.nums[3 * i + 1] = _uN(c, 8);
                p.nums[3 * i + 2] = _rd8(c);
            }
        } else if (k == PRODUCT_DEPLOYED) {
            _decProductDeployed(c, p);
        } else if (k == REQUEST_REFUND) {
            // header only (requestId)
        } else {
            revert UnknownKind(k);
        }
    }

    function _decResponse(Cur memory c, Payload memory p) private pure {
        p.amount = _uN(c, 8);
        p.aux = _uN(c, 8);
        uint256[4] memory cum;
        for (uint256 i = 0; i < 4; i++) cum[i] = _uN(c, 8);
        if (p.chunkIndex + 1 == p.chunkCount) {
            p.nums = new uint256[](4);
            (p.nums[0], p.nums[1], p.nums[2], p.nums[3]) = (cum[0], cum[1], cum[2], cum[3]);
        } else if (p.amount != 0 || p.aux != 0 || cum[0] != 0 || cum[1] != 0 || cum[2] != 0 || cum[3] != 0) {
            revert BadShape(); // final values are carried only in the last chunk
        }
        uint256 n = _cnt(c, MAX_VALUATIONS_PER_CHUNK);
        AdapterValuation[] memory vals = new AdapterValuation[](n);
        for (uint256 i = 0; i < n; i++) vals[i] = _decValuation(c);
        p.data = abi.encode(vals);
    }

    function _decValuation(Cur memory c) private pure returns (AdapterValuation memory v) {
        v.chainId = uint64(_uN(c, 8));
        v.adapter = _b32(c);
        v.epochId = _uN(c, 8);
        v.valuationCutoff = uint64(_uN(c, 8));
        v.principal = _uN(c, 8);
        uint256 n = _cnt(c, MAX_POSITIONS);
        v.positions = new AssetPosition[](n);
        for (uint256 j = 0; j < n; j++) {
            AssetPosition memory a = v.positions[j];
            a.asset = _b32(c);
            a.amount = _uN(c, 8);
            a.priceUsd = _uN(c, 16);
            a.usdValue = _uN(c, 8);
            a.counted = _bool(c);
        }
    }

    function _decFinalize(Cur memory c, Payload memory p) private pure {
        p.amount = _uN(c, 8);
        p.nums = _decU128List(c, MAX_TRANCHES);
        SettleItem[] memory deps = _decItems(c, MAX_SETTLE_ITEMS);
        SettleItem[] memory reds = _decItems(c, MAX_SETTLE_ITEMS - deps.length);
        p.data = abi.encode(deps, reds);
        uint256 nf = _cnt(c, MAX_FEE_RECIPIENTS);
        p.addrs = new bytes32[](nf);
        for (uint256 i = 0; i < nf; i++) {
            p.addrs[i] = _b32(c);
            uint256 units = _uN(c, 8);
            p.aux |= i == 0 ? units : units << 128;
        }
        // Rated-tranche fee mints: appended to nums after the prices, matching the ABI shape (none or tranche count - 1; requires recipients)
        uint256 np = p.nums.length;
        c.prices = np;
        uint256 nr = _cnt(c, MAX_TRANCHES - 1);
        if (nr == 0) return;
        if (nf == 0 || nr + 1 != np) revert BadShape();
        uint256[] memory nums = new uint256[](np + nr);
        for (uint256 i = 0; i < np; i++) nums[i] = p.nums[i];
        for (uint256 i = 0; i < nr; i++) {
            uint256 u0 = _uN(c, 8);
            uint256 u1 = _uN(c, 8);
            if (u1 != 0 && nf < 2) revert BadShape();
            nums[np + i] = u0 | (u1 << 128);
        }
        p.nums = nums;
    }

    function _decItems(Cur memory c, uint256 max) private pure returns (SettleItem[] memory items) {
        uint256 n = _cnt(c, max);
        items = new SettleItem[](n);
        for (uint256 i = 0; i < n; i++) { items[i].requestId = _b32(c); items[i].investor = _b32(c); items[i].amount = _uN(c, 8); }
    }

    function _decProductConfig(Cur memory c, Payload memory p) private pure {
        p.aux = _uN(c, 8); // minRequest
        p.amount = _rd8(c); // bridge
        (p.addrs, p.nums) = _decAdapters(c);
        uint256 n = p.flag;
        if (n > MAX_TRANCHES) revert TooLong();
        string[] memory names = new string[](n);
        string[] memory symbols = new string[](n);
        for (uint256 i = 0; i < n; i++) { names[i] = _str(c); symbols[i] = _str(c); }
        p.data = abi.encode(names, symbols);
    }

    function _decProductDeployed(Cur memory c, Payload memory p) private pure {
        uint256 nv = _cnt(c, MAX_TRANCHES);
        bytes32[] memory vaults = new bytes32[](nv);
        for (uint256 i = 0; i < nv; i++) vaults[i] = _b32(c);
        uint256 ns = _cnt(c, MAX_TRANCHES);
        if (ns != nv || nv != p.flag) revert FlagMismatch();
        p.addrs = new bytes32[](2 * nv + 1);
        for (uint256 i = 0; i < nv; i++) p.addrs[i] = vaults[i];
        for (uint256 i = 0; i < nv; i++) p.addrs[nv + i] = _b32(c);
        p.addrs[2 * nv] = _b32(c);
    }

    function _decAdapters(Cur memory c) private pure returns (bytes32[] memory addrs, uint256[] memory nums) {
        uint256 n = _cnt(c, MAX_ADAPTERS);
        addrs = new bytes32[](n);
        nums = new uint256[](n);
        for (uint256 i = 0; i < n; i++) { addrs[i] = _b32(c); nums[i] = _uN(c, 2); }
    }

    function _decU128List(Cur memory c, uint256 max) private pure returns (uint256[] memory xs) {
        uint256 n = _cnt(c, max);
        xs = new uint256[](n);
        for (uint256 i = 0; i < n; i++) xs[i] = _uN(c, 16);
    }

    // Cursor primitives

    function _take(Cur memory c, uint256 n) private pure returns (uint256 start) {
        if (c.buf.length - c.pos < n) revert Truncated();
        start = c.pos;
        c.pos += n;
    }

    function _rd8(Cur memory c) private pure returns (uint8) { return uint8(c.buf[_take(c, 1)]); }

    function _bool(Cur memory c) private pure returns (bool) {
        uint8 b = _rd8(c);
        if (b > 1) revert BadBool();
        return b == 1;
    }

    /// @dev Big-endian n-byte integer (n <= 32).
    function _uN(Cur memory c, uint256 n) private pure returns (uint256 v) {
        uint256 s = _take(c, n);
        v = _uintAt(c.buf, s, n);
    }

    function _uintAt(bytes memory buf, uint256 pos, uint256 n) private pure returns (uint256 v) {
        assembly ("memory-safe") { v := shr(sub(256, mul(n, 8)), mload(add(add(buf, 32), pos))) }
    }

    function _b32(Cur memory c) private pure returns (bytes32 v) {
        uint256 s = _take(c, 32);
        bytes memory buf = c.buf;
        assembly ("memory-safe") { v := mload(add(add(buf, 32), s)) }
    }

    function _cnt(Cur memory c, uint256 max) private pure returns (uint256 n) {
        n = _rd8(c);
        if (n > max) revert TooLong();
    }

    /// @dev `u8 length` + bytes. UTF-8 validity is not checked here (the hub produces these strings).
    function _str(Cur memory c) private pure returns (string memory s) {
        uint256 n = _cnt(c, MAX_STR);
        uint256 st = _take(c, n);
        bytes memory out = new bytes(n);
        for (uint256 i = 0; i < n; i++) out[i] = c.buf[st + i];
        s = string(out);
    }
}
