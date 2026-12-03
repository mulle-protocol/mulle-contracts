// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  IInvestmentsV2
/// @notice Write and read functions of the hub chain's Investments v2 precompile (0x…0301).
///         Addresses on other chains (vault, investor, allocation adapter, valuation adapter, asset) are bytes32.
///         Only the product's registered Valuation can write. There is a single global Valuation, so this check does
///         not separate products; the Valuation code must write under the correct productId.
///         Tests check the selectors against the documented values.
interface IInvestmentsV2 {
    struct Allocation { bytes32 adapter_address; uint64 adapter_chain_id; uint256 amount; }
    struct InvestmentApprovalInput { bytes32 request_id; Allocation[] allocations; uint256 receivable_amount; }
    struct AssetPosition { bytes32 asset; uint256 amount; uint256 priceUsd; uint256 usdValue; bool counted; }
    struct AdapterValuation {
        uint64 chainId;
        bytes32 adapter;
        uint256 epochId;
        uint64 valuationCutoff;
        uint256 principal;
        AssetPosition[] positions;
    }
    /// @dev One entry per vault. Entries of the same logical tranche have the same share_price.
    struct TrancheSettle {
        uint64 vault_chain_id;
        bytes32 vault_address;
        uint256 tranche_nav;
        uint256 share_price;
        uint256 units_outstanding;
        uint256 principal;
    }
    struct VaultInput { uint64 chain_id; bytes32 vault_address; }

    /// @dev order_type: 1 = deposit, 0 = redeem.
    function record_investment_request(
        uint64 product_id, bytes32 request_id, uint256 settlement_id,
        uint64 vault_chain_id, bytes32 vault_address, bytes32 investor_address,
        uint256 amount, uint8 order_type
    ) external;
    /// @dev Closes a request returned instead of approved (pending -> refunded, get_request status 2); selector 0x95461b78.
    ///      Callable only by the product's Valuation. Reverts with RequestNotFound for an unknown, approved or already
    ///      refunded id.
    function record_investment_refund(uint64 product_id, bytes32 request_id) external;
    function record_investment_approval(
        uint64 product_id, bytes32 request_id, uint256 settlement_id,
        Allocation[] calldata allocations, uint256 receivable_amount
    ) external;
    /// @dev Atomic: if any entry fails, the whole batch reverts. At most 1,000 approvals.
    function record_investment_approvals(uint64 product_id, uint256 settlement_id, InvestmentApprovalInput[] calldata approvals) external;
    /// @dev Allowed once per settlement_id. Callers should treat a failure as non-fatal.
    function record_adapter_valuations(uint64 product_id, uint256 settlement_id, AdapterValuation[] calldata valuations) external;
    function record_settlement(
        uint64 product_id, uint256 settlement_id, TrancheSettle[] calldata tranches,
        uint256 pending_deposit_assets, uint256 product_nav
    ) external;

    function get_settlement_id(uint64 product_id) external view returns (uint256);
    function get_tranche_state(uint64 product_id, VaultInput calldata tranche)
        external view returns (uint256 units_outstanding, uint256 principal);
    function get_pending_deposit_assets(uint64 product_id) external view returns (uint256);
}
