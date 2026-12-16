// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  ITrancheSystemU
/// @notice Hub chain TrancheSystem universal precompile (0x…0600).
///         Addresses on other chains (vault, asset, shares, adapter, borrower, collateral NFT, manager) are bytes32.
///         Hub-local addresses (ValuationInput.base_asset, valuation_address) are plain addresses.
///         Tests check the selectors against the documented values.
/// @dev    An EVM address is encoded as bytes32(uint256(uint160(a))) (Addr32.from). Enums are uint8:
///         tranche_type 0=Junior 1=Senior; source_type 0=OffchainSource 1=OnchainSource; action 0=Add 1=Remove 2=Update.
interface ITrancheSystemU {
    struct VaultInput { uint64 chain_id; bytes32 vault_address; }
    struct CollateralInput { uint64 chain_id; bytes32 nft_contract; uint256 nft_token_id; }
    struct AdapterInput { uint8 source_type; bytes32 source_address; uint16 weightBps; bytes32 borrower; CollateralInput[] collaterals; }
    struct ValuationInput {
        address base_asset;
        address valuation_address;
        uint64 settlement_start_timestamp;
        uint64 settlement_length_secs;
        uint64 settlement_offset_secs;
    }
    struct TrancheInput { uint8 tranche_type; uint256 apr; VaultInput vault; bytes32 asset; bytes32 shares; uint8 priority; }
    struct MultichainAdapterInput { bytes32 adapter_address; uint64 chain_id; uint16 weightBps; AdapterInput[] adapters; }
    struct MultichainTrancheManagerInput { uint64 chain_id; bytes32 tranche_manager_address; }
    struct AdaptersByChain { uint64 chain_id; AdapterInput[] adapters; }

    function create_product(
        uint64 product_id,
        ValuationInput calldata valuation,
        TrancheInput[] calldata tranches,
        MultichainAdapterInput[] calldata multichain_adapters,
        MultichainTrancheManagerInput[] calldata multichain_tranche_managers
    ) external;
    /// @dev Permissionless products (id prefix 3 single-chain, 4 multichain). Callable only by the ProductFactory
    ///      (set by root via set_product_factory). product_admin cannot be zero or the factory itself
    ///      (selector 0x6ad7d1eb). create_product is only for curated products (prefix 1 and 2).
    function create_product_permissionless(
        uint64 product_id,
        address product_admin,
        ValuationInput calldata valuation,
        TrancheInput[] calldata tranches,
        MultichainAdapterInput[] calldata multichain_adapters,
        MultichainTrancheManagerInput[] calldata multichain_tranche_managers
    ) external;
    function set_tranche(uint64 product_id, uint8 action, TrancheInput calldata tranche) external;
    function set_adapters(uint64 product_id, bytes32 parent_adapter_address, uint64 parent_chain_id, AdapterInput[] calldata adapters) external;
    function set_multichain_adapters(uint64 product_id, MultichainAdapterInput[] calldata multichain_adapters) external;
    /// @dev Replaces the whole list (not a delta). Reverts if it includes the hub chain_id.
    function set_multichain_tranche_managers(uint64 product_id, MultichainTrancheManagerInput[] calldata managers) external;

    function get_product(uint64 product_id) external view
        returns (address base_asset, address valuation, uint64 settlement_start_timestamp, uint64 settlement_length_secs, uint64 settlement_offset_secs);
    /// @dev Sorted by priority (0 = highest = senior).
    function get_tranches(uint64 product_id) external view returns (TrancheInput[] memory);
    function get_multichain_adapters(uint64 product_id) external view returns (MultichainAdapterInput[] memory);
    function get_multichain_tranche_managers(uint64 product_id) external view returns (MultichainTrancheManagerInput[] memory);
    function get_adapters(uint64 product_id) external view returns (AdaptersByChain[] memory adapters_by_chain);
    /// @dev Single global value, not per product. Zero address if unset.
    function get_orchestrator() external view returns (address orchestrator);
}
