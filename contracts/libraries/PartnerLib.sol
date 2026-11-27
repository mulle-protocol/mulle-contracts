// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ValuationStorage } from "../hub/diamond/ValuationStorage.sol";

/// @title  PartnerLib - stores partner holdings in the hub Valuation and computes per-round partner payouts
/// @notice External library to keep ResponseFacet under EIP-170. Holdings are each partner's PartnerShareToken supply,
///         reported by spokes in the last RESPONSE chunk as (partner, tranche, supply) rows.
library PartnerLib {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant UNITS_MASK = (uint256(1) << 248) - 1;

    event PartnerPayout(uint64 indexed productId, uint256 indexed settlementId, bytes32 indexed partner, uint256 shares, uint256 partnerValue, uint256 productNav);

    /// @notice Overwrites the partner report for chain c; partners missing from the report become 0. partners[i] pairs with
    ///         nums[4 + i] (the caller checks lengths). Row = tranche (upper 8 bits) | supply (lower 248 bits).
    ///         Rows are dropped if supply is 0, supply exceeds uint128 (keeps value math from overflowing), the tranche does
    ///         not exist, or it is a second row for the same (partner, tranche).
    function store(ValuationStorage.Product storage P, uint64 c, bytes32[] memory partners, uint256[] memory nums) public {
        uint8 tc = P.trancheCount;
        bytes32[] storage list = P.partnersOf[c];
        for (uint256 i = 0; i < list.length; i++) for (uint8 t = 0; t < tc; t++) delete P.partnerUnitsOf[c][list[i]][t];
        delete P.partnersOf[c];
        for (uint256 i = 0; i < partners.length; i++) {
            uint8 t = uint8(nums[4 + i] >> 248);
            uint256 units = nums[4 + i] & UNITS_MASK;
            mapping(uint8 => uint256) storage u = P.partnerUnitsOf[c][partners[i]];
            if (units == 0 || units > type(uint128).max || t >= tc || u[t] != 0) continue;
            bool listed;
            for (uint8 x = 0; x < tc && !listed; x++) listed = u[x] != 0;
            if (!listed) list.push(partners[i]);
            u[t] = units;
        }
    }

    /// @notice Fixes this round's per-partner payout amounts and writes them to FeeMint (carried in FINALIZE chunk 0 to the
    ///         fee chain). Partner value = sum over chains and tranches of (supply x settle price before fee mint).
    ///         Payout = fee shares x partner value / product NAV x partner rate, capped by the partner's per-round cap.
    ///         Total payouts never exceed the curator portion (curatorShares); if they would, earlier partners are filled first.
    ///         Fee shares = this round's total JR fee mint (curator portion + protocol portion in m.packed).
    /// @param px per-tranche settle price before fee mint (WAD)
    function payouts(ValuationStorage.Product storage P, ValuationStorage.FeeMint storage m, uint64 pid, uint256[] memory px) public {
        uint256 left = uint128(m.packed); // amount going to the curator recipient; upper bound on total payouts
        uint256 feeShares = left + (m.packed >> 128);
        uint256 nav; // fee mint does not change NAV: post-mint price x post-mint units
        for (uint8 t = 0; t < P.trancheCount; t++) nav += P.tr[t].settlePrice * P.tr[t].units / WAD;
        if (nav == 0) return;
        (bytes32[] memory ps, uint256[] memory value, uint256 n) = _values(P, px);
        for (uint256 k = 0; k < n && left > 0; k++) {
            uint256 v = value[k] < nav ? value[k] : nav; // even if the report exceeds product NAV, the cap is the whole fee
            uint256 pay = feeShares * v * P.partnerRateBps[ps[k]] / (nav * BPS); // single division to avoid rounding down twice on small amounts
            uint256 cap = P.partnerRoundCap[ps[k]];
            if (pay > cap) pay = cap;
            if (pay > left) pay = left;
            if (pay == 0) continue;
            left -= pay;
            m.payoutPartners.push(ps[k]);
            m.payouts.push(pay);
            emit PartnerPayout(pid, P.settlementId, ps[k], pay, v, nav);
        }
    }

    /// @dev Aggregates all chain reports into per-partner value: ps[0..n) are partners, value[k] is partner k's value.
    function _values(ValuationStorage.Product storage P, uint256[] memory px) private view returns (bytes32[] memory ps, uint256[] memory value, uint256 n) {
        uint256 max;
        for (uint256 i = 0; i < P.chains.length; i++) max += P.partnersOf[P.chains[i].chainId].length;
        ps = new bytes32[](max);
        value = new uint256[](max);
        for (uint256 i = 0; i < P.chains.length; i++) {
            uint64 c = P.chains[i].chainId;
            bytes32[] storage list = P.partnersOf[c];
            for (uint256 j = 0; j < list.length; j++) {
                uint256 k;
                while (k < n && ps[k] != list[j]) k++;
                if (k == n) ps[n++] = list[j];
                for (uint8 t = 0; t < px.length; t++) value[k] += P.partnerUnitsOf[c][list[j]][t] * px[t] / WAD;
            }
        }
    }
}
