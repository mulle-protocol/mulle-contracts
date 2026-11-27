// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MockYieldAdapter } from "./MockYieldAdapter.sol";
import { SettleMode } from "../interfaces/IAdapter.sol";
import { MsgCodec } from "../MsgCodec.sol";

/// @title  MirrorYieldAdapter
/// @notice Mock yield source for testnets: MockYieldAdapter plus interest at a configurable APR.
///         totalAssets = held balance + accrued interest + interest since the last checkpoint.
///         Before every supply, withdrawal and claim, interest up to that point is checkpointed using the balance of
///         that period, so a withdrawal does not reduce interest already accrued. With apr = 0 it reports the plain
///         balance, which keeps local tests deterministic; enable interest with setApr.
///         Interest is a valuation only (no tokens are minted). Withdrawals above principal (full redemption) are
///         paid from the reserve funded with fundInterest.
contract MirrorYieldAdapter is MockYieldAdapter {
    using SafeERC20 for IERC20;

    uint256 internal constant WAD_ = 1e18;
    uint256 internal constant YEAR_ = 365 days;

    uint256 public aprWad;          // annual rate in WAD (5% = 0.05e18)
    uint256 public accruedInterest; // interest fixed by checkpoints so far (not backed by tokens)
    uint64  public lastAccrue;      // time of the last checkpoint

    constructor() {
        _disableInitializers(); // use only behind Proxy1967
    }

    function initialize(address asset_) public override initializer {
        super.initialize(asset_);
        lastAccrue = uint64(block.timestamp);
    }

    /// @dev Interest reserve: separate USDC used to pay out interest (not part of the valuation).
    ///      Stored in a fixed slot because NamedMockAdapter.displayName follows this contract's storage, so a new
    ///      regular state variable would shift slots in existing proxies.
    bytes32 private constant RESERVE_SLOT = 0x12681221f0099750439a4d87efeb96ac2a29b8de1afb7d8464449f5bfdb61d43;

    event InterestFunded(address indexed from, uint256 amount);
    event InterestPaid(uint256 amount);

    function interestReserve() public view returns (uint256 r) {
        bytes32 s = RESERVE_SLOT;
        assembly { r := sload(s) }
    }

    function _setReserve(uint256 r) internal {
        bytes32 s = RESERVE_SLOT;
        assembly { sstore(s, r) }
    }

    /// @notice Fund the interest reserve, which covers withdrawals above principal. Does not change the valuation.
    function fundInterest(uint256 amount) external {
        assetToken.safeTransferFrom(msg.sender, address(this), amount);
        _setReserve(interestReserve() + amount);
        emit InterestFunded(msg.sender, amount);
    }

    /// @dev Principal balance excluding the reserve; the base for interest and valuation.
    function _principal() internal view returns (uint256) {
        return assetToken.balanceOf(address(this)) - interestReserve();
    }

    /// @dev The part of a withdrawal above principal is an interest payment and is deducted from both the reserve
    ///      and accruedInterest. Reverts if the reserve is insufficient.
    function _payInterest(uint256 assets) internal {
        uint256 p = _principal();
        if (assets <= p) return;
        uint256 i = assets - p;
        require(i <= accruedInterest, "Mirror: exceeds assets");
        require(i <= interestReserve(), "Mirror: interest reserve short");
        accruedInterest -= i;
        _setReserve(interestReserve() - i);
        emit InterestPaid(i);
    }

    /// @dev Accrues interest since the last checkpoint on the current balance and updates the timestamp.
    ///      Must run before any balance change so the balance used is the principal held during that period.
    function _checkpoint() internal {
        uint256 dt = _elapsed();
        if (dt > 0 && aprWad > 0) {
            accruedInterest += (_principal() * aprWad * dt) / (WAD_ * YEAR_);
        }
        lastAccrue = uint64(block.timestamp);
    }

    /// @notice Set the APR. Interest so far is checkpointed first; the new rate is not applied retroactively.
    function setApr(uint256 aprWad_) external {
        _checkpoint();
        aprWad = aprWad_;
    }

    function requestSupply(uint256 assets, bytes32 requestId, address user, address vault) public override returns (uint256 id, SettleMode mode) {
        _checkpoint(); // accrue on the pre-deposit balance; new principal earns from now
        return super.requestSupply(assets, requestId, user, vault);
    }

    function requestWithdraw(uint256 assets, bytes32 requestId, address user, address vault) public override returns (uint256 id, SettleMode mode, uint256 realized) {
        _checkpoint(); // accrue on the pre-withdrawal balance
        if (withdrawMode == SettleMode.SYNC) _payInterest(assets);
        return super.requestWithdraw(assets, requestId, user, vault);
    }

    function claim(uint256 id) public override returns (uint256) {
        _checkpoint(); // accrue before the ASYNC claim transfer
        P storage p = pend[id];
        if (p.kind == 2 && p.ready && !p.claimed) _payInterest(p.amount);
        return super.claim(id);
    }

    /// @dev Returns 0 if block.timestamp is before lastAccrue. Some RPCs estimate gas on pending state with the previous
    ///      block's timestamp; without this the subtraction underflows and gas estimation of receiveCctp fails.
    function _elapsed() internal view returns (uint256) {
        return block.timestamp > lastAccrue ? block.timestamp - lastAccrue : 0;
    }

    function totalAssets() external view override returns (uint256) {
        return _totalAssets();
    }

    function _totalAssets() internal view returns (uint256) {
        uint256 bal = _principal();
        if (aprWad == 0) return bal + accruedInterest;
        uint256 dt = _elapsed();
        uint256 pending = (bal * aprWad * dt) / (WAD_ * YEAR_); // interest since the last checkpoint
        return bal + accruedInterest + pending;
    }

    /// @notice Target of MultichainAdapter.pokeAdapters. Checkpoints interest. NAV is unchanged because totalAssets
    ///         already includes unaccrued interest; this exists so the poke call does not revert.
    function rebalance() external { _checkpoint(); }

    /// @notice IMultiAssetAdapter: same result as the MultichainAdapter fallback (one base asset, priceUsd = 1e18,
    ///         counted). Implemented so the try in adapterValuations does not fall into its catch branch.
    function assetPositions() external view returns (MsgCodec.AssetPosition[] memory pos) {
        uint256 amt = _totalAssets();
        pos = new MsgCodec.AssetPosition[](1);
        pos[0] = MsgCodec.AssetPosition(address(assetToken), amt, 1e18, amt, true);
    }
}
