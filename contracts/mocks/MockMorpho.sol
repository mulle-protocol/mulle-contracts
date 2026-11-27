// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { MarketParams, Market } from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import { IIrm } from "@morpho-org/morpho-blue/src/interfaces/IIrm.sol";
import { MathLib } from "@morpho-org/morpho-blue/src/libraries/MathLib.sol";
import { SharesMathLib } from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";

interface IFlashCallback { function onMorphoFlashLoan(uint256 assets, bytes calldata data) external; }
interface IPriceOracle { function price() external view returns (uint256); }
interface IRateVault { function convertToAssets(uint256 shares) external view returns (uint256); }

/// @title  MockMorpho
/// @notice Morpho Blue mock for tests and testnets (functions used by NestMorphoLoopAdapter, plus supply/withdraw).
///         Same as Morpho Blue: SharesMath with virtual shares, health check (collateral * price / 1e36 * LLTV >= debt),
///         flash loans with a callback to the caller only.
///         Interest: with an IRM, accrues before each operation (borrowRateView with a three-term Taylor expansion);
///         without one, simulated with addInterest.
///         Not implemented: liquidation, authorization, fees, IRM and LLTV allowlists for market creation.
contract MockMorpho {
    using SafeERC20 for IERC20;

    struct Position { uint256 supplyShares; uint128 borrowShares; uint128 collateral; }

    mapping(bytes32 => Market) internal _market;
    mapping(bytes32 => MarketParams) public idToMarketParams;
    mapping(bytes32 => mapping(address => Position)) public position;

    error NotOwnerOf();
    error Unhealthy();
    error NoLiquidity();
    error NoMarket();

    function _id(MarketParams calldata mp) internal pure returns (bytes32 id) {
        id = keccak256(abi.encode(mp));
    }

    function createMarket(MarketParams calldata mp) external {
        bytes32 id = _id(mp);
        require(_market[id].lastUpdate == 0, "exists");
        idToMarketParams[id] = mp;
        _market[id].lastUpdate = uint128(block.timestamp);
    }

    function market(bytes32 id) external view returns (Market memory) { return _market[id]; }

    function accrueInterest(MarketParams calldata mp) external { _accrue(mp); }

    function _accrue(MarketParams calldata mp) internal {
        Market storage m = _m(mp);
        uint256 dt = block.timestamp - m.lastUpdate;
        if (dt != 0 && mp.irm != address(0) && m.totalBorrowAssets != 0) {
            uint256 i = MathLib.wMulDown(m.totalBorrowAssets, MathLib.wTaylorCompounded(IIrm(mp.irm).borrowRateView(mp, m), dt));
            m.totalBorrowAssets += uint128(i);
            m.totalSupplyAssets += uint128(i);
        }
        m.lastUpdate = uint128(block.timestamp);
    }

    /// @notice Simulate interest: add the same amount to total borrow and total supply (borrower debt grows pro rata).
    function addInterest(bytes32 id, uint128 assets) external {
        _market[id].totalBorrowAssets += assets;
        _market[id].totalSupplyAssets += assets;
    }

    function supply(MarketParams calldata mp, uint256 assets, uint256, address onBehalf, bytes calldata) external returns (uint256, uint256 shares) {
        _accrue(mp);
        Market storage m = _m(mp);
        shares = SharesMathLib.toSharesDown(assets, m.totalSupplyAssets, m.totalSupplyShares);
        position[_id(mp)][onBehalf].supplyShares += shares;
        m.totalSupplyShares += uint128(shares);
        m.totalSupplyAssets += uint128(assets);
        IERC20(mp.loanToken).safeTransferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function withdraw(MarketParams calldata mp, uint256 assets, uint256, address onBehalf, address receiver) external returns (uint256, uint256 shares) {
        _accrue(mp);
        if (msg.sender != onBehalf) revert NotOwnerOf();
        Market storage m = _m(mp);
        shares = SharesMathLib.toSharesUp(assets, m.totalSupplyAssets, m.totalSupplyShares);
        position[_id(mp)][onBehalf].supplyShares -= shares;
        m.totalSupplyShares -= uint128(shares);
        m.totalSupplyAssets -= uint128(assets);
        if (m.totalBorrowAssets > m.totalSupplyAssets) revert NoLiquidity();
        IERC20(mp.loanToken).safeTransfer(receiver, assets);
        return (assets, shares);
    }

    function borrow(MarketParams calldata mp, uint256 assets, uint256, address onBehalf, address receiver) external returns (uint256, uint256 shares) {
        _accrue(mp);
        if (msg.sender != onBehalf) revert NotOwnerOf();
        bytes32 id = _id(mp);
        Market storage m = _m(mp);
        shares = SharesMathLib.toSharesUp(assets, m.totalBorrowAssets, m.totalBorrowShares);
        position[id][onBehalf].borrowShares += uint128(shares);
        m.totalBorrowShares += uint128(shares);
        m.totalBorrowAssets += uint128(assets);
        if (!_healthy(mp, id, onBehalf)) revert Unhealthy();
        if (m.totalBorrowAssets > m.totalSupplyAssets) revert NoLiquidity();
        IERC20(mp.loanToken).safeTransfer(receiver, assets);
        return (assets, shares);
    }

    function repay(MarketParams calldata mp, uint256 assets, uint256 shares, address onBehalf, bytes calldata) external returns (uint256, uint256) {
        _accrue(mp);
        Market storage m = _m(mp);
        if (assets > 0) shares = SharesMathLib.toSharesDown(assets, m.totalBorrowAssets, m.totalBorrowShares);
        else assets = SharesMathLib.toAssetsUp(shares, m.totalBorrowAssets, m.totalBorrowShares);
        position[_id(mp)][onBehalf].borrowShares -= uint128(shares);
        m.totalBorrowShares -= uint128(shares);
        m.totalBorrowAssets = uint128(m.totalBorrowAssets > assets ? m.totalBorrowAssets - assets : 0);
        IERC20(mp.loanToken).safeTransferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function supplyCollateral(MarketParams calldata mp, uint256 assets, address onBehalf, bytes calldata) external {
        _m(mp);
        position[_id(mp)][onBehalf].collateral += uint128(assets);
        IERC20(mp.collateralToken).safeTransferFrom(msg.sender, address(this), assets);
    }

    function withdrawCollateral(MarketParams calldata mp, uint256 assets, address onBehalf, address receiver) external {
        _accrue(mp);
        if (msg.sender != onBehalf) revert NotOwnerOf();
        _m(mp);
        bytes32 id = _id(mp);
        position[id][onBehalf].collateral -= uint128(assets);
        if (!_healthy(mp, id, onBehalf)) revert Unhealthy();
        IERC20(mp.collateralToken).safeTransfer(receiver, assets);
    }

    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        require(assets != 0, "zero");
        IERC20(token).safeTransfer(msg.sender, assets);
        IFlashCallback(msg.sender).onMorphoFlashLoan(assets, data);
        IERC20(token).safeTransferFrom(msg.sender, address(this), assets);
    }

    function _m(MarketParams calldata mp) internal view returns (Market storage m) {
        m = _market[_id(mp)];
        if (m.lastUpdate == 0) revert NoMarket();
    }

    function _healthy(MarketParams calldata mp, bytes32 id, address user) internal view returns (bool) {
        Position memory p = position[id][user];
        if (p.borrowShares == 0) return true;
        Market memory m = _market[id];
        uint256 borrowed = SharesMathLib.toAssetsUp(p.borrowShares, m.totalBorrowAssets, m.totalBorrowShares);
        uint256 maxBorrow = Math.mulDiv(Math.mulDiv(p.collateral, IPriceOracle(mp.oracle).price(), 1e36), mp.lltv, 1e18);
        return maxBorrow >= borrowed;
    }
}

/// @title  MockVaultRateOracle
/// @notice Returns the vault exchange rate in Morpho oracle format (price * 1e36), for MockNestVault.
///         The owner can scale it in bps to test oracle/vault divergence (default 10_000 = equal).
contract MockVaultRateOracle {
    IRateVault public immutable vault;
    address public immutable owner;
    uint256 public bps = 10_000;

    constructor(address vault_) { vault = IRateVault(vault_); owner = msg.sender; }

    function setBps(uint256 b) external { require(msg.sender == owner, "owner"); bps = b; }

    /// @dev Price of one share unit scaled by 1e36; decimal differences are already included in the vault conversion.
    function price() external view returns (uint256) { return vault.convertToAssets(1e36) * bps / 10_000; }
}

/// @title  MockCurveIrm
/// @notice IRM with Morpho AdaptiveCurveIrm's curve (target utilization 0.9, steepness 4) and a fixed rateAtTarget.
///         In the real IRM rateAtTarget adapts over time; here the owner sets it with setRateAtTarget.
contract MockCurveIrm {
    int256 internal constant WAD = 1e18;
    int256 internal constant TARGET = 0.9e18;
    int256 public rate; // per second (WAD)
    address public immutable owner = msg.sender;

    function setRateAtTarget(int256 r) external { require(msg.sender == owner, "owner"); rate = r; }
    function rateAtTarget(bytes32) external view returns (int256) { return rate; }

    function borrowRateView(MarketParams memory, Market memory m) external view returns (uint256) {
        int256 u = m.totalSupplyAssets == 0 ? int256(0) : int256(uint256(m.totalBorrowAssets) * 1e18 / m.totalSupplyAssets);
        int256 err = (u - TARGET) * WAD / (u > TARGET ? WAD - TARGET : TARGET);
        int256 coeff = err < 0 ? WAD - WAD / 4 : 3 * WAD;
        return uint256((coeff * err / WAD + WAD) * rate / WAD);
    }
}
