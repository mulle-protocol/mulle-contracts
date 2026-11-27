// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28; // transient state variables

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IAdapter, SettleMode } from "../interfaces/IAdapter.sol";
import { MsgCodec } from "../MsgCodec.sol";
import { INestVault, INestComplianceProxy } from "./NestVaultAdapter.sol";
import { IMorpho, Id, MarketParams } from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import { MarketParamsLib } from "@morpho-org/morpho-blue/src/libraries/MarketParamsLib.sol";
import { MorphoLoopLib } from "../libraries/MorphoLoopLib.sol";

/// @title  NestMorphoLoopAdapter - leveraged adapter that posts Nest vault shares (e.g. nOPAL) as Morpho Blue collateral,
///         borrows USDC and deposits it again
/// @notice State: idle USDC, Morpho collateral (Nest shares), Morpho USDC debt, queued redeem tickets.
///         Supply: requestSupply receives into idle, SYNC (same as NestVaultAdapter). Nest deposits need a Predicate
///         attestation, so they are done by a keeper: one leverUp(attestation, toLtv) deposits idle + flash-loaned USDC,
///         posts all received shares as collateral, and borrows the flash amount to repay the flash loan, reaching toLtv
///         (the attestation is single-use per transaction, so there is one deposit). The keeper picks toLtv from borrow
///         rate and vault yield; the contract enforces only limits: LTV <= maxLtv, leverage <= maxLeverage
///         (<= MAX_LEVERAGE 4x, i.e. LTV <= 0.75), and post-borrow market APR <= maxBorrowAprBps.
///         Withdraw (requestWithdraw): (1) idle; (2) proportional unwind: flash loan to repay a fraction of debt, withdraw
///         the same fraction of collateral, instant redeem, repay the flash, send net proceeds to the controller (LTV
///         unchanged, SYNC); (3) if instant redeem is unavailable, pay idle immediately and queue a proportional share
///         redeem (ASYNC), limited so LTV stays <= maxLtv before fulfillment. A ticket's payout is what will actually be
///         sent on fulfillment and is returned as realized; MultichainAdapter records any shortfall and withdraws it in a
///         later round. Tickets with zero payout are not created.
///         Deleverage (repay from idle, then instant-redeem unwind): rebalance() lets anyone bring LTV down to targetLtv
///         when LTV > maxLtv. When borrow APR > maxBorrowAprBps, keeper or owner may bring it down to minLtv (timing is the
///         keeper's decision); if instant redeem is unavailable, a queued deleverage within maxLtv is used (anyone may
///         claim). leverDown never raises LTV (no queue). If instant redeem is unavailable and LTV is high, use
///         MultichainAdapter.backstop (reserve to idle) + repayFromIdle.
///         Keeper lever moves (flash leverUp/leverDown) are limited by a minimum interval (keeperInterval) and a 30-day
///         cost budget (feeBudgetBps, measured as NAV decrease). Safety deleverage (oracle or vault-rate LTV > maxLtv, or
///         borrow APR above cap) bypasses both but still records time and cost (the next leverUp waits).
///         Valuation = idle + (collateral + spare shares) x rate x (1 - exit fee) + queued pending x rate x (1 - queue fee)
///         + claimable - expected debt.
///         Exit fee deduction: with leverage the unwind fee is L times the equity share. Deducting it up front means
///         withdrawals do not reduce the NAV of remaining holders, and the cost shows up in NAV right after leverUp.
///         LTV and liquidation use the Morpho oracle while NAV uses the vault rate; if they diverge, NAV and LTV move differently.
/// @dev    Morpho math (expected debt, oracle value, LTV, APR, flash size, share conversion) is in the linked MorphoLoopLib
///         (built on the official Morpho libraries).
///         Used only behind Proxy1967 (initialize's msg.sender becomes owner). Morpho and Nest are trusted; unlimited
///         approval is granted to Morpho only.
contract NestMorphoLoopAdapter is Initializable, IAdapter {
    using SafeERC20 for IERC20;

    uint256 internal constant WAD = 1e18;
    uint8 internal constant FEE_INSTANT = 0;
    uint8 internal constant FEE_QUEUE = 2;
    uint8 internal constant OP_LEVER = 1;
    uint8 internal constant OP_UNWIND = 2;
    uint256 public constant MAX_LEVERAGE = 4e18; // hard cap on maxLeverage (LTV 0.75)

    IERC20 public assetToken;
    IERC20 public share;
    INestVault public vault;
    INestComplianceProxy public cp;
    IMorpho public morpho;
    MarketParams internal _mp;
    bytes32 public marketId;
    address public owner;
    address public controller;      // MultichainAdapter
    mapping(address => bool) public isKeeper; // may call leverUp, leverDown and rate-triggered deleverage
    uint32 public maxInstantFeePpm; // max instant redeem fee allowed (ppm); 0 disables instant redeem
    // LTV parameters (WAD): minLtv <= target <= maxLtv < emergencyLtv < LLTV, target <= 1 - 1/maxLeverage
    uint64 public targetLtv;        // level the public rebalance (when LTV > maxLtv) brings LTV down to
    uint64 public minLtv;           // level the rate-triggered deleverage brings LTV down to; keeper target floor (not enforced, lower LTV is safer)
    uint64 public maxLtv;           // above this anyone may rebalance; queued withdrawals and queued deleverage never exceed it
    uint64 public emergencyLtv;     // alert threshold for off-chain monitoring (no on-chain effect)
    uint64 public maxLeverage;      // max collateral value / equity (WAD, <= MAX_LEVERAGE); checked after leverUp
    uint32 public maxBorrowAprBps;  // market borrow APR cap: leverUp reverts if exceeded after borrowing; when exceeded the keeper may delever to minLtv

    /// @dev Queued redeem ticket. payout = amount sent to the controller on fulfillment (0 = deleverage ticket, all used to
    ///      repay debt). shares = 0 means claimed. end = cumulative queued shares through this ticket (queuedCum), for O(1) isReady.
    struct Req { uint128 shares; uint128 payout; uint128 end; }
    Req[] internal _reqs;           // reqId = index + 1 (0 = SYNC)
    uint256 public head;            // index of the first unclaimed ticket
    bool transient _inFlash;        // callbacks are accepted only inside a flash loan opened by this adapter (no storage slot)
    // Keeper lever move limits (one slot), so repeated lever/unwind cannot burn fees
    uint32 public keeperInterval;   // minimum seconds between lever moves
    uint16 public feeBudgetBps;     // lever cost cap over a rolling 30 days (bps of NAV); cost = decrease in totalAssets across the move
    uint64 public lastLeverAt;      // time of the last lever move (including safety deleverage)
    uint64 public feeUsedAt;
    uint64 public feeUsedPpm;       // cost used (ppm of NAV); decays linearly at the budget rate (feeUsed())
    address public pendingOwner;    // two-step ownership transfer
    uint256 public queuedCum;       // cumulative queued shares
    uint256 public claimedCum;      // cumulative claimed shares; cumulative fulfilled = claimedCum + claimable
    uint256 public minQueuePayout;  // minimum payout for a withdrawal ticket (asset units); below it only idle is paid and MultichainAdapter records the rest
    /// @notice Instant redeem fee cap that applies only to deleverage (rebalance, leverDown) when LTV > maxLtv; 0 means
    ///         only maxInstantFeePpm applies. maxInstantFeePpm governs three things: the exit fee deducted in valuation,
    ///         instant redeem on withdrawal, and instant redeem on deleverage. If it is set to 0 (to value at the queue fee),
    ///         the only deleverage tool is repaying from idle, so LTV above maxLtv (with no queue headroom) could not be
    ///         reduced. This value enables instant redeem for that case only; it is not used for valuation or withdrawals.
    ///         The instant redeem fee is incurred as an actual cost when used.
    uint32 public deleverFeePpm;

    event ControllerSet(address controller);
    event KeeperSet(address indexed keeper, bool enabled);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event MaxInstantFeeSet(uint32 ppm);
    event DeleverFeeSet(uint32 ppm);
    event ParamsSet(uint64 targetLtv, uint64 minLtv, uint64 maxLtv, uint64 emergencyLtv, uint64 maxLeverage);
    event MaxBorrowAprSet(uint32 bps);
    event Supplied(bytes32 indexed requestId, uint256 assets);
    event LeveredUp(uint256 idle, uint256 flash, uint256 shares, uint256 ltv);
    event Unwound(uint256 repaidShares, uint256 collateral); // no ltv(), so an oracle failure cannot revert a successful withdrawal
    event Queued(uint256 indexed reqId, uint256 shares, uint256 payout);
    event WithdrawRequested(bytes32 indexed requestId, uint256 reqId, SettleMode mode, uint256 realized);
    event Claimed(uint256 indexed reqId, uint256 shares, uint256 realized, uint256 repaid);
    event KeeperLimitsSet(uint32 interval, uint16 feeBudgetBps);
    event LeverCost(uint256 cost, uint256 usedPpm, bool safety);
    event RepaidFromIdle(uint256 repaid, uint256 ltv);
    event MinQueuePayoutSet(uint256 assets);

    error NotOwner();
    error NotPendingOwner();
    error NotController();
    error ControllerLocked();
    error NotKeeper();
    error NotMorpho();
    error NotSelf();
    error NotReady(uint256 reqId);
    error ShortShares(uint256 got, uint256 min);
    error BadParams();
    error BorrowAprTooHigh(uint256 bps);
    error BadMarket();
    error LtvOutOfBand(uint256 ltv);
    error OutOfGas();
    error NoAction();
    error TooSoon(uint256 at);
    error FeeBudgetExceeded(uint256 usedPpm, uint256 budgetPpm);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyController() { if (msg.sender != controller) revert NotController(); _; }
    modifier onlyKeeper() { if (!_priv()) revert NotKeeper(); _; }
    function _priv() internal view returns (bool) { return isKeeper[msg.sender] || msg.sender == owner; }

    constructor() { _disableInitializers(); } // implementation is used only behind Proxy1967

    /// @param mp Morpho market (loan = vault asset, collateral = vault share). Cannot be changed later.
    function initialize(address vault_, address cp_, address morpho_, MarketParams calldata mp) external initializer {
        vault = INestVault(vault_);
        cp = INestComplianceProxy(cp_);
        morpho = IMorpho(morpho_);
        assetToken = IERC20(INestVault(vault_).asset());
        share = IERC20(INestVault(vault_).share());
        if (mp.loanToken != address(assetToken) || mp.collateralToken != address(share)) revert BadMarket();
        _mp = mp;
        marketId = Id.unwrap(MarketParamsLib.id(mp));
        owner = msg.sender;
        maxInstantFeePpm = 2_000;
        _setParams(0.62e18, 0.55e18, 0.77e18, 0.80e18, 4e18);
        maxBorrowAprBps = 1_000; // 10%, just below the vault's expected yield; the keeper decides whether a short rate spike warrants deleverage
        (keeperInterval, feeBudgetBps) = (6 hours, 100); // one 4x lever/unwind cycle costs about 0.46%, so roughly two cycles per 30 days
        minQueuePayout = 10 * 10 ** IERC20Metadata(address(assetToken)).decimals(); // 10 USDC; avoids dust tickets
        assetToken.forceApprove(morpho_, type(uint256).max); // repay and flash repayment; Morpho pulls only from the caller
        share.forceApprove(morpho_, type(uint256).max);      // supplyCollateral
    }

    /// @notice Controller can be set only once; otherwise the owner could point it at itself and withdraw the position.
    function setController(address c) external onlyOwner {
        if (controller != address(0)) revert ControllerLocked();
        controller = c;
        emit ControllerSet(c);
    }
    function setKeeper(address k, bool enabled) external onlyOwner { isKeeper[k] = enabled; emit KeeperSet(k, enabled); }
    /// @notice Two-step ownership transfer: takes effect only when the new owner calls acceptOwnership (protects against
    ///         a mistyped address). address(0) cancels.
    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }
    function setMaxInstantFeePpm(uint32 ppm) external onlyOwner { maxInstantFeePpm = ppm; emit MaxInstantFeeSet(ppm); }
    function setDeleverFeePpm(uint32 ppm) external onlyOwner { deleverFeePpm = ppm; emit DeleverFeeSet(ppm); }
    function setMaxBorrowAprBps(uint32 bps) external onlyOwner { maxBorrowAprBps = bps; emit MaxBorrowAprSet(bps); }
    function setMinQueuePayout(uint256 assets) external onlyOwner { minQueuePayout = assets; emit MinQueuePayoutSet(assets); }
    function setKeeperLimits(uint32 interval, uint16 budgetBps) external onlyOwner {
        (keeperInterval, feeBudgetBps) = (interval, budgetBps);
        emit KeeperLimitsSet(interval, budgetBps);
    }
    function setParams(uint64 target, uint64 min, uint64 max, uint64 emergency, uint64 maxLev) external onlyOwner {
        _setParams(target, min, max, emergency, maxLev);
    }

    function _setParams(uint64 target, uint64 min, uint64 max, uint64 emergency, uint64 maxLev) internal {
        if (min > target || target > max || max >= emergency || emergency >= _mp.lltv || maxLev < WAD || maxLev > MAX_LEVERAGE
            || target > _levCap(maxLev)) revert BadParams();
        (targetLtv, minLtv, maxLtv, emergencyLtv, maxLeverage) = (target, min, max, emergency, maxLev);
        emit ParamsSet(target, min, max, emergency, maxLev);
    }

    function name() external view returns (string memory) { return string.concat(IERC20Metadata(address(share)).name(), " x Morpho"); }
    function asset() external view returns (address) { return address(assetToken); }
    function marketParams() external view returns (MarketParams memory) { return _mp; }

    // Views: position and LTV

    function collateral() public view returns (uint256 c) { (, c) = MorphoLoopLib.position(morpho, _mp); }

    /// @notice Expected debt including interest since the last accrue (MorphoBalancesLib.expectedMarketBalances, rounded up).
    function debt() public view returns (uint256) { return MorphoLoopLib.debt(morpho, _mp); }

    /// @notice Collateral value at the Morpho oracle price (loan-asset units); the liquidation basis.
    function collateralValue() public view returns (uint256) { return MorphoLoopLib.collateralValue(morpho, _mp); }

    /// @notice Debt / collateral oracle value (WAD). Max uint if there is debt but no collateral.
    function ltv() public view returns (uint256) { return MorphoLoopLib.ltv(morpho, _mp); }

    /// @notice Collateral shares withdrawable without repaying debt while keeping LTV <= maxLtv; caps queued withdrawals and queued deleverage.
    function headroom() public view returns (uint256) { return MorphoLoopLib.headroom(morpho, _mp, maxLtv); }

    /// @notice Lever cost used in the rolling 30-day window (ppm of NAV); decays at the budget rate (feeBudgetBps per 30 days).
    function feeUsed() public view returns (uint256) {
        uint256 decay = uint256(feeBudgetBps) * 100 * (block.timestamp - feeUsedAt) / 30 days;
        return feeUsedPpm > decay ? feeUsedPpm - decay : 0;
    }

    /// @dev Safety deleverage condition: oracle or vault-rate LTV > maxLtv, or borrow APR above cap (caller has accrued interest).
    function _unsafe() internal view returns (bool) {
        uint256 d = debt();
        if (d == 0) return false;
        return _overMax(d) || borrowAprBps() > maxBorrowAprBps;
    }

    /// @dev Whether oracle LTV or vault-rate LTV exceeds maxLtv (debt d > 0); also covers an oracle lagging the vault rate.
    function _overMax(uint256 d) internal view returns (bool) {
        uint256 cvV = vault.convertToAssets(collateral());
        return ltv() > maxLtv || cvV == 0 || Math.mulDiv(d, WAD, cvV) > maxLtv;
    }

    /// @dev Minimum interval between keeper lever moves; safety deleverage bypasses it.
    function _gate(bool safety) internal view {
        uint256 at = uint256(lastLeverAt) + keeperInterval;
        if (!safety && block.timestamp < at) revert TooSoon(at);
    }

    /// @dev Adds the lever move cost (NAV decrease) to the 30-day budget. Safety deleverage does not revert when over budget (recorded only).
    function _charge(uint256 nav0, bool safety) internal {
        lastLeverAt = uint64(block.timestamp);
        uint256 nav1 = totalAssets();
        uint256 cost = nav0 > nav1 ? nav0 - nav1 : 0;
        uint256 used = feeUsed() + (nav0 == 0 ? 0 : Math.mulDiv(cost, 1e6, nav0, Math.Rounding.Ceil));
        (feeUsedPpm, feeUsedAt) = (SafeCast.toUint64(used), uint64(block.timestamp));
        if (!safety && used > uint256(feeBudgetBps) * 100) revert FeeBudgetExceeded(used, uint256(feeBudgetBps) * 100);
        emit LeverCost(cost, used, safety);
    }

    /// @notice Market borrow APR (bps): IRM borrowRateView (including rate adaptation since last update) x 1 year. 0 without IRM.
    function borrowAprBps() public view returns (uint256) { return MorphoLoopLib.borrowAprBps(morpho, _mp); }

    // Supply and leverage

    /// @notice Receives assets into idle (SYNC). Pulls if approved, otherwise assumes transfer-then-call (valuation uses the actual balance).
    function requestSupply(uint256 assets, bytes32 requestId, address, address) external onlyController returns (uint256, SettleMode) {
        if (assetToken.allowance(msg.sender, address(this)) >= assets) assetToken.safeTransferFrom(msg.sender, address(this), assets);
        emit Supplied(requestId, assets);
        return (0, SettleMode.SYNC);
    }

    /// @notice Deposits all idle funds and levers up to toLtv (keeper or owner). `proof` = single-use attestation issued by
    ///         Nest for this address and chain. Flash F = (toLtv x (collateral value + idle) - debt) / (1 - toLtv), capped at
    ///         the market's remaining liquidity. If toLtv is below current LTV, it only deposits. With a flash loan, the final
    ///         LTV must be within maxLtv and maxLeverage and the post-borrow market APR <= maxBorrowAprBps (the result may
    ///         differ slightly from the target if the oracle and vault rate differ). Returns total collateral shares after.
    ///         Flash levering is subject to keeperInterval and feeBudgetBps; deposit-only is not (so investment is not delayed).
    function leverUp(bytes calldata proof, uint256 toLtv) external onlyKeeper returns (uint256 shares) {
        if (toLtv > maxLtv || toLtv > _levCap(maxLeverage)) revert BadParams();
        morpho.accrueInterest(_mp);
        uint256 idle = assetToken.balanceOf(address(this));
        uint256 f = MorphoLoopLib.flashFor(morpho, _mp, idle, toLtv); // capped at remaining market liquidity
        if (f == 0) {
            if (idle == 0 && share.balanceOf(address(this)) == 0) revert NoAction(); // lets the keeper detect a no-op in a static call and skip sending
            _lever(proof, idle, 0); // deposit only; LTV can only decrease
        } else {
            _gate(false);
            uint256 nav0 = totalAssets();
            _inFlash = true;
            morpho.flashLoan(address(assetToken), f, abi.encode(OP_LEVER, idle + f, f, proof));
            _inFlash = false;
            uint256 l = ltv();
            if (l > maxLtv || l > _levCap(maxLeverage)) revert LtvOutOfBand(l);
            uint256 apr = borrowAprBps(); // state right after borrowing (lastUpdate = now), reflecting the utilization our borrow added
            if (apr > maxBorrowAprBps) revert BorrowAprTooHigh(apr);
            _charge(nav0, false);
        }
        shares = collateral();
        emit LeveredUp(idle, f, shares, ltv());
    }

    /// @dev LTV corresponding to leverage cap L: 1 - 1/L.
    function _levCap(uint256 maxLev) internal pure returns (uint256) { return WAD - WAD * WAD / maxLev; }

    /// @dev Nest deposit (with attestation), post all spare shares as collateral, borrow borrowAmt. Returns shares received from this deposit.
    function _lever(bytes memory proof, uint256 amt, uint256 borrowAmt) internal returns (uint256 got) {
        uint256 s0 = share.balanceOf(address(this));
        if (amt != 0) {
            uint256 minShares = vault.previewDeposit(amt); // the proxy has no minShares argument; use the same-tx preview as the floor
            assetToken.forceApprove(address(cp), amt);
            cp.deposit(address(assetToken), amt, address(this), address(vault), proof);
            assetToken.forceApprove(address(cp), 0);
            got = share.balanceOf(address(this)) - s0;
            if (got < minShares) revert ShortShares(got, minShares);
        }
        uint256 s = share.balanceOf(address(this));
        if (s != 0) morpho.supplyCollateral(_mp, s, address(this), "");
        if (borrowAmt != 0) morpho.borrow(_mp, borrowAmt, 0, address(this), address(this));
    }

    /// @notice Morpho flash loan callback. Morpho calls back only the flashLoan caller, so only flash loans opened by this
    ///         adapter arrive here; _inFlash additionally limits it to once per flashLoan call by this adapter. Afterwards
    ///         Morpho pulls the assets back (unlimited approval).
    function onMorphoFlashLoan(uint256, bytes calldata data) external {
        if (msg.sender != address(morpho) || !_inFlash) revert NotMorpho();
        _inFlash = false;
        (uint8 op, uint256 x, uint256 y, bytes memory proof) = abi.decode(data, (uint8, uint256, uint256, bytes));
        if (op == OP_LEVER) _lever(proof, x, y);
        else _onUnwind(x, y);
    }

    /// @dev Repay repayShares of debt, withdraw coll collateral, instant redeem (to this adapter).
    function _onUnwind(uint256 repayShares, uint256 coll) internal {
        if (repayShares != 0) morpho.repay(_mp, 0, repayShares, address(this), "");
        morpho.withdrawCollateral(_mp, coll, address(this), address(this));
        share.forceApprove(address(vault), coll);
        vault.instantRedeem(coll, address(this), address(this));
    }

    /// @notice Instant-redeem unwind body. Self-call only, so a failure can be caught with try/catch and routed to the queue path.
    function selfUnwind(uint256 repayShares, uint256 coll) external {
        if (msg.sender != address(this)) revert NotSelf();
        if (repayShares == 0) return _onUnwind(0, coll);
        _inFlash = true; // caller has accrued interest, so borrowAssetsUp equals what repay will pull
        morpho.flashLoan(address(assetToken), MorphoLoopLib.borrowAssetsUp(morpho, _mp, repayShares),
            abi.encode(OP_UNWIND, repayShares, coll, ""));
        _inFlash = false;
    }

    /// @dev Tries an instant-redeem unwind. Returns false (state reverted) if the fee exceeds cap (0 = never), the buffer is insufficient, or the vault is paused.
    function _tryUnwind(uint256 repayShares, uint256 coll, uint32 cap) internal returns (bool) {
        if (coll == 0) return false;
        (uint32 rate, ) = vault.fees(FEE_INSTANT);
        if (cap == 0 || rate > cap) return false;
        uint256 g = gasleft();
        try this.selfUnwind(repayShares, coll) {
            emit Unwound(repayShares, coll);
            return true;
        } catch {
            if (gasleft() < g / 16) revert OutOfGas(); // do not treat out-of-gas as "instant redeem unavailable" (same rule as MultichainAdapter)
            return false;
        }
    }

    // Deleverage

    /// @notice Pre-settlement hook (pokeAdapters) and deleverage; accrues Morpho interest before deciding.
    ///         (1) LTV > maxLtv: down to targetLtv (anyone: idle repay and instant redeem only; keeper/owner may also queue
    ///             within maxLtv). Instant redeem here is used if its fee <= deleverFeePpm even when maxInstantFeePpm is 0.
    ///         (2) Borrow APR > maxBorrowAprBps and LTV > minLtv + 1 percentage point: down to minLtv (keeper/owner only;
    ///             the rate condition is not exposed as a public trigger).
    ///         Both are safety deleverage: interval and budget are bypassed, but time and cost are recorded. With nothing to
    ///         do it reverts NoAction (so a keeper static call can filter it), except for the controller (pokeAdapters
    ///         before settlement), where it simply returns so each respond does not carry a reverted call frame.
    function rebalance() external {
        morpho.accrueInterest(_mp);
        bool priv = _priv();
        uint256 l = ltv();
        bool over = l > maxLtv;
        // 1 percentage point margin: fees can leave LTV just above minLtv, which would otherwise repeat the same deleverage
        if (!over && !(priv && l > minLtv + 1e16 && borrowAprBps() > maxBorrowAprBps)) return _noAction();
        uint256 nav0 = totalAssets();
        if (!_deleverTo(over ? targetLtv : minLtv, over ? priv : true)) return _noAction();
        _charge(nav0, true);
    }

    function _noAction() internal view { if (msg.sender != controller) revert NoAction(); }

    /// @notice Keeper deleverage down to toLtv (0 = repay all debt; collateral remains). Uses idle repay and instant-redeem
    ///         unwind only, never the queued deleverage (which raises LTV). Unless the safety condition (_unsafe) holds, it is
    ///         subject to keeperInterval and feeBudgetBps.
    function leverDown(uint256 toLtv) external onlyKeeper {
        if (toLtv > maxLtv) revert BadParams();
        morpho.accrueInterest(_mp);
        bool safety = _unsafe();
        _gate(safety);
        uint256 nav0 = totalAssets();
        if (!_deleverTo(toLtv, false)) revert NoAction();
        _charge(nav0, safety);
    }

    /// @notice Repays Morpho debt from idle: deleverage without selling collateral (NAV unchanged). Keeper, owner and
    ///         controller (backstop) may repay up to amount at any time; others only when LTV > maxLtv and only down to
    ///         targetLtv. Returns the amount repaid.
    function repayFromIdle(uint256 amount) external returns (uint256 repaid) {
        morpho.accrueInterest(_mp);
        if (!_priv() && msg.sender != controller) {
            if (ltv() <= maxLtv) revert NotKeeper();
            uint256 tv = Math.mulDiv(collateralValue(), targetLtv, WAD);
            uint256 d = debt();
            amount = Math.min(amount, d > tv ? d - tv : 0);
        }
        repaid = _repay(Math.min(amount, assetToken.balanceOf(address(this))));
        if (repaid == 0) revert NoAction();
        emit RepaidFromIdle(repaid, ltv());
    }

    /// @dev Returns whether anything was repaid, unwound or queued. Order: idle repay (no fee), instant-redeem unwind,
    ///      then (if allowQueue) queued deleverage within maxLtv. The instant redeem fee cap is maxInstantFeePpm, raised to
    ///      deleverFeePpm if LTV is above maxLtv on entry (enabled only to defend against liquidation).
    function _deleverTo(uint256 t, bool allowQueue) internal returns (bool done) {
        morpho.accrueInterest(_mp);
        uint256 cv = collateralValue();
        uint256 tv = Math.mulDiv(cv, t, WAD);
        uint256 d = debt();
        if (d <= tv) return false;
        uint32 cap = maxInstantFeePpm;
        if (deleverFeePpm > cap && _overMax(d)) cap = deleverFeePpm;
        uint256 idle = assetToken.balanceOf(address(this));
        if (idle != 0) { // without selling collateral, only d - t*cv needs repaying
            _repay(Math.min(idle, d - tv));
            done = true;
            d = debt();
            if (d <= tv) return true;
        }
        // (d - r) / (cv - r) = t  =>  r = (d - t*cv) / (1 - t). Ends slightly above t because of the instant redeem fee.
        uint256 r = t == 0 ? d : Math.mulDiv(d - tv, WAD, WAD - t);
        (uint256 rs, uint256 f, uint256 coll) = MorphoLoopLib.repayFor(morpho, _mp, r, d);
        (uint32 rate, uint256 flat) = vault.fees(FEE_INSTANT);
        if (_tryUnwind(rs, Math.min(_sharesFor(f, rate, flat), coll), cap)) return true;
        if (!allowQueue) return done;
        // Queued deleverage: collateral leaves for the queue before fulfillment, raising LTV, so only up to maxLtv (headroom). Debt falls on claim, over several rounds.
        (rate, flat) = vault.fees(FEE_QUEUE);
        uint256 s = Math.min(_sharesFor(r, rate, flat), headroom());
        if (s == 0) return done;
        _queue(s, 0);
        return true;
    }

    // Withdraw

    /// @notice (1) idle, (2) proportional unwind (instant redeem, SYNC), (3) queued redeem (ASYNC): idle is sent immediately
    ///         and a proportional share of the rest is queued, limited so LTV <= maxLtv before fulfillment. For ASYNC,
    ///         realized = payout the ticket will send on claim (> 0); MultichainAdapter counts only that much as started and
    ///         withdraws the shortfall in a later round. If nothing can be queued (payout 0), no ticket: idle only, SYNC.
    function requestWithdraw(uint256 assets, bytes32 requestId, address, address)
        external onlyController returns (uint256 reqId, SettleMode mode, uint256 realized)
    {
        morpho.accrueInterest(_mp);
        uint256 idle = assetToken.balanceOf(address(this));
        if (idle < assets && collateral() != 0) {
            (uint32 rate, ) = vault.fees(FEE_INSTANT);
            (uint256 rs, uint256 c, , ) = _slice(assets - idle, rate);
            if (!_tryUnwind(rs, c, maxInstantFeePpm)) {
                (rate, ) = vault.fees(FEE_QUEUE);
                uint256 payout;
                (, c, payout, ) = _slice(assets - idle, rate);
                uint256 h; // if the oracle fails, headroom cannot be measured: do not queue (idle only, SYNC) rather than revert the whole ROUTE
                try this.headroom() returns (uint256 h_) { h = h_; } catch {}
                if (c > h) (c, payout) = (h, Math.mulDiv(payout, h, c));
                // Minimum payout: a ticket covering the entire remaining need may be small, but only when no ticket is open.
                // Otherwise small amounts accumulate in MultichainAdapter's payoutOwed and are opened as one ticket after the
                // open ticket is claimed (or once above the minimum). Even with small redeems every round there is at most one
                // small ticket at a time, so the unclaimed ticket slots (32) do not fill up.
                if (payout != 0 && (payout >= minQueuePayout || (payout >= assets - idle && head == _reqs.length))) {
                    uint256 g = gasleft();
                    // A paused Nest queue (requestRedeem reverts) must not stop the whole redeem ROUTE: on failure pay idle only (SYNC); the rest goes to payoutOwed for a later round
                    try this.selfQueue(c, payout) returns (uint256 id) {
                        if (idle != 0) assetToken.safeTransfer(controller, idle);
                        emit WithdrawRequested(requestId, id, SettleMode.ASYNC, idle);
                        return (id, SettleMode.ASYNC, payout);
                    } catch { if (gasleft() < g / 16) revert OutOfGas(); }
                }
            }
        }
        realized = Math.min(assetToken.balanceOf(address(this)), assets);
        if (realized != 0) assetToken.safeTransfer(controller, realized);
        emit WithdrawRequested(requestId, 0, SettleMode.SYNC, realized);
        return (0, SettleMode.SYNC, realized);
    }

    /// @dev Proportional slice netting `need`: borrow shares and collateral in the same ratio need / equity (after fees),
    ///      so LTV is unchanged. payout = equity value of the slice (<= need).
    function _slice(uint256 need, uint32 feePpm) internal view returns (uint256 rs, uint256 c, uint256 payout, uint256 e) {
        (uint256 bs, uint256 coll) = MorphoLoopLib.position(morpho, _mp);
        uint256 v = _net(vault.convertToAssets(coll), feePpm);
        uint256 d = debt();
        if (v <= d) return (bs, coll, 0, 0); // no equity: attempt a full unwind (if it fails, queue headroom is also 0)
        e = v - d;
        if (need >= e) return (bs, coll, e, e);
        return (Math.mulDiv(bs, need, e), Math.mulDiv(coll, need, e, Math.Rounding.Ceil), need, e);
    }

    /// @notice Queued redeem body. Self-call only, so requestWithdraw can isolate a paused Nest queue with try/catch.
    function selfQueue(uint256 s, uint256 payout) external returns (uint256 reqId) {
        if (msg.sender != address(this)) revert NotSelf();
        return _queue(s, payout);
    }

    function _queue(uint256 s, uint256 payout) internal returns (uint256 reqId) {
        morpho.withdrawCollateral(_mp, s, address(this), address(this));
        share.forceApprove(address(vault), s);
        vault.requestRedeem(s, address(this), address(this));
        uint256 end = queuedCum + s;
        queuedCum = end;
        _reqs.push(Req(SafeCast.toUint128(s), SafeCast.toUint128(payout), SafeCast.toUint128(end)));
        reqId = _reqs.length;
        emit Queued(reqId, s, payout);
    }

    /// @dev Repays debt by asset amount; if a >= debt, repays all borrow shares (exact, since debt() matches the post-accrue value).
    function _repay(uint256 a) internal returns (uint256 repaid) {
        uint256 d = debt();
        if (a == 0 || d == 0) return 0;
        if (a >= d) {
            (uint256 bs, ) = MorphoLoopLib.position(morpho, _mp);
            (repaid, ) = morpho.repay(_mp, 0, bs, address(this), "");
        } else (repaid, ) = morpho.repay(_mp, a, 0, address(this), "");
    }

    /// @dev Shares needed to net `assets`; same inversion as NestVaultAdapter (+1 to round up).
    function _sharesFor(uint256 assets, uint32 rate, uint256 flat) internal view returns (uint256) {
        uint256 gross = assets + flat;
        if (rate != 0) gross = Math.mulDiv(gross - 1, 1e6, 1e6 - rate) + 1;
        return vault.convertToShares(gross) + 1;
    }

    function _net(uint256 x, uint32 ppm) internal pure returns (uint256) { return x - Math.mulDiv(x, ppm, 1e6, Math.Rounding.Ceil); }

    /// @notice Ready when cumulative fulfilled (claimed + claimable) >= cumulative queued shares through this ticket; tickets
    ///         are assumed fulfilled in order (O(1)). A pending-based check could be blocked by requests inserted by others
    ///         (see NestVaultAdapter); with claimable, insertions can only make tickets ready sooner.
    function isReady(uint256 reqId) public view returns (bool) {
        if (reqId == 0 || reqId > _reqs.length) return false;
        Req memory r = _reqs[reqId - 1];
        return r.shares != 0 && r.end <= claimedCum + vault.claimableRedeemRequest(0, address(this));
    }

    /// @notice Claims a fulfilled ticket: payout goes to the controller, the rest repays debt (any excess stays idle).
    ///         Payout tickets: controller only. Deleverage tickets (payout 0): anyone (nothing goes to the controller).
    function claim(uint256 reqId) public returns (uint256 realized) {
        if (!isReady(reqId)) revert NotReady(reqId);
        Req storage r = _reqs[reqId - 1];
        if (r.payout != 0 && msg.sender != controller) revert NotController();
        (uint256 s, uint256 p) = (r.shares, r.payout);
        r.shares = 0;
        claimedCum += s;
        uint256 n = _reqs.length;
        uint256 h = head;
        while (h < n && _reqs[h].shares == 0) h++;
        head = h;
        uint256 got = vault.redeem(s, address(this), address(this));
        realized = Math.min(got, p);
        if (realized != 0) assetToken.safeTransfer(controller, realized);
        emit Claimed(reqId, s, realized, _repay(got - realized));
    }

    function claimBatch(uint256[] calldata reqIds) external returns (uint256 total) {
        for (uint256 i; i < reqIds.length; i++) total += claim(reqIds[i]);
    }

    function pendingRequests() external view returns (uint256[] memory) { return _open(); }
    function pendingWithdraws() external view returns (uint256[] memory) { return _open(); }
    function pendingSupplies() external pure returns (uint256[] memory) { return new uint256[](0); }

    function _open() internal view returns (uint256[] memory ids) {
        uint256 n = _reqs.length;
        uint256 c;
        for (uint256 i = head; i < n; i++) if (_reqs[i].shares != 0) c++;
        ids = new uint256[](c);
        c = 0;
        for (uint256 i = head; i < n; i++) if (_reqs[i].shares != 0) ids[c++] = i + 1;
    }

    function request(uint256 reqId) external view returns (Req memory) { return _reqs[reqId - 1]; }

    // Valuation

    /// @notice Equity = idle + (collateral + spare shares) x rate x (1 - exit fee) + pending x rate x (1 - queue fee)
    ///         + claimable - expected debt. Exit fee = instant redeem rate if instant redeem is usable, else the queue rate.
    ///         Returns 0 if debt is larger (the product absorbs the loss).
    function totalAssets() public view returns (uint256) {
        (uint32 ir, ) = vault.fees(FEE_INSTANT);
        (uint32 qr, ) = vault.fees(FEE_QUEUE);
        uint32 exitPpm = maxInstantFeePpm != 0 && ir <= maxInstantFeePpm ? ir : qr;
        uint256 v = assetToken.balanceOf(address(this))
            + _net(vault.convertToAssets(collateral() + share.balanceOf(address(this))), exitPpm)
            + _net(vault.convertToAssets(vault.pendingRedeemRequest(0, address(this))), qr)
            + vault.maxWithdraw(address(this));
        uint256 d = debt();
        return v > d ? v - d : 0;
    }

    /// @notice A single asset position with net equity (totalAssets). Use collateral() and debt() for the breakdown.
    function assetPositions() external view returns (MsgCodec.AssetPosition[] memory pos) {
        uint256 amt = totalAssets();
        pos = new MsgCodec.AssetPosition[](1);
        pos[0] = MsgCodec.AssetPosition(address(assetToken), amt, 1e18, amt, true);
    }
}
