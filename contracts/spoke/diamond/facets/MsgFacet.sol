// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ChainIndex, Variants, SocketMessage, IFeeSponsor } from "../../../cccp/CCCPTypes.sol";
import { MsgCodec } from "../../../MsgCodec.sol";
import { MultichainAdapter } from "../../../MultichainAdapter.sol";
import { ITrancheVault } from "../../../interfaces/ITrancheVault.sol";
import { IShareToken } from "../../../interfaces/IShareToken.sol";
import { CccpRetryLib } from "../../../libraries/CccpRetryLib.sol";
import { SettleApplyLib } from "../../../libraries/SettleApplyLib.sol";
import { Addr32 } from "../../../libraries/Addr32.sol";
import { IInvestmentsV2 } from "../../../interfaces/IInvestmentsV2.sol";
import { ManagerStorage } from "../ManagerStorage.sol";
import { ManagerBase } from "../ManagerBase.sol";

interface IProductSelf { function configureProductSelf(bytes calldata message, uint256 amount) external; }
/// @dev Per-vault whitelist registry: VaultWhitelistHook, or the vault's InvestorGate when no hook is set (same signature).
interface IWhitelistWriter { function applyWhitelist(address vault, address who, bool grant) external; }

/// @title  MsgFacet
/// @notice Routes incoming hub messages on the spoke (kinds 3, 5, 9, 10, 11, 13, 16) and sends the Response leg.
///         1. COLLECT (3) only records the round and caches prices and the deposit gate, so delivery stays cheap and
///            within relayer gas limits. Valuation and sending the Response happen in the permissionless respond()
///            call. Before COLLECT, respond() reverts with CollectIncomplete. respond also requires that all ROUTE and
///            FINALIZE messages the hub sent to this chain for earlier rounds are applied (the gate in COLLECT data);
///            otherwise already approved payouts would be reported again in payout funds and NAV. A new attempt for
///            the same round discards the previous snapshot.
///         2. Each FINALIZE (5) chunk carries its own payout amount and is applied once, tracked by the chunkIndex bit
///            in finApplied[sid]. A resend (retryFinalize) has identical bytes, so whichever arrives first is applied.
/// @dev Uses the message's productId to select product storage. Only PRODUCT_CONFIG is accepted for products that
///      are not deployed yet; all other kinds require a DEPLOYED product.
contract MsgFacet is ManagerBase {
    using SafeERC20 for IERC20;

    /// @dev Adapter valuations per Response chunk; 20 keeps each chunk well under the 20KB CCCP message limit.
    uint16 internal constant RESPONSE_CHUNK_SIZE = 20;
    uint32 internal constant MAX_CHUNKS = 10; // max chunks per leg accepted by the hub

    error TooManyChunks(uint32 needed);

    // ──────────────────────────────────────────────────────────────
    // CCCP receive entry points (hook delivery and recovery)
    // supportsInterface(ICCCP_Receiver) is registered centrally by the diamond to avoid a selector clash with the
    // loupe. AdminFacet.initialize must add it to ds.supportedInterfaces so the hook's ERC-165 check before delivery passes.
    // ──────────────────────────────────────────────────────────────

    /// @notice CCCP receive entry point; callable only by the hook. Unwraps the Variants payload twice and passes it to _handleMessage.
    function receiveMessage(ChainIndex sourceChain, address sender, address token, uint256 amount, bytes calldata message)
        external payable nonReentrant
    {
        ManagerStorage.Layout storage s = _s();
        if (msg.sender != address(s.hook)) revert NotHook();
        if (token != address(0) && token != address(s.cccpAsset)) revert BadToken(token); // do not mix a different token into feeTank if the route asset changed (token 0 is allowed)
        uint64 srcChainId = s.chainIdOfIndex[ChainIndex.unwrap(sourceChain)];
        // The hook passes the whole abi-encoded Variants as message; our payload is nested in v.message as (declared, inner).
        Variants memory v = abi.decode(message, (Variants));
        (uint256 declared, bytes memory inner) = abi.decode(v.message, (uint256, bytes));
        // Fee compensation: if received < declared, pull the difference from the fee sponsor and treat it as declared.
        // Not fatal if the sponsor is unset or empty.
        uint256 received = amount; // event reports the amount before compensation, so fees can be observed
        if (amount < declared) {
            address sp = _s().feeSponsorHook;
            if (sp != address(0)) { try IFeeSponsor(sp).sponsor(declared - amount) { amount = declared; } catch {} }
        }
        emit CccpReceived(srcChainId, sender, declared, received, inner);
        CccpRetryLib.markHandled(ChainIndex.unwrap(sourceChain), sender, declared, keccak256(inner)); // mark handled so recoverMessage cannot process it again
        _handleMessage(srcChainId, sender, amount, inner);
    }

    /// @notice Recovers a stuck message (cccpAdmin only). The message is verified against the Socket's record, so it
    ///         cannot be forged. Rolled-back sends are resent; failed handling is re-executed.
    ///         Resends are paid only from surplus (refunds, compensation), never from product cash or feeTank.
    ///         Re-execution credits only what was actually received (delivered amount + compensation now received,
    ///         capped at the lower of the declared amount and the CCCP token surplus).
    function recoverMessage(SocketMessage calldata m) external onlyCccpAdmin nonReentrant {
        ManagerStorage.Layout storage s = _s();
        uint256 b0 = s.cccpAsset.balanceOf(address(this));
        (uint8 mode, bytes4 idx, address peer, uint256 amt, bytes memory message,) =
            CccpRetryLib.verifyAndUnwrap(address(s.hook), _s().feeSponsorHook, m);
        uint64 chainId = s.chainIdOfIndex[idx];
        if (mode == 0) {
            uint256 free = _cccpFree();
            if (amt > free) revert NoFloat(amt, free);
            _send(0, chainId, peer, amt, message); // resend a failed send using refunded assets (protocol message)
        } else {
            uint256 got = m.params.amount + s.cccpAsset.balanceOf(address(this)) - b0;
            if (got > amt) got = amt;
            // Cap at surplus. If a different token arrived (delivery failed with BadToken) or the delivered amount was already
            // recovered, there is no surplus; without this cap the books would grow while the tokens came from other products.
            uint256 free = _cccpFree();
            if (got > free) got = free;
            emit CccpReceived(chainId, peer, amt, got, message);
            _handleMessage(chainId, peer, got, message); // delivered but handling failed; re-execute the message only
        }
    }

    // ──────────────────────────────────────────────────────────────
    // message routing (only messages from the hub Orchestrator are accepted)
    // ──────────────────────────────────────────────────────────────

    /// @dev Dispatches by message kind. Called after the entry point has authenticated the hook; `sender` is the
    ///      attested origin. The hub does not send assets: any amount on a non-BRIDGE message is the minimum transfer
    ///      amount and is credited to that product's feeTank.
    function _handleMessage(uint64 sourceChain, address sender, uint256 amount, bytes memory message)
        internal
    {
        ManagerStorage.Layout storage s = _s();
        if (sourceChain != s.hubChainId || sender != s.hubOrchestrator) revert NotHub();

        MsgCodec.CccpPayload memory p = MsgCodec.decode(message);
        uint8 tag = p.kind;
        // handled by ProductFacet (contract size limit) in the same tx; if it fails, the delivery fails
        if (tag == MsgCodec.PRODUCT_CONFIG) { IProductSelf(address(this)).configureProductSelf(message, amount); return; }
        ManagerStorage.Product storage P = _deployed(p.productId);
        if (tag == MsgCodec.BRIDGE) { // product assets sent by another spoke via CCCP through the hub; not feeTank funds
            // the carried token must be the product asset to count as product cash (same check as the sender's _move)
            if (address(s.cccpAsset) != _assetOf(P)) revert BridgeUnsupported(MsgCodec.BRIDGE_CCCP);
            _bridgeIn(p.productId, P, p.flag, p.requestId, p.amount, amount, p.nums.length > 0 ? p.nums[0] : 0);
            emit CccpBridgeReceived(p.productId, uint64(p.aux), p.flag, p.requestId, p.amount, amount);
            return;
        }
        if (amount > 0) {
            _tankIn(p.productId, amount);
            P.hubCarrierIn += amount; // returned in the next RESPONSE so the hub's balance is not drained toward spokes
            emit DustAccrued(p.productId, tag, amount);
        }

        if (tag == MsgCodec.SETTLEMENT_COLLECT)      _recvCollect(P, p);
        else if (tag == MsgCodec.SETTLEMENT_FINALIZE) _recvFinalize(P, p);
        else if (tag == MsgCodec.ROUTE)               _recvRoute(P, p);
        else if (tag == MsgCodec.ALLOCATION_SYNC)     _recvAllocation(P, p);
        else if (tag == MsgCodec.WHITELIST_SYNC)      _recvWhitelist(p);
        else if (tag == MsgCodec.REQUEST_REFUND)      _recvRefund(P, p);
        else revert UnknownTag(tag);
    }

    /// @dev COLLECT (3): records the round, respond conditions, and caches prices and the deposit gate. No valuation or sends.
    ///      requestId = collect attempt number. A higher attempt for the same sid replaces the conditions and respond
    ///      rebuilds the snapshot; older attempts are ignored.
    function _recvCollect(ManagerStorage.Product storage s, MsgCodec.CccpPayload memory p) internal {
        uint256 sid = p.settlementId;
        if (p.chunkIndex != 0 || p.chunkCount != 1) revert ChunkOutOfRange(p.chunkIndex, p.chunkCount);
        uint64 attempt = uint64(uint256(p.requestId));
        ManagerStorage.CollectReq storage c = s.collectReq[sid];
        if (s.collected[sid] && attempt <= c.attempt) return; // ignore redeliveries and late older attempts
        if (s.collected[sid]) emit CollectRestarted(p.productId, sid, attempt);
        s.collected[sid] = true;
        c.attempt = attempt;
        // COLLECT without data = no gate requirements. The hub always includes it; the message is hub-authenticated, so this is not a bypass.
        if (p.data.length > 0) {
            MsgCodec.CollectGate memory g = abi.decode(p.data, (MsgCodec.CollectGate));
            (c.routes, c.finSid, c.finChunks) = (uint64(g.routes), g.finSid, g.finChunks);
        }
        if (sid > s.latestCollectSid) s.latestCollectSid = sid;
        // deposit gate (flag = JR-loss halt, aux = rated deposit cap for this chain); updated in round order like prices, ignoring late older COLLECTs
        if (sid - 1 >= s.priceVersion) {
            (s.gateSet, s.depositsHalted, s.seniorCap) = (true, p.flag != 0, p.aux);
            emit DepositGateSet(p.productId, sid, p.flag != 0, p.aux);
        }
        _cachePrices(s, p.nums, sid - 1);
    }

    /// @dev FINALIZE (5): applies approved requests and moves approved redemption amounts from payoutAvail to payoutReserve.
    ///      No assets are carried; the hub approves redemptions only within payout funds present on this chain.
    function _recvFinalize(ManagerStorage.Product storage s, MsgCodec.CccpPayload memory p) internal {
        uint256 sid = p.settlementId;
        if (p.chunkIndex >= 256) revert ChunkOutOfRange(p.chunkIndex, p.chunkCount);
        uint256 bit = uint256(1) << p.chunkIndex;
        if (s.finApplied[sid] & bit != 0) return; // ignore redeliveries and resends (resends have identical bytes)
        s.finApplied[sid] |= bit;
        _cachePrices(s, p.nums, sid);
        // read the partner tail only when marked FINALIZE_PAYOUT_TAIL; an unmarked tail has a different format. Done before fee minting.
        if (p.flag != 0 && p.addrs.length > p.flag && p.requestId == MsgCodec.FINALIZE_PAYOUT_TAIL) _addPartnerPayouts(p.productId, s, sid, p);
        if (p.addrs.length > 0) _mintFees(p.productId, s, p.addrs, p.aux, p.nums, p.flag);
        (uint256 owedDelta, uint256 depCount, uint256 redCount, bytes32[] memory applied) = SettleApplyLib.applySettle(_s().reqOf, p);
        s.owedAssets += owedDelta;
        // Reserve only (approved total - already reserved), within payoutAvail. This cannot over-reserve even if chunk amounts
        // and applied requests disagree, and any shortfall is filled by a later FINALIZE. Since the hub approves only within
        // reported payout funds, this normally equals owedDelta.
        uint256 gap = s.owedAssets > s.payoutReserve ? s.owedAssets - s.payoutReserve : 0;
        uint256 pay = gap < s.payoutAvail ? gap : s.payoutAvail;
        s.payoutAvail -= pay;
        s.payoutReserve += pay;
        emit SettleApplied(p.productId, sid, depCount, redCount, p.chunkIndex, p.chunkCount, applied);
    }

    /// @dev Partner payouts in chunk 0 on the fee chain: addrs[flag..] = partners, nums[2tc-1..] = this round's payout
    ///      amounts (JR shares). Added to per-partner cumulative totals. The finApplied chunk bit prevents double
    ///      counting on redelivery. PartnerFeeSplitter pays cumulative minus already paid.
    function _addPartnerPayouts(uint64 pid, ManagerStorage.Product storage s, uint256 sid, MsgCodec.CccpPayload memory p) internal {
        uint256 np = p.addrs.length - p.flag;
        uint256 base = 2 * uint256(s.trancheCount) - 1; // tc prices + (tc-1) rated fee amounts
        if (p.nums.length != base + np) revert ChunkOutOfRange(p.chunkIndex, p.chunkCount);
        for (uint256 i = 0; i < np; i++) {
            address w = Addr32.toEvm(p.addrs[p.flag + i]);
            if (p.nums[base + i] == 0) continue;
            if (s.partnerPayoutCum[w] == 0) s.payoutPartners.push(w);
            s.partnerPayoutCum[w] += p.nums[base + i];
        }
        emit PartnerPayoutsApplied(pid, sid, np);
    }

    function _cachePrices(ManagerStorage.Product storage s, uint256[] memory prices, uint256 version) internal {
        if (version < s.priceVersion) return;
        s.priceVersion = version;
        // only the first trancheCount entries; FINALIZE fee chunks append rated-tranche fee amounts after the prices
        for (uint256 i = 0; i < prices.length && i < s.trancheCount; i++) s.lastSharePrice[uint8(i)] = prices[i];
    }

    /// @dev ROUTE (13): takes funds from one bucket on this chain (aux) and sends them per legs [chainId, amount, bucket, ...].
    ///      From hold or payout: takes at most the bucket balance; places it locally if the leg is this chain, otherwise
    ///      sends it with the bridge mode in flag. Legs to the same destination chain are combined into one transfer;
    ///      the payout portion travels in the CCTP hook data or CCCP BRIDGE nums.
    ///      From adapter: only withdrawals to this chain's payout funds. Realized amounts are measured from the balance;
    ///      ASYNC proceeds arrive at the next respond.
    ///      Applied once per sequence number (amount); resends (retryRoute) and duplicates are ignored. Sequence 0 is not deduplicated.
    function _recvRoute(ManagerStorage.Product storage s, MsgCodec.CccpPayload memory p) internal {
        if (p.amount != 0 && !_markRoute(s, p.amount)) { emit RouteDuplicate(p.productId, p.amount); return; }
        s.routesIn++; // respond gate: must match the count the hub sent
        uint8 from = uint8(p.aux);
        uint256[] memory legs = p.nums;
        for (uint256 i = 0; i + 2 < legs.length; i += 3) {
            uint64 chain = uint64(legs[i]);
            uint8 to = uint8(legs[i + 2]);
            if (from == MsgCodec.BUCKET_ADAPTER) {
                if (chain != _s().localChainId || to != MsgCodec.BUCKET_PAYOUT) revert BadRoute(from, to);
                uint256 before = _bal(s);
                MultichainAdapter(s.mcAdapter).withdrawPayout(legs[i + 1], p.requestId);
                _creditPayout(p.productId, s, _bal(s) - before);
                continue;
            }
            uint256 amt = _takeFrom(p.productId, s, from, legs[i + 1]);
            if (amt == 0) continue;
            _cashOut(s, amt);
            if (chain == _s().localChainId) _land(p.productId, s, to, p.requestId, amt);
            else _moveMerged(p, s, i, amt);
        }
    }

    /// @dev Combines leg i (amt already taken) with later legs to the same chain into one transfer. Merged legs have their
    ///      amount set to 0 so the caller's loop skips them.
    function _moveMerged(MsgCodec.CccpPayload memory p, ManagerStorage.Product storage s, uint256 i, uint256 amt) internal {
        uint256[] memory legs = p.nums; // same memory, so cleared legs are visible to the caller's loop
        uint256 total = amt;
        uint256 pay = uint8(legs[i + 2]) == MsgCodec.BUCKET_PAYOUT ? amt : 0;
        for (uint256 j = i + 3; j + 2 < legs.length; j += 3) {
            if (legs[j] != legs[i] || legs[j + 1] == 0) continue;
            uint256 a = _takeFrom(p.productId, s, uint8(p.aux), legs[j + 1]);
            legs[j + 1] = 0;
            if (a == 0) continue;
            _cashOut(s, a);
            total += a;
            if (uint8(legs[j + 2]) == MsgCodec.BUCKET_PAYOUT) pay += a;
        }
        if (pay == total) _move(p.productId, s, uint64(legs[i]), total, MsgCodec.BUCKET_PAYOUT, p.requestId, p.flag, 0);
        else _move(p.productId, s, uint64(legs[i]), total, MsgCodec.BUCKET_ADAPTER, p.requestId, p.flag, pay);
    }

    /// @dev Takes at most the bucket balance (defensive; the hub only orders amounts within reported balances). A short
    ///      bucket is reported with RouteShort (a sign that the books are off).
    function _takeFrom(uint64 pid, ManagerStorage.Product storage s, uint8 from, uint256 want) internal returns (uint256 amt) {
        if (from == MsgCodec.BUCKET_HOLD) { amt = want < s.depositHold ? want : s.depositHold; s.depositHold -= amt; }
        else if (from == MsgCodec.BUCKET_PAYOUT) { amt = want < s.payoutAvail ? want : s.payoutAvail; s.payoutAvail -= amt; }
        else revert BadRoute(from, 0);
        if (amt < want) emit RouteShort(pid, from, want, amt);
    }

    /// @dev ALLOCATION_SYNC (10): syncs this chain's yield adapter allocation (aux = weightsVersion).
    function _recvAllocation(ManagerStorage.Product storage s, MsgCodec.CccpPayload memory p) internal {
        uint16[] memory wbps = new uint16[](p.nums.length);
        for (uint256 i = 0; i < p.nums.length; i++) wbps[i] = uint16(p.nums[i]);
        MultichainAdapter(s.mcAdapter).syncAllocation(p.aux, Addr32.toEvm(p.addrs), wbps);
    }

    /// @dev REQUEST_REFUND (17): a request the hub returned instead of approving it. For a deposit, the cash moves from
    ///      depositHold to refundOwed and leaves the deposit total; both change in this tx, so the hub NAV (chain NAV
    ///      minus unapproved deposits) is right in any report before or after (except when the hold was short: the
    ///      hub NAV then rises by the shortfall, see RefundShort). It is kept apart from the payout funds
    ///      (payoutReserve, owedAssets): mixed in, a redeem claim could take the refund cash first and block
    ///      claimRefund. For a redeem the escrowed shares stay with the Manager. Taken back with
    ///      ClaimFacet.claimRefund. A request already handled is ignored (idempotent).
    ///      Only what the hold actually has is moved (as in _takeFrom and skipRoute): if this message reverted, the hub
    ///      has already dropped the request and a resend (retryRefund) or redelivery would revert the same way, leaving
    ///      the request PENDING on the spoke forever. The hub routes only approved deposits out of the hold, so with
    ///      correct books it is never short; if it is, what is held is returned (outAmt) and RefundShort records the
    ///      rest (the owner makes it good separately).
    ///      A deposit total smaller than the request (it is a running total, so not with correct books) is also clamped
    ///      to zero and reported in RefundShort.
    function _recvRefund(ManagerStorage.Product storage P, MsgCodec.CccpPayload memory p) internal {
        SettleApplyLib.Req storage r = _s().reqOf[p.requestId];
        if (uint64(uint256(p.requestId) >> 192) != p.productId || r.status != SettleApplyLib.PENDING) return;
        uint256 a = r.inAmt;
        (r.status, r.outAmt) = (SettleApplyLib.REFUNDABLE, a);
        if (r.kind == 1) {
            uint256 h = a < P.depositHold ? a : P.depositHold;
            uint256 c = a < P.depositCum ? a : P.depositCum;
            P.depositHold -= h;
            P.depositCum -= c;
            P.refundOwed += h;
            r.outAmt = h;
            if (h < a || c < a) emit RefundShort(p.requestId, p.productId, a - h, a - c);
        }
        emit RequestRefundable(p.requestId, p.productId, r.controller, r.kind, r.outAmt);
    }

    /// @dev WHITELIST_SYNC (9): out-of-order messages are discarded by nonce. Applied through the global hook, or the vault's
    ///      InvestorGate if there is no hook. If neither exists the message is dropped with WhitelistDropped (nonce unchanged).
    ///      Rejects vaults that belong to another product.
    function _recvWhitelist(MsgCodec.CccpPayload memory p) internal {
        ManagerStorage.Layout storage s = _s();
        address vault = Addr32.toEvm(p.vault);
        address who = Addr32.toEvm(p.account);
        ManagerStorage.VaultInfo memory vi = s.vaultInfo[vault];
        if (!vi.registered || vi.productId != p.productId) revert NotVault();
        address h = s.whitelistHook;
        if (h == address(0)) h = ITrancheVault(vault).gate();
        if (p.aux <= s.whitelistNonceOf[vault][who]) {
            emit WhitelistStale(s.localChainId, vault, who, p.aux, s.whitelistNonceOf[vault][who]);
        } else if (h != address(0)) {
            s.whitelistNonceOf[vault][who] = p.aux;
            IWhitelistWriter(h).applyWhitelist(vault, who, p.flag == MsgCodec.ACTION_GRANT);
            emit WhitelistApplied(s.localChainId, vault, who, p.flag == MsgCodec.ACTION_GRANT, p.aux);
        } else {
            emit WhitelistDropped(s.localChainId, vault, who, p.flag == MsgCodec.ACTION_GRANT, p.aux);
        }
    }

    /// @dev Mints fee shares (sent in FINALIZE chunk 0 on the fee chain). For a wallet recipient the Manager holds the shares
    ///      until claimed; for a contract recipient they are sent directly (falling back to holding if the transfer fails,
    ///      so settlement is never blocked).
    ///      Amounts: low 128 bits of `packed` = recipient 0, high 128 bits = recipient 1.
    ///      Recipients are the first `flag` entries of addrs (flag 0 = no partner tail, up to 2); later entries are partners.
    function _mintFees(uint64 pid, ManagerStorage.Product storage P, bytes32[] memory to, uint256 packed, uint256[] memory nums, uint8 flag) internal {
        uint8 tc = P.trancheCount;
        uint256 nr = flag != 0 ? flag : 2;
        _mintFee(pid, P, tc - 1, to, packed, nr);
        // rated tranche t amount = nums[trancheCount + t], appended after the prices (absent if nums.length == trancheCount)
        for (uint8 t = 0; t + 1 < tc && tc + t < nums.length; t++) _mintFee(pid, P, t, to, nums[tc + t], nr);
    }

    function _mintFee(uint64 pid, ManagerStorage.Product storage P, uint8 t, bytes32[] memory to, uint256 packed, uint256 nr) internal {
        if (packed == 0) return;
        address share = ITrancheVault(P.vaultOf[t]).share();
        for (uint256 i = 0; i < to.length && i < nr && i < 2; i++) {
            uint256 n = i == 0 ? uint128(packed) : packed >> 128;
            if (n == 0) continue;
            address r = Addr32.toEvm(to[i]);
            IShareToken(share).mint(address(this), n);
            if (r.code.length != 0 && _pushFee(share, pid, t, r, n)) continue;
            P.feeShares[t][r] += n;
            emit FeeSharesMinted(pid, t, r, n);
        }
    }

    /// @dev Transfers shares to a contract recipient; returns false (shares are held instead) if the transfer fails, e.g.
    ///      due to a share hook. The recipient contract is not called: external code run during FINALIZE could consume
    ///      all gas and block approvals, and the splitter's gas grows with the number of partners.
    ///      Splitting happens separately in PartnerFeeSplitter.distribute() (anyone may call).
    function _pushFee(address share, uint64 pid, uint8 t, address r, uint256 n) internal returns (bool) {
        try IShareToken(share).transfer(r, n) returns (bool ok) { if (!ok) return false; } catch { return false; }
        emit FeeSharesPushed(pid, t, r, n);
        return true;
    }

    // ──────────────────────────────────────────────────────────────
    // Response leg (kind 4), permissionless
    // ──────────────────────────────────────────────────────────────

    /// @notice Sends the Response leg (anyone may call). Once per collect attempt: check gate, poke adapters, value,
    ///         send all chunks, and store only the chunk hashes. Calling again for the same attempt does nothing; if a
    ///         delivery is lost, a keeper uses retryResponse with the CccpSent bytes from the respond tx.
    ///         Gate: all ROUTE messages the hub sent to this chain have arrived and all chunks of the last FINALIZE are applied.
    function respond(uint64 productId, uint256 settlementId) external nonReentrant {
        ManagerStorage.Product storage s = _deployed(productId);
        if (!s.collected[settlementId]) revert CollectIncomplete(settlementId);
        if (settlementId != s.latestCollectSid) revert StaleSettlement(settlementId, s.latestCollectSid);
        ManagerStorage.CollectReq storage c = s.collectReq[settlementId];
        if (s.respHash[settlementId].length != 0 && c.builtAttempt == c.attempt) return; // already sent for this attempt
        if (s.routesIn < c.routes) revert RoutesPending(s.routesIn, c.routes);
        uint256 bits = s.finApplied[c.finSid];
        if (c.finSid != 0 && bits != (uint256(1) << c.finChunks) - 1) revert FinalizePending(c.finSid, bits, c.finChunks);
        delete s.respHash[settlementId]; // on a new attempt, replace the previous attempt's hashes
        c.builtAttempt = c.attempt;
        (uint256 nav, bytes[] memory chunks) = _buildResponse(productId, s, settlementId, c.attempt);
        emit NavReported(productId, settlementId, nav, uint32(chunks.length));
        for (uint256 k = 0; k < chunks.length; k++) {
            s.respHash[settlementId].push(keccak256(chunks[k]));
            _toHub(productId, chunks[k], _carrierBack(productId, s));
        }
    }

    /// @notice Resends one Response chunk (keeper). Must be the exact bytes respond sent (hash checked; no re-splitting).
    ///         Only for the latest collect round and attempt. message = raw bytes from the respond tx's CccpSent event.
    function retryResponse(uint64 productId, uint256 settlementId, uint32 chunkIndex, bytes calldata message) external onlyKeeper nonReentrant {
        ManagerStorage.Product storage s = _deployed(productId);
        if (settlementId != s.latestCollectSid) revert StaleSettlement(settlementId, s.latestCollectSid);
        ManagerStorage.CollectReq storage c = s.collectReq[settlementId];
        uint256 cc = c.builtAttempt == c.attempt ? s.respHash[settlementId].length : 0; // for a new attempt, respond rebuilds the chunks
        if (cc == 0 || chunkIndex >= cc) revert ChunkOutOfRange(chunkIndex, uint32(cc));
        if (keccak256(message) != s.respHash[settlementId][chunkIndex]) revert ResponseMismatch(chunkIndex);
        _toHub(productId, message, 0);
    }

    /// @dev Returns minimum transfer amounts received with hub messages to the hub in the RESPONSE. Hub-only messages
    ///      (FINALIZE, ROUTE, WHITELIST, etc.) each move hub funds to the spoke; this keeps the hub side from running out.
    ///      If the amount is at most the minimum transfer, returns 0 (the normal minimum is paid from feeTank).
    function _carrierBack(uint64 pid, ManagerStorage.Product storage s) internal returns (uint256 back) {
        // Amounts this spoke already sent to the hub (carrierOut) are already in the hub's balance, so keep that much here
        // and the spoke feeTank does not drain in one direction only.
        uint256 keep = s.carrierOut < s.hubCarrierIn ? s.carrierOut : s.hubCarrierIn;
        uint256 due = s.hubCarrierIn - keep;
        back = due < s.feeTank ? due : s.feeTank;
        if (back <= _s().routeOf[_s().hubChainId].minAmount) return 0;
        s.hubCarrierIn = 0;
        s.carrierOut -= keep;
        s.feeTank -= back;
        _s().feeTankTotal -= back;
        emit FeeTankCharged(pid, back);
    }

    /// @dev Values adapters, fixes NAV and encodes the chunks. No assets are sent; payout funds and transfer totals are only reported.
    function _buildResponse(uint64 pid, ManagerStorage.Product storage s, uint256 sid, uint64 attempt)
        internal returns (uint256 nav, bytes[] memory chunks)
    {
        MultichainAdapter mc = MultichainAdapter(s.mcAdapter);
        mc.pokeAdapters();
        IInvestmentsV2.AdapterValuation[] memory vals = mc.adapterValuations();
        uint256 n = vals.length;
        uint32 cc = n == 0 ? 1 : uint32((n + RESPONSE_CHUNK_SIZE - 1) / RESPONSE_CHUNK_SIZE);
        if (cc > MAX_CHUNKS) revert TooManyChunks(cc);

        uint256 before = _bal(s);
        mc.receiveReady(sid); // ready ASYNC withdrawals go to this chain's payout funds (also retries withdrawals that could not start; once per round)
        _creditPayout(pid, s, _bal(s) - before);

        nav = mc.chainNav() + s.poolCash;
        uint256 owed = s.owedAssets + s.refundOwed; // approved redeems + refunded deposits: both are in poolCash but do not belong to the product
        nav = nav > owed ? nav - owed : 0;
        MsgCodec.NavReport memory rep = MsgCodec.NavReport(nav, s.payoutAvail, s.moveOutCum, s.moveInCum, s.depositCum, mc.freeAssets(), new bytes32[](0), new uint256[](0));
        _partnerReport(pid, sid, rep);
        chunks = new bytes[](cc);
        for (uint32 k = 0; k < cc; k++) chunks[k] = MsgCodec.encodeNavResponse(pid, sid, attempt, rep, _sliceVals(vals, k), k, cc);
    }

    /// @dev Partner volumes (PartnerShareToken supply per partner and tranche) from ManagerViewFacet.partnerVolumes on this
    ///      diamond. If the call fails, reports empty arrays and emits PartnerReportSkipped. Empty on adapter-only chains
    ///      (no tranches) or with no registered tokens.
    function _partnerReport(uint64 pid, uint256 sid, MsgCodec.NavReport memory rep) internal {
        (bool ok, bytes memory ret) = address(this).staticcall(abi.encodeWithSignature("partnerVolumes(uint64)", pid));
        if (ok) (rep.partners, rep.partnerVolume) = abi.decode(ret, (bytes32[], uint256[]));
        else emit PartnerReportSkipped(pid, sid); // this chain's partner volume is reported as 0
    }

    function _sliceVals(IInvestmentsV2.AdapterValuation[] memory vals, uint32 k) internal pure returns (IInvestmentsV2.AdapterValuation[] memory slice) {
        uint256 start = uint256(k) * RESPONSE_CHUNK_SIZE;
        uint256 endU = start + RESPONSE_CHUNK_SIZE;
        uint256 end = endU > vals.length ? vals.length : endU;
        slice = new IInvestmentsV2.AdapterValuation[](end - start);
        for (uint256 i = start; i < end; i++) slice[i - start] = vals[i];
    }

}
