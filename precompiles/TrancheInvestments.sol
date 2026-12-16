// SPDX-License-Identifier: GPL-3.0-only
pragma solidity >=0.8.0;

/**
 * @title Investments v2 Precompile Interface
 * @notice Ledger of a product's requests, approvals and settlements. Writes come only from the
 *         product's registered Valuation contract (`valuation.address` set at `create_product` on
 *         TrancheSystem), which makes every pricing and allocation decision; this precompile
 *         only records them. Reads are open.
 *
 * Address: 0x0000000000000000000000000000000000000301
 */
interface InvestmentsV2 {
    /// @dev One slice of a request's approval: `amount` was allocated to the
    ///      MultichainAdapter identified by (`adapter_address`, `adapter_chain_id`).
    struct Allocation {
        bytes32 adapter_address;
        uint64 adapter_chain_id;
        uint256 amount;
    }

    /// @dev One entry of record_investment_approvals' batch input — the fields
    ///      record_investment_approval takes per call.
    /// @param request_id        The pending request being approved
    /// @param allocations       Per-Adapter allocation breakdown of the request's amount
    /// @param receivable_amount Finalized receivable amount for the investor — shares
    ///                          (deposit) or assets (redeem), per the request's order_type
    struct InvestmentApprovalInput {
        bytes32 request_id;
        Allocation[] allocations;
        uint256 receivable_amount;
    }

    /// @dev Adapter-level NAV breakdown for one settlement — one entry per Adapter of a product.
    /// @param chainId         Chain ID the adapter lives on; (chainId, adapter) identifies the adapter
    /// @param adapter         Adapter contract address on that chain
    /// @param epochId         Adapter's own epoch/settlement counter
    /// @param valuationCutoff Timestamp the valuation was struck as of
    /// @param principal       Cumulative principal deployed into this adapter
    /// @param positions       Per-asset breakdown of this adapter's current holdings
    struct AdapterValuation {
        uint64 chainId;
        bytes32 adapter;
        uint256 epochId;
        uint64 valuationCutoff;
        uint256 principal;
        AssetPosition[] positions;
    }

    /// @param asset    Asset's token address on `chainId`
    /// @param amount   Held amount, in `asset`'s own decimals
    /// @param priceUsd Price at valuation time, 1e18 fixed-point (from the Adapter's own NAV oracle)
    /// @param usdValue `amount * priceUsd`
    /// @param counted  Whether this position counts toward the adapter's NAV (pre-swap reward
    ///                 tokens are `false`)
    struct AssetPosition {
        bytes32 asset;
        uint256 amount;
        uint256 priceUsd;
        uint256 usdValue;
        bool counted;
    }

    /// @param chain_id      Chain ID where the tranche's vault is deployed
    /// @param vault_address Vault address identifying the tranche, as bytes32 (EVM addresses left-padded)
    struct VaultInput {
        uint64 chain_id;
        bytes32 vault_address;
    }

    /// @dev Post-waterfall settlement result for one tranche.
    /// @param vault_chain_id     Chain ID where the tranche's vault is deployed
    /// @param vault_address      Vault address identifying the tranche, as bytes32 (EVM addresses left-padded)
    /// @param tranche_nav        This tranche's NAV after the waterfall, in the product's base asset
    /// @param share_price        Tranche share price, 1e18 fixed-point
    /// @param units_outstanding  Tranche share total supply after this settlement
    /// @param principal          Senior principal claim; zero for Junior
    struct TrancheSettle {
        uint64 vault_chain_id;
        bytes32 vault_address;
        uint256 tranche_nav;
        uint256 share_price;
        uint256 units_outstanding;
        uint256 principal;
    }

    /// @dev One chain's share prices and NAVs in get_last_settlement's response. Tranche
    ///      priority is per chain, so the arrays are grouped by chain.
    /// @param chain_id      The chain this entry's tranches are on
    /// @param share_prices  That chain's tranches' share prices, in that chain's priority order
    ///                      (see TrancheSystem's get_tranches)
    /// @param tranche_navs  That chain's tranches' NAVs, same order as share_prices
    struct ChainSettlement {
        uint64 chain_id;
        uint256[] share_prices;
        uint256[] tranche_navs;
    }

    /// @dev One entry of get_settlement_states: get_settlement_state's result with its settlement_id.
    /// @param settlement_id          The settlement this entry is for
    /// @param tranches               Per-tranche breakdown, one entry per tranche settled
    /// @param pending_deposit_assets Product-level pending deposit total as of this settlement
    /// @param product_nav            Product's finalized aggregate NAV as of this settlement
    /// @param recorded_at            Hub block number when this settlement was recorded
    /// @param timestamp              Hub timestamp (ms since Unix epoch) at recorded_at
    struct SettlementStateEntry {
        uint256 settlement_id;
        TrancheSettle[] tranches;
        uint256 pending_deposit_assets;
        uint256 product_nav;
        uint256 recorded_at;
        uint256 timestamp;
    }

    /// @dev One entry of get_settlement_adapter_valuations: get_adapter_valuations' result with
    ///      its settlement_id.
    /// @param settlement_id The settlement this entry is for
    /// @param valuations    Per-Adapter NAV breakdown for this settlement, one entry per Adapter
    struct AdapterValuationsEntry {
        uint256 settlement_id;
        AdapterValuation[] valuations;
    }

    event InvestmentRequested(
        uint64 product_id,
        bytes32 request_id,
        uint256 settlement_id,
        uint64 vault_chain_id,
        bytes32 vault_address,
        bytes32 investor_address,
        uint256 amount,
        uint8 order_type
    );
    event InvestmentApproved(
        uint64 product_id,
        bytes32 request_id,
        uint256 settlement_id,
        Allocation[] allocations,
        uint256 receivable_amount
    );
    event AdapterValuationsRecorded(
        uint64 product_id,
        uint256 settlement_id,
        AdapterValuation[] valuations
    );
    event TrancheSettlementRecorded(
        uint64 product_id,
        uint256 settlement_id,
        uint256 pending_deposit_assets,
        uint256 product_nav
    );
    event InvestmentRefunded(uint64 product_id, bytes32 request_id);

    /**
     * @notice Record a pending deposit or redeem request as it arrives at the Valuation
     *         contract, before any allocation.
     * @dev Valuation only (`msg.sender` must be the product's registered Valuation address).
     *      Emits InvestmentRequested.
     * @param product_id       The product this request belongs to
     * @param request_id       Unique request identifier, generated by the TrancheManager at request time
     * @param settlement_id    Valuation's settlement cycle at request time
     * @param vault_chain_id   Chain ID where the tranche vault is deployed
     * @param vault_address    Vault address on that chain, as bytes32 (EVM addresses left-padded)
     * @param investor_address Investor address on that chain
     * @param amount           Full requested deposit/redeem amount (18 decimals, before allocation)
     * @param order_type       0 = redeem, 1 = deposit
     */
    function record_investment_request(
        uint64 product_id,
        bytes32 request_id,
        uint256 settlement_id,
        uint64 vault_chain_id,
        bytes32 vault_address,
        bytes32 investor_address,
        uint256 amount,
        uint8 order_type
    ) external;

    /**
     * @notice Record a pending request's full approval: how it was allocated across Adapters and
     *         what the investor can receive.
     * @dev Valuation only. Called once per request_id with the full allocation breakdown; the sum
     *      of `allocations[i].amount` is expected to equal the request's amount (a reserve portion
     *      is an explicit entry, not omitted). `receivable_amount` is shares for a deposit request
     *      and assets for a redeem request, per the order_type recorded with the request.
     *      Moves the request from pending to approved. Emits InvestmentApproved.
     * @param product_id        The product this approval belongs to
     * @param request_id        The pending request being approved
     * @param settlement_id     Valuation's settlement cycle this approval settles in
     * @param allocations       Per-Adapter allocation breakdown of the request's amount
     * @param receivable_amount Finalized receivable amount — shares (deposit) or assets (redeem)
     */
    function record_investment_approval(
        uint64 product_id,
        bytes32 request_id,
        uint256 settlement_id,
        Allocation[] calldata allocations,
        uint256 receivable_amount
    ) external;

    /**
     * @notice Batch form of record_investment_approval: records every entry of `approvals`
     *         against the same (product_id, settlement_id) in one tx.
     * @dev Valuation only. Each entry does what record_investment_approval does. Atomic: if any
     *      entry fails the whole batch reverts. A request_id listed twice fails on its second
     *      occurrence (RequestNotFound). Emits one InvestmentApproved per entry.
     * @param product_id    The product these approvals belong to
     * @param settlement_id Valuation's settlement cycle these approvals settle in
     * @param approvals     One entry per request being approved
     */
    function record_investment_approvals(
        uint64 product_id,
        uint256 settlement_id,
        InvestmentApprovalInput[] calldata approvals
    ) external;

    /**
     * @notice Record the finalized per-Adapter NAV breakdown of a settlement.
     * @dev Valuation only. The aggregate total is recorded by record_settlement.
     *      Emits AdapterValuationsRecorded.
     * @param product_id     The product this settlement belongs to
     * @param settlement_id  Valuation's settlement cycle this breakdown belongs to
     * @param valuations     Per-Adapter NAV breakdown, one entry per Adapter
     */
    function record_adapter_valuations(
        uint64 product_id,
        uint256 settlement_id,
        AdapterValuation[] calldata valuations
    ) external;

    /**
     * @notice Record a settlement's post-waterfall result: each tranche's NAV, share price, units
     *         and principal, the product's pending deposit total, and its finalized aggregate NAV.
     * @dev Valuation only; at most once per (product_id, settlement_id). `product_nav` is the total
     *      across all of the product's sources that Valuation used for the waterfall; it is not
     *      checked against record_adapter_valuations' breakdown. Each settlement overwrites the
     *      tranches' units_outstanding and principal, and the next settlement reads them back.
     *      Emits TrancheSettlementRecorded.
     * @param product_id              The product this settlement belongs to
     * @param settlement_id           Valuation's settlement cycle this result belongs to
     * @param tranches                Post-waterfall result, one entry per tranche
     * @param pending_deposit_assets  Pending deposit amount as of this settlement, not yet in any
     *                                tranche's units_outstanding
     * @param product_nav             Finalized total NAV across all sources for this settlement
     */
    function record_settlement(
        uint64 product_id,
        uint256 settlement_id,
        TrancheSettle[] calldata tranches,
        uint256 pending_deposit_assets,
        uint256 product_nav
    ) external;

    /**
     * @notice Record that a pending request was refunded to its investor instead of approved.
     * @dev Valuation only. The request leaves get_pending_requests and get_request returns
     *      status 2 for it. Reverts with RequestNotFound if `request_id` is not pending (unknown,
     *      approved or already refunded). Emits InvestmentRefunded.
     * @param product_id The product the request belongs to
     * @param request_id The pending request being refunded
     */
    function record_investment_refund(
        uint64 product_id,
        bytes32 request_id
    ) external;

    /**
     * @notice A product's current settlement_id — the value most recently passed to
     *         record_settlement.
     * @dev Valuation assigns settlement IDs, starting at 1. Zero means the product has never
     *      settled; the same sentinel applies wherever this interface returns a settlement_id.
     * @param product_id The product to look up
     */
    function get_settlement_id(
        uint64 product_id
    ) external view returns (uint256);

    /**
     * @notice Pending (unapproved) request IDs of a product recorded against one settlement
     *         cycle, with offset/limit pagination.
     * @param product_id    The product to look up
     * @param settlement_id Only requests recorded against this settlement cycle are returned
     * @param offset        Number of matching entries to skip
     * @param limit         Maximum number of entries to return
     */
    function get_pending_requests(
        uint64 product_id,
        uint256 settlement_id,
        uint256 offset,
        uint256 limit
    ) external view returns (bytes32[] memory request_ids);

    /**
     * @notice A single request's current state: pending, approved or refunded.
     * @dev Reverts if no request exists for `request_id`.
     * @param product_id The product the request belongs to
     * @param request_id The request to look up
     * @return investor           Investor address on the vault's chain
     * @return vault_chain_id     Chain ID of the tranche vault this request targets
     * @return vault              Vault address on that chain, as bytes32 (EVM addresses left-padded)
     * @return amount             Full requested amount (before allocation)
     * @return settlement_id      The request-time cycle while pending or once refunded, the approval-time
     *                            cycle once approved
     * @return order_type         0 = redeem, 1 = deposit
     * @return status             0 = pending, 1 = approved, 2 = refunded
     */
    function get_request(
        uint64 product_id,
        bytes32 request_id
    )
        external
        view
        returns (
            bytes32 investor,
            uint64 vault_chain_id,
            bytes32 vault,
            uint256 amount,
            uint256 settlement_id,
            uint8 order_type,
            uint8 status
        );

    /**
     * @notice A tranche's outstanding units and Senior principal claim as of the product's
     *         latest settlement.
     * @dev Reverts if the product has never settled or `tranche` was not in the latest settlement.
     * @param product_id The product the tranche belongs to
     * @param tranche    The tranche's vault
     * @return units_outstanding Tranche share total supply as of the latest settlement
     * @return principal         Senior principal claim (zero for Junior)
     */
    function get_tranche_state(
        uint64 product_id,
        VaultInput calldata tranche
    ) external view returns (uint256 units_outstanding, uint256 principal);

    /**
     * @notice A product's pending deposit total as of its latest settlement.
     * @dev Zero if the product has never settled; use get_settlement_id to tell that apart from
     *      a settlement with no pending deposits.
     * @param product_id The product to look up
     */
    function get_pending_deposit_assets(
        uint64 product_id
    ) external view returns (uint256);

    /**
     * @notice A product's latest settlement: its settlement_id, each tranche's share price and NAV
     *         grouped by chain, and the finalized aggregate NAV.
     * @dev Reverts if the product has never settled, or if a currently registered tranche is
     *      missing from the latest settlement. `chains` is ordered by ascending chain_id; within an
     *      entry, the arrays follow that chain's current tranche priority (TrancheSystem's
     *      get_tranches), not the order Valuation submitted.
     * @param product_id The product to look up
     */
    function get_last_settlement(
        uint64 product_id
    )
        external
        view
        returns (
            uint256 settlement_id,
            ChainSettlement[] memory chains,
            uint256 product_nav
        );

    /**
     * @notice Any recorded settlement of a product in full.
     * @dev Reverts if no settlement with this settlement_id was recorded for product_id.
     *      `tranches` is keyed by vault and not reordered by tranche priority (unlike
     *      get_last_settlement).
     * @param product_id    The product the settlement belongs to
     * @param settlement_id The settlement to look up
     * @return tranches               Per-tranche breakdown, one entry per tranche settled
     * @return pending_deposit_assets Product-level pending deposit total as of this settlement
     * @return product_nav            Product's finalized aggregate NAV as of this settlement
     * @return recorded_at            Hub block number when this settlement was recorded
     * @return timestamp              Hub timestamp (ms since Unix epoch) at recorded_at
     */
    function get_settlement_state(
        uint64 product_id,
        uint256 settlement_id
    )
        external
        view
        returns (
            TrancheSettle[] memory tranches,
            uint256 pending_deposit_assets,
            uint256 product_nav,
            uint256 recorded_at,
            uint256 timestamp
        );

    /**
     * @notice A product's recorded settlements, most recent first — many get_settlement_state
     *         calls in one eth_call.
     * @dev Walks settlement_id down from the latest to 1. An ID with nothing recorded is skipped
     *      (gas is still charged) and does not count toward offset/limit. limit must not exceed
     *      MAX_HISTORY_PAGE_SIZE (50; larger values revert). Returns an empty array if the product
     *      has never settled or offset walks past settlement_id 1.
     * @param product_id The product to look up
     * @param offset     How many of the most recent recorded settlements to skip
     * @param limit      Max entries to return, at most MAX_HISTORY_PAGE_SIZE
     * @return entries Up to limit settlements, most recent first
     * @return total   The product's latest settlement_id (0 if never settled) — an upper bound,
     *                 not a count of entries
     */
    function get_settlement_states(
        uint64 product_id,
        uint256 offset,
        uint256 limit
    )
        external
        view
        returns (SettlementStateEntry[] memory entries, uint256 total);

    /**
     * @notice One settlement's per-Adapter NAV breakdown, as recorded by record_adapter_valuations.
     * @dev Reverts if no Adapter valuations were recorded for (product_id, settlement_id).
     * @param product_id    The product the settlement belongs to
     * @param settlement_id The settlement to look up
     * @return valuations Per-Adapter NAV breakdown, one entry per Adapter
     */
    function get_adapter_valuations(
        uint64 product_id,
        uint256 settlement_id
    ) external view returns (AdapterValuation[] memory valuations);

    /**
     * @notice A product's per-Adapter NAV breakdowns across settlements, most recent first —
     *         many get_adapter_valuations calls in one eth_call.
     * @dev Same walk as get_settlement_states. A settlement_id without Adapter valuations is
     *      skipped (gas is still charged) and does not count toward offset/limit. limit must not
     *      exceed MAX_HISTORY_PAGE_SIZE (50; larger values revert). Returns an empty array if the
     *      product has never settled or offset walks past settlement_id 1.
     * @param product_id The product to look up
     * @param offset     How many of the most recent recorded entries to skip
     * @param limit      Max entries to return, at most MAX_HISTORY_PAGE_SIZE
     * @return entries Up to limit (settlement_id, valuations) pairs, most recent first
     * @return total   The product's latest settlement_id (0 if never settled) — an upper bound,
     *                 not a count of entries
     */
    function get_settlement_adapter_valuations(
        uint64 product_id,
        uint256 offset,
        uint256 limit
    )
        external
        view
        returns (AdapterValuationsEntry[] memory entries, uint256 total);

    /**
     * @notice A request's approval details.
     * @dev Reverts if no approval is recorded for `request_id`.
     * @param product_id The product the request belongs to
     * @param request_id The request to look up
     * @return settlement_id      Settlement cycle this approval settled in
     * @return receivable_amount  Finalized receivable amount for the investor
     * @return status             Always 1 (approved)
     */
    function get_approval(
        uint64 product_id,
        bytes32 request_id
    )
        external
        view
        returns (
            uint256 settlement_id,
            uint256 receivable_amount,
            uint8 status
        );
}
