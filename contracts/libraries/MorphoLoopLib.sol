// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.28;

import { IMorpho, Id, MarketParams, Market, Position } from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import { IIrm } from "@morpho-org/morpho-blue/src/interfaces/IIrm.sol";
import { IOracle } from "@morpho-org/morpho-blue/src/interfaces/IOracle.sol";
import { MathLib, WAD } from "@morpho-org/morpho-blue/src/libraries/MathLib.sol";
import { SharesMathLib } from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";
import { MarketParamsLib } from "@morpho-org/morpho-blue/src/libraries/MarketParamsLib.sol";
import { ORACLE_PRICE_SCALE } from "@morpho-org/morpho-blue/src/libraries/ConstantsLib.sol";
import { MorphoBalancesLib } from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";

/// @title  MorphoLoopLib - Morpho Blue calculations for NestMorphoLoopAdapter (built on MathLib, SharesMathLib, MorphoBalancesLib)
/// @notice Separately deployed and linked external library. The adapter calls it via DELEGATECALL, so address(this) is the
///         adapter and `mp` is the market in adapter storage. The position owner is always address(this).
///         All functions are view; the adapter performs state changes.
library MorphoLoopLib {
    using MathLib for uint256;
    using SharesMathLib for uint256;
    using MarketParamsLib for MarketParams;
    using MorphoBalancesLib for IMorpho;

    uint256 internal constant YEAR = 365 days;

    /// @notice Returns (borrow shares, collateral).
    function position(IMorpho morpho, MarketParams storage mp) public view returns (uint256 bs, uint256 coll) {
        MarketParams memory m = mp;
        Position memory p = morpho.position(m.id(), address(this));
        (bs, coll) = (p.borrowShares, p.collateral);
    }

    /// @notice Expected debt including interest since the last accrue (rounded up using expectedMarketBalances totals).
    ///         Borrow shares are read via position(), not MorphoLib.borrowShares (extSloads).
    function debt(IMorpho morpho, MarketParams storage mp) public view returns (uint256) {
        MarketParams memory m = mp;
        uint256 bs = morpho.position(m.id(), address(this)).borrowShares;
        if (bs == 0) return 0;
        (, , uint256 tba, uint256 tbs) = morpho.expectedMarketBalances(m);
        return bs.toAssetsUp(tba, tbs);
    }

    /// @notice Collateral value at the Morpho oracle price, in loan-asset units, rounded down. This is the liquidation basis.
    function collateralValue(IMorpho morpho, MarketParams storage mp) public view returns (uint256) {
        (, uint256 coll) = position(morpho, mp);
        return coll.mulDivDown(IOracle(mp.oracle).price(), ORACLE_PRICE_SCALE);
    }

    /// @notice Debt / collateral oracle value (WAD, rounded down). Returns max uint if there is debt but no collateral.
    function ltv(IMorpho morpho, MarketParams storage mp) public view returns (uint256) {
        uint256 d = debt(morpho, mp);
        if (d == 0) return 0;
        uint256 cv = collateralValue(morpho, mp);
        return cv == 0 ? type(uint256).max : d.wDivDown(cv);
    }

    /// @notice Collateral that can be withdrawn without repaying debt while keeping LTV <= maxLtv (required collateral rounded up).
    function headroom(IMorpho morpho, MarketParams storage mp, uint256 maxLtv) external view returns (uint256) {
        (, uint256 c) = position(morpho, mp);
        uint256 d = debt(morpho, mp);
        if (d == 0) return c;
        uint256 minColl = d.wDivUp(maxLtv).mulDivUp(ORACLE_PRICE_SCALE, IOracle(mp.oracle).price());
        return c > minColl ? c - minColl : 0;
    }

    /// @notice Market borrow APR in bps: IRM borrowRateView x 1 year. Zero if the market has no IRM.
    function borrowAprBps(IMorpho morpho, MarketParams storage mp) external view returns (uint256) {
        MarketParams memory m = mp;
        if (m.irm == address(0)) return 0;
        return IIrm(m.irm).borrowRateView(m, morpho.market(m.id())) * YEAR * 1e4 / WAD;
    }

    /// @notice Flash amount (additional borrow) needed to reach LTV t: F = (t x (collateral value + idle) - debt) / (1 - t),
    ///         capped at the market's remaining liquidity. Approximates 1 deposited asset = 1 asset at the oracle price;
    ///         the adapter's post-checks catch any deviation.
    function flashFor(IMorpho morpho, MarketParams storage mp, uint256 idle, uint256 t) external view returns (uint256 f) {
        uint256 want = (collateralValue(morpho, mp) + idle).wMulDown(t);
        uint256 d = debt(morpho, mp);
        if (want <= d) return 0;
        f = (want - d).mulDivDown(WAD, WAD - t);
        MarketParams memory m = mp;
        Market memory mk = morpho.market(m.id());
        uint256 liq = mk.totalSupplyAssets - mk.totalBorrowAssets;
        if (f > liq) f = liq;
    }

    /// @notice Borrow shares to repay assets, rounded up using market totals right after accrue (the amount repay will pull).
    function borrowAssetsUp(IMorpho morpho, MarketParams storage mp, uint256 shares) public view returns (uint256) {
        MarketParams memory m = mp;
        Market memory mk = morpho.market(m.id());
        return shares.toAssetsUp(mk.totalBorrowAssets, mk.totalBorrowShares);
    }

    /// @notice For repaying r assets of debt: the borrow shares (rounded down; all shares if r >= d), the assets that
    ///         repayment pulls (rounded up), and current collateral. Uses market totals right after accrue.
    function repayFor(IMorpho morpho, MarketParams storage mp, uint256 r, uint256 d)
        external view returns (uint256 rs, uint256 f, uint256 coll)
    {
        uint256 bs;
        (bs, coll) = position(morpho, mp);
        MarketParams memory m = mp;
        Market memory mk = morpho.market(m.id());
        rs = r >= d ? bs : r.toSharesDown(mk.totalBorrowAssets, mk.totalBorrowShares);
        f = rs.toAssetsUp(mk.totalBorrowAssets, mk.totalBorrowShares);
    }
}
