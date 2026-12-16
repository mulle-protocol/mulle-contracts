// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IAdapter, SettleMode } from "./interfaces/IAdapter.sol";
import { MsgCodec } from "./MsgCodec.sol";
import { IInvestmentsV2 } from "./interfaces/IInvestmentsV2.sol";
import { Addr32 } from "./libraries/Addr32.sol";

/// @notice Optional extension for multi-asset (basket) adapters. If implemented, settlement records contain the actual
///         per-asset positions; otherwise a single position is recorded (full amount in the base asset, priceUsd = 1e18).
interface IMultiAssetAdapter { function assetPositions() external view returns (MsgCodec.AssetPosition[] memory); }

/// @title  MultichainAdapter - splits a product's capital on one chain across several yield adapters and aggregates valuation
/// @notice One per spoke product (BeaconProxy). Holds that chain's yield adapter allocation; only the controller (spoke
///         Manager) may call state-changing functions.
///         Funds: for supply, the controller approves `amount` before calling; this contract pulls it and splits it across
///         adapters. Withdrawn funds flow adapter -> this contract -> controller, measured by balance change rather than
///         trusting return values.
contract MultichainAdapter is Initializable {
    using SafeERC20 for IERC20;

    uint16 internal constant BPS = 10_000;

    IERC20 public asset;
    address public controller;   // spoke Manager
    uint64 public localChainId;  // EVM chain id, used for AdapterValuation.chainId

    struct LocalAllocation {
        uint256 weightsVersion; // hub ALLOCATION_SYNC version; out-of-order deliveries are rejected
        address[] adapters;
        uint16[]  weightBps;    // parallel to adapters; sums to 10_000
    }
    LocalAllocation internal _alloc;
    mapping(address adapter => uint256) public principalOf; // principal supplied per adapter (for settlement records and performance checks)

    /// @dev ASYNC withdrawal ticket; when ready, receiveReady claims it and forwards the proceeds to payout funds.
    struct Ticket { address adapter; uint256 id; uint256 amount; }
    Ticket[] internal _tickets;

    mapping(address => uint256) public pendingWithdrawOf; // unrealized withdrawals per adapter; caps further withdrawals so the same funds are not requested twice
    /// @notice Redeem withdrawals ordered by the hub but not yet started. If adapters cannot provide everything now
    ///         (liquidity or LTV limits), the amount is recorded and retried in receiveReady (every respond). Subtracted
    ///         from freeAssets so the hub does not order the same amount again.
    uint256 public payoutOwed;
    /// @notice Round in which payoutOwed was last retried; retried at most once per respond round (receiveReady(round)).
    uint256 public lastRetryRound;
    mapping(address => uint256) public openTicketsOf; // unclaimed tickets per adapter; new tickets are blocked at MAX_OPEN_TICKETS
    /// @notice Adapters removed from the allocation (syncAllocation) that still hold assets (value or unrealized tickets).
    ///         They are included in valuation and withdrawable amounts and are drained first for redeems. Removed from this
    ///         list once empty (value 0, no tickets) or when added back to the allocation. Without this list, a removed
    ///         adapter's balance would disappear from NAV and withdrawals.
    address[] internal _retired;
    /// @notice Max unclaimed tickets per adapter. When reached, only same-transaction (SYNC) withdrawals are made from that
    ///         adapter and no new tickets are opened; the remainder stays in payoutOwed. Bounds receiveReady gas.
    uint256 public constant MAX_OPEN_TICKETS = 32;

    event AllocationSynced(uint256 weightsVersion);
    event Supplied(bytes32 indexed requestId, uint256 amount);                          // requestId = hub ROUTE ref
    event WithdrawRequested(bytes32 indexed requestId, uint256 requested, uint256 realizedNow);
    event ReadyReceived(uint256 realized);
    event PayoutOwedSet(uint256 owed);
    event Backstopped(address indexed from, address indexed to, uint256 requested, uint256 moved);
    event OwedRetryFailed(uint256 round, uint256 target, bytes reason); // adapter reverted during retry (first 68 bytes of revert data); respond continues, retried next round
    event RetiredDropped(address adapter); // controller removed a retired adapter; its value no longer counts in chain NAV or withdrawable amounts

    error NotController();
    error BadWeights();
    error StaleVersion();
    error LengthMismatch();
    error OutOfGas();
    error AsyncSupplyUnsupported(address adapter);
    error DuplicateAdapter(address adapter);
    error NoWeightedAdapter();
    error NotKeeper();
    error BadBackstop();
    error TicketCap(address adapter);

    modifier onlyController() { if (msg.sender != controller) revert NotController(); _; }

    constructor() { _disableInitializers(); } // implementation is used only behind a proxy

    event ControllerSet(address controller);

    function initialize(address asset_, uint64 localChainId_, address controller_) external initializer {
        asset = IERC20(asset_);
        localChainId = localChainId_;
        controller = controller_;
        emit ControllerSet(controller_);
    }

    // Allocation, applied from ALLOCATION_SYNC (kind 10)

    function syncAllocation(uint256 weightsVersion_, address[] calldata adapters_, uint16[] calldata weightBps_) external onlyController {
        if (weightsVersion_ <= _alloc.weightsVersion && _alloc.weightsVersion != 0) revert StaleVersion();
        if (adapters_.length != weightBps_.length) revert LengthMismatch();
        uint256 sum;
        for (uint256 i = 0; i < weightBps_.length; i++) sum += weightBps_[i];
        if (sum != BPS) revert BadWeights();
        // a duplicate adapter would be counted twice in chainNav
        for (uint256 i = 1; i < adapters_.length; i++) for (uint256 j = 0; j < i; j++) if (adapters_[i] == adapters_[j]) revert DuplicateAdapter(adapters_[i]);
        _alloc.weightsVersion = weightsVersion_;
        address[] memory prev = _alloc.adapters;
        _alloc.adapters = adapters_;
        _alloc.weightBps = weightBps_;
        for (uint256 i = 0; i < prev.length; i++) if (!_inAlloc(prev[i]) && !_isRetired(prev[i])) _retired.push(prev[i]);
        _pruneRetired(); // drop re-added and empty adapters
        emit AllocationSynced(weightsVersion_);
    }

    /// @notice Adapters removed from the allocation that still hold assets.
    function retiredAdapters() external view returns (address[] memory) { return _retired; }

    function _isRetired(address a) internal view returns (bool) {
        for (uint256 i = 0; i < _retired.length; i++) if (_retired[i] == a) return true;
        return false;
    }

    /// @dev Removes retired adapters that were re-added or are empty (value 0, no unrealized tickets). Keeps them if valuation reverts.
    function _pruneRetired() internal {
        for (uint256 i = _retired.length; i > 0; ) {
            i--;
            address a = _retired[i];
            bool empty;
            try IAdapter(a).totalAssets() returns (uint256 v) { empty = v == 0 && pendingWithdrawOf[a] == 0; } catch {}
            if (empty || _inAlloc(a)) { _retired[i] = _retired[_retired.length - 1]; _retired.pop(); }
        }
    }

    /// @dev Allocated + retired adapters; valuation, withdrawable amount and poke cover both.
    function _all() internal view returns (address[] memory all) {
        uint256 n = _alloc.adapters.length;
        all = new address[](n + _retired.length);
        for (uint256 i = 0; i < n; i++) all[i] = _alloc.adapters[i];
        for (uint256 i = 0; i < _retired.length; i++) all[n + i] = _retired[i];
    }

    /// @notice Force-removes a retired adapter (controller; the spoke Manager owner calls AdminFacet.dropRetiredAdapter).
    ///         If a retired adapter's totalAssets() reverts, _pruneRetired keeps it and valuation (chainNav, freeAssets) and
    ///         withdrawals revert too, stopping that chain's responses. Dropping it removes its remaining assets from chain
    ///         NAV (recognized as a loss); use only when the assets cannot be recovered.
    function dropRetired(address a) external onlyController {
        for (uint256 i = 0; i < _retired.length; i++) {
            if (_retired[i] != a) continue;
            _retired[i] = _retired[_retired.length - 1];
            _retired.pop();
            emit RetiredDropped(a);
            return;
        }
    }

    /// @dev Whether the last call's revert data is OutOfGas(), so an out-of-gas detected in an inner frame (adapter or
    ///      self-call) is not treated as an ordinary failure here. The inner check uses 1/16 of the inner frame's gas, so
    ///      after the inner frame reverts with OutOfGas the outer frame may still have more than its own 1/16 threshold.
    function _oog() private pure returns (bool y) {
        bytes4 sel = OutOfGas.selector;
        assembly ("memory-safe") {
            if eq(returndatasize(), 4) { returndatacopy(0, 0, 4) y := eq(shr(224, mload(0)), shr(224, sel)) }
        }
    }

    /// @dev Adapter that receives the rounding remainder: the last one with non-zero weight. If a zero-weight adapter (being
    ///      retired, empty) were last, withdrawing the remainder from it would revert and block redeems. Always exists since weights sum to BPS.
    function _lastWeighted() internal view returns (uint256 j) {
        j = _alloc.weightBps.length;
        while (j > 0 && _alloc.weightBps[j - 1] == 0) j--;
        if (j > 0) j--;
    }

    function allocation() external view returns (LocalAllocation memory) { return _alloc; }
    function weightsVersion() external view returns (uint256) { return _alloc.weightsVersion; }

    // Supply

    /// @notice Supplies the full amount across adapters by weight (hub ROUTE into the adapter bucket). Reverts if the
    ///         allocation is empty, so cash with nowhere to go is not accepted (set an allocation, then recover that ROUTE).
    function supplyAll(uint256 amount, bytes32 requestId) external onlyController {
        if (amount == 0) return;
        if (_alloc.adapters.length == 0) revert NoWeightedAdapter(); // weights sum to BPS, so a non-empty list has a weighted adapter
        _supplySplit(amount, requestId);
    }

    /// @dev Splits in proportion to each adapter's shortfall against its weight target of the post-supply total (value +
    ///      this amount), same rule as SettleCommon._place. When already on target this equals a split by weight; adapters
    ///      drained first by redeems (e.g. the reserve) are refilled by deposits. Total shortfall >= amount, so no adapter
    ///      exceeds its target. The rounding remainder goes to the last adapter with a shortfall.
    function _supplySplit(uint256 amount, bytes32 requestId) internal {
        asset.safeTransferFrom(msg.sender, address(this), amount);
        uint256 n = _alloc.adapters.length;
        uint256[] memory want = new uint256[](n);
        uint256 tot = amount;
        for (uint256 i = 0; i < n; i++) { want[i] = IAdapter(_alloc.adapters[i]).totalAssets(); tot += want[i]; }
        uint256 wsum;
        uint256 last = _lastWeighted();
        for (uint256 i = 0; i < n; i++) {
            uint256 goal = tot * _alloc.weightBps[i] / BPS;
            want[i] = goal > want[i] ? goal - want[i] : 0;
            wsum += want[i];
            if (want[i] > 0) last = i;
        }
        uint256 remaining = amount;
        for (uint256 i = 0; i < n; i++) {
            uint256 part = i == last ? remaining : (wsum == 0 ? amount * _alloc.weightBps[i] / BPS : amount * want[i] / wsum);
            remaining -= part;
            if (part == 0) continue;
            _supplyTo(_alloc.adapters[i], part, requestId);
        }
        emit Supplied(requestId, amount);
    }

    function _supplyTo(address a, uint256 part, bytes32 requestId) internal {
        asset.forceApprove(a, part);
        (, SettleMode mode) = IAdapter(a).requestSupply(part, requestId, address(0), address(0));
        if (mode != SettleMode.SYNC) revert AsyncSupplyUnsupported(a); // there is no path to claim a pending supply
        asset.forceApprove(a, 0); // clear leftover approval so it cannot be pulled later
        principalOf[a] += part;
    }

    // Withdraw (withdraw -> receive)

    /// @notice Starts withdrawing `amount` into payout funds (hub ROUTE from the adapter bucket to payout), split by adapter weight.
    function withdrawPayout(uint256 amount, bytes32 requestId) external onlyController returns (uint256 initiated, uint256 realizedNow) {
        return _withdrawPayout(amount, requestId);
    }

    /// @dev Uses cash held by this contract first (rounding remainders, directly sent withdrawals, donations), then
    ///      adapters (_initiate). initiated = amount actually started (cash + received + ticket payouts). Any shortfall goes
    ///      to payoutOwed and is retried by receiveReady: the hub counts the ordered amount as withdrawn (provOf), so the
    ///      spoke must eventually deliver all of it.
    function _withdrawPayout(uint256 amount, bytes32 requestId) internal returns (uint256 initiated, uint256 realizedNow) {
        uint256 b0 = asset.balanceOf(address(this));
        uint256 cash = amount < b0 ? amount : b0;
        initiated = cash + _initiate(amount - cash, requestId);
        if (initiated < amount) { payoutOwed += amount - initiated; emit PayoutOwedSet(payoutOwed); }
        realizedNow = asset.balanceOf(address(this)) - b0 + cash; // measured by balance, not adapter return values
        if (realizedNow > 0) asset.safeTransfer(msg.sender, realizedNow);
        emit WithdrawRequested(requestId, initiated, realizedNow);
    }

    /// @dev Starts withdrawals totalling target: retired adapters first, then (1) payout-first adapters (payoutFirst() =
    ///      true, the reserve) in list order, (2) the rest by weight, (3) any remaining shortfall from adapters with spare
    ///      value. Each adapter is asked for at most its withdrawable amount (value - unrealized tickets); asking for more
    ///      would make a SYNC withdrawal revert and fail the whole redeem request or ROUTE delivery. Returns the amount started.
    function _initiate(uint256 target, bytes32 requestId) internal returns (uint256 got) {
        if (target == 0) return 0;
        for (uint256 i = 0; i < _retired.length && got < target; i++) got += _pullPayout(_retired[i], target - got, requestId); // drain retired adapters first
        uint256 n = _alloc.adapters.length;
        for (uint256 i = 0; i < n && got < target; i++)
            if (_payoutFirst(_alloc.adapters[i])) got += _pullPayout(_alloc.adapters[i], target - got, requestId);
        uint256 rest = target - got;
        uint256 last = _lastWeighted();
        uint256 remaining = rest;
        for (uint256 i = 0; i < n && rest > 0; i++) {
            uint256 part = i == last ? remaining : rest * _alloc.weightBps[i] / BPS;
            remaining -= part;
            got += _pullPayout(_alloc.adapters[i], part, requestId);
        }
        for (uint256 i = 0; i < n && got < target; i++) got += _pullPayout(_alloc.adapters[i], target - got, requestId);
    }

    /// @dev Payout-first flag from the adapter's optional payoutFirst() view; false if missing or failing.
    function _payoutFirst(address a) internal view returns (bool) {
        (bool ok, bytes memory r) = a.staticcall(abi.encodeWithSignature("payoutFirst()"));
        return ok && r.length >= 32 && abi.decode(r, (bool));
    }

    /// @dev Withdraws for redeem payouts from one adapter, up to its withdrawable amount (value - unrealized tickets).
    ///      Returns the amount started = amount received in this transaction (measured) + for ASYNC, the ticket payout
    ///      (adapter's returned realized; 0 means the whole remaining request). Tickets are recorded at their payout amount.
    ///      An adapter at MAX_OPEN_TICKETS is SYNC only: the withdrawal runs via self-call (withdrawSyncOnly) and is fully
    ///      reverted if the adapter answers ASYNC.
    function _pullPayout(address a, uint256 part, bytes32 requestId) internal returns (uint256 init) {
        bool capped = openTicketsOf[a] >= MAX_OPEN_TICKETS;
        uint256 tot = IAdapter(a).totalAssets();
        uint256 free = tot > pendingWithdrawOf[a] ? tot - pendingWithdrawOf[a] : 0;
        if (part > free) part = free;
        if (part == 0) return 0;
        uint256 b0 = asset.balanceOf(address(this));
        (uint256 reqId, SettleMode mode, uint256 r) = (0, SettleMode.SYNC, 0);
        if (capped) {
            // Reverting also drops the idle funds that would have come with the ticket; this applies only while the adapter is at the ticket cap and clears once tickets are claimed
            uint256 g = gasleft();
            try this.withdrawSyncOnly(a, part, requestId) {} catch {
                if (gasleft() < g / 16 || _oog()) revert OutOfGas(); // same rule as the receiveReady claim
            }
        } else (reqId, mode, r) = IAdapter(a).requestWithdraw(part, requestId, address(0), address(0));
        init = asset.balanceOf(address(this)) - b0;
        if (init > part) init = part;
        if (mode == SettleMode.ASYNC) {
            uint256 q = part - init;
            if (r != 0 && r < q) q = r;
            _tickets.push(Ticket(a, reqId, q));
            openTicketsOf[a]++;
            pendingWithdrawOf[a] += q;
            init += q;
        }
        uint256 pr = principalOf[a];
        principalOf[a] = pr > init ? pr - init : 0;
    }

    /// @notice SYNC-only withdrawal for an adapter at the ticket cap. Self-call only (_pullPayout isolates it with try).
    ///         If the adapter answers ASYNC, it reverts, undoing the whole withdrawal (ticket and any idle sent with it).
    ///         The caller measures the realized amount by balance.
    function withdrawSyncOnly(address a, uint256 part, bytes32 requestId) external {
        if (msg.sender != address(this)) revert NotController();
        (, SettleMode mode, ) = IAdapter(a).requestWithdraw(part, requestId, address(0), address(0));
        if (mode != SettleMode.SYNC) revert TicketCap(a);
    }

    /// @notice Claims ready ASYNC withdrawal tickets and forwards the realized amount to the controller (payout funds).
    ///         round = calling round (respond's settlementId); payoutOwed is retried once per round greater than
    ///         lastRetryRound (0 = claim only, used by keeper drains). The retry runs in an isolated self-call: if an adapter
    ///         reverts (e.g. vault paused), claiming and respond continue and only OwedRetryFailed is emitted.
    function receiveReady(uint256 round) external onlyController returns (uint256 realized) {
        uint256 n = _tickets.length;
        uint256 kept;
        uint256 short; // total received below ticket amounts
        uint256 b0 = asset.balanceOf(address(this));
        for (uint256 i = 0; i < n; i++) {
            Ticket memory t = _tickets[i];
            bool done;
            bool ready;
            try IAdapter(t.adapter).isReady(t.id) returns (bool r) { ready = r; } catch {} // a failing adapter view counts as not ready; must not block respond
            if (ready) {
                // Non-fatal claim: one failing adapter must not block the whole settlement (the ticket stays and is retried).
                // Out-of-gas is not swallowed: if the call used nearly all of the forwarded 63/64 and failed, the whole tx
                // must revert so gas estimation goes up (otherwise estimation settles on the failing path and the drain is
                // silently skipped). The remaining gas can exceed 1/64, since a nested out-of-gas returns its own 1/64 at
                // each depth; the 1/16 threshold covers up to 3 levels of nesting.
                uint256 g = gasleft();
                uint256 c0 = asset.balanceOf(address(this));
                try IAdapter(t.adapter).claim(t.id) returns (uint256) {
                    // The ticket amount is the expected payout at request time. If less arrives (rate fell before
                    // fulfillment), the difference is recorded as not started and retried below in this round. Otherwise the
                    // hub ledger keeps the ordered amount and that chain's redeems would be carried over without funds.
                    // Differences up to 1 bp of the ticket (10 units minimum) are treated as rounding: the hub orders 1% slack
                    // above the need, which covers them. Without this, each 1-2 unit vault rounding would trigger a 1-unit
                    // retry (a new queue ticket).
                    uint256 got = asset.balanceOf(address(this)) - c0;
                    uint256 tol = t.amount / 10_000;
                    if (got + (tol < 10 ? 10 : tol) < t.amount) short += t.amount - got;
                    uint256 owed = pendingWithdrawOf[t.adapter];
                    pendingWithdrawOf[t.adapter] = owed > t.amount ? owed - t.amount : 0;
                    if (openTicketsOf[t.adapter] > 0) openTicketsOf[t.adapter]--; // saturates at 0 for tickets not counted in openTicketsOf
                    done = true;
                } catch {
                    if (gasleft() < g / 16 || _oog()) revert OutOfGas();
                }
            }
            if (!done) _tickets[kept++] = t;
        }
        while (_tickets.length > kept) _tickets.pop();
        if (short > 0) { payoutOwed += short; emit PayoutOwedSet(payoutOwed); }
        uint256 cash;
        uint256 debt = payoutOwed;
        if (debt > 0 && round > lastRetryRound) { // retry amounts not yet started: first held cash (from before this claim), then adapters
            lastRetryRound = round;
            cash = debt < b0 ? debt : b0;
            uint256 x = cash;
            if (debt > cash) {
                uint256 g = gasleft();
                try this.initiateOwed(debt - cash) returns (uint256 got) { x += got; }
                catch {
                    if (gasleft() < g / 16 || _oog()) revert OutOfGas(); // same rule as the claim above
                    // keep only the first 68 bytes of revert data (selector + 2 arguments) so large revert data cannot inflate memory and log gas
                    bytes memory reason;
                    assembly ("memory-safe") {
                        let len := returndatasize()
                        if gt(len, 68) { len := 68 }
                        reason := mload(0x40)
                        mstore(reason, len)
                        returndatacopy(add(reason, 0x20), 0, len)
                        mstore(0x40, add(reason, 0x80))
                    }
                    emit OwedRetryFailed(round, debt - cash, reason);
                }
            }
            if (x > 0) { payoutOwed = debt - x; emit PayoutOwedSet(debt - x); }
        }
        realized = asset.balanceOf(address(this)) - b0 + cash; // measured by balance, not claim return values
        if (realized > 0) asset.safeTransfer(msg.sender, realized);
        emit ReadyReceived(realized);
    }

    /// @notice payoutOwed retry body. Self-call only (receiveReady isolates it with try). Returns the amount started.
    function initiateOwed(uint256 target) external returns (uint256) {
        if (msg.sender != address(this)) revert NotController();
        return _initiate(target, bytes32(0));
    }

    /// @notice Records a withdrawal order as not started (controller). Used when the owner skips an unprocessable ROUTE
    ///         (skipRoute): its withdrawal leg is retried at the next respond (the hub counts ordered amounts as withdrawn,
    ///         so the spoke must eventually deliver them).
    function addPayoutOwed(uint256 amount) external onlyController {
        payoutOwed += amount;
        emit PayoutOwedSet(payoutOwed);
    }

    function pendingWithdrawTicketCount() external view returns (uint256) { return _tickets.length; }

    /// @notice Total that can be withdrawn into payout funds now: cash held here + per adapter (value - unrealized tickets)
    ///         - orders not yet started (payoutOwed). Reported to the hub in RESPONSE.
    function freeAssets() external view returns (uint256 free) {
        free = asset.balanceOf(address(this));
        address[] memory all = _all();
        for (uint256 i = 0; i < all.length; i++) {
            address a = all[i];
            uint256 tot = IAdapter(a).totalAssets();
            if (tot > pendingWithdrawOf[a]) free += tot - pendingWithdrawOf[a];
        }
        free = free > payoutOwed ? free - payoutOwed : 0;
    }

    /// @notice Moves funds from the reserve to another adapter (keeper), for liquidation defense or emergency deleverage of a
    ///         loop adapter whose instant redeem is unavailable. Withdraws SYNC from `from`, supplies to `to`, and if `to`
    ///         has repayFromIdle, repays debt with that amount (NAV unchanged). Both must be allocated adapters on this
    ///         chain; funds move only between this contract's adapters. Keeper = a keeper registered on the controller
    ///         (spoke Manager isKeeper) or the controller. amount is capped at `from`'s withdrawable amount. Reverts if
    ///         `from` can only answer ASYNC (no tickets are created). Returns the amount moved (measured).
    function backstop(address from, address to, uint256 amount) external returns (uint256 moved) {
        if (msg.sender != controller && !_isKeeper(msg.sender)) revert NotKeeper();
        // One direction only: reserve (payoutFirst) to another adapter. The reverse (loop to reserve) would force a deleverage outside the loop's keeper interval and cost budget
        if (from == to || !_inAlloc(from) || !_inAlloc(to) || !_payoutFirst(from) || _payoutFirst(to)) revert BadBackstop();
        uint256 tot = IAdapter(from).totalAssets();
        uint256 free = tot > pendingWithdrawOf[from] ? tot - pendingWithdrawOf[from] : 0;
        if (amount > free) amount = free;
        uint256 b0 = asset.balanceOf(address(this));
        if (amount > 0) {
            (, SettleMode mode, ) = IAdapter(from).requestWithdraw(amount, bytes32(0), address(0), address(0));
            if (mode != SettleMode.SYNC) revert BadBackstop();
        }
        moved = asset.balanceOf(address(this)) - b0;
        if (moved == 0) revert BadBackstop();
        uint256 pr = principalOf[from];
        principalOf[from] = pr > moved ? pr - moved : 0;
        _supplyTo(to, moved, bytes32(0));
        uint256 g = gasleft();
        (bool ok, ) = to.call(abi.encodeWithSignature("repayFromIdle(uint256)", moved));
        // Adapters without repayFromIdle keep the funds idle. An out-of-gas failure is not ignored: otherwise gas
        // estimation could settle where the repay fails, and a tx that moves the reserve but leaves the debt would succeed
        if (!ok && (gasleft() < g / 16 || _oog())) revert OutOfGas();
        emit Backstopped(from, to, amount, moved);
    }

    function _inAlloc(address a) internal view returns (bool) {
        for (uint256 i = 0; i < _alloc.adapters.length; i++) if (_alloc.adapters[i] == a) return true;
        return false;
    }

    function _isKeeper(address k) internal view returns (bool) {
        (bool ok, bytes memory r) = controller.staticcall(abi.encodeWithSignature("isKeeper(address)", k));
        return ok && r.length >= 32 && abi.decode(r, (bool));
    }

    /// @notice Calls `rebalance()` on each adapter right before the settlement NAV is aggregated; adapters without it are skipped.
    /// @dev Runs right before respond; not needed for adapters that rebalance on their own schedule.
    function pokeAdapters() external onlyController {
        address[] memory all = _all();
        for (uint256 i = 0; i < all.length; i++) {
            (bool ok, ) = all[i].call(abi.encodeWithSignature("rebalance()"));
            ok; // failures (including missing rebalance) are ignored
        }
        _pruneRetired();
    }

    // Valuation: observed chain NAV (RESPONSE input)

    /// @notice Per-adapter valuation, included in RESPONSE and recorded on the hub (record_adapter_valuations). Default:
    ///         one position in the base asset with priceUsd = 1e18. Adapters implementing IMultiAssetAdapter report their
    ///         actual per-asset positions.
    function adapterValuations() external view returns (IInvestmentsV2.AdapterValuation[] memory vals) {
        address[] memory all = _all();
        uint256 n = all.length;
        vals = new IInvestmentsV2.AdapterValuation[](n);
        for (uint256 i = 0; i < n; i++) {
            address ad = all[i];
            MsgCodec.AssetPosition[] memory pos;
            try IMultiAssetAdapter(ad).assetPositions() returns (MsgCodec.AssetPosition[] memory p) {
                pos = p;
            } catch {
                uint256 amt = IAdapter(ad).totalAssets();
                pos = new MsgCodec.AssetPosition[](1);
                pos[0] = MsgCodec.AssetPosition(address(asset), amt, 1e18, amt, true);
            }
            IInvestmentsV2.AssetPosition[] memory p32 = new IInvestmentsV2.AssetPosition[](pos.length);
            for (uint256 j = 0; j < pos.length; j++)
                p32[j] = IInvestmentsV2.AssetPosition(Addr32.from(pos[j].asset), pos[j].amount, pos[j].priceUsd, pos[j].usdValue, pos[j].counted);
            vals[i] = IInvestmentsV2.AdapterValuation(localChainId, Addr32.from(ad), 0, uint64(block.timestamp), principalOf[ad], p32);
        }
    }

    /// @notice Observed NAV on this chain = sum of adapter totalAssets + cash held by this contract (withdrawals in transit).
    function chainNav() external view returns (uint256 nav) {
        address[] memory all = _all();
        for (uint256 i = 0; i < all.length; i++) nav += IAdapter(all[i]).totalAssets();
        nav += asset.balanceOf(address(this));
    }
}
