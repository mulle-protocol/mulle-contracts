// SPDX-License-Identifier: GPL-3.0-only
pragma solidity >=0.8.0;

/**
 * @title Tranche System Precompile Interface
 * @notice Product, tranche and adapter configuration. A product can be backed by several yield
 *         sources (Adapters) at once and is priced by one Valuation contract registered per product.
 *
 * Tranches
 *   - A tranche is identified by its ERC-7540 vault (`VaultInput`: chain_id, vault_address), not by
 *     `tranche_type`. `TrancheInput.apr` applies only to Senior (fixed APR); Junior receives the
 *     residual yield after the waterfall.
 *   - A vault is bound to the first product that registers it, permanently: after a Remove only
 *     the same product may add it again.
 *   - `priority` is a 0-indexed order per chain (0 = paid first within that chain's waterfall).
 *     Tranches on different chains do not compete and may share a priority; two on the same chain
 *     may not. Setting an occupied priority inserts and shifts the rest of that chain down by one.
 *   - Per chain: every Senior precedes every Junior, at most one Junior, at least one Senior while
 *     the chain has any tranche, and no two tranches with the same `tranche_type` (Junior/Senior
 *     plus `apr`). The same `tranche_type` on different chains is allowed.
 *   - Per product: at least one tranche must remain, and the last live vault of a `tranche_type`
 *     cannot be removed.
 *
 * Adapters
 *   - `multichain_adapters` (`MultichainAdapterInput`) are the MultichainAdapter contracts
 *     Valuation allocates capital to; their `weightBps` set the top-level split and must sum to
 *     10_000.
 *   - Each MultichainAdapter nests its individual yield sources (`AdapterInput`), which live on
 *     the parent's chain. Their `weightBps` are the split inside that parent and sum to 10_000,
 *     or the list is empty.
 *   - An Adapter (address, chain_id) belongs to at most one MultichainAdapter.
 *   - `borrower` and `collaterals` apply only to `OffchainSource` adapters; leave them empty
 *     for `OnchainSource`.
 *   - Weight and sum rules cannot be kept by single-entry edits, so set_adapters and
 *     set_multichain_adapters replace the whole list atomically.
 *
 * Units: `apr` is 1e18 fixed-point (1e18 = 100%); `weightBps` is basis points (10_000 = 100%).
 *
 * Authorization: writes require the caller to hold ProductAdmin for `product_id`
 * (TranchePermissions), except the ProductFactory paths below. The precompile checks it before
 * dispatch; there is no other path.
 *
 * Product IDs: `uint64(prefix) << 32 | seq`. Prefix 1 = single-chain admin, 2 = multichain admin
 * (root assigns the ID and grants ProductAdmin first), 3 = single-chain curated, 4 = multichain
 * curated (the ProductFactory allocates `seq`). Only the ProductFactory (set by root) may call the
 * `*_permissionless` create functions, which install the product's Manager contract as
 * ProductAdmin; the admin create functions reject prefixes 3 and 4. On a curated product the
 * ProductAdmin may reweight, reorder, re-rate and remove, but any change that introduces a new
 * address (set_tranche Add, an Update changing asset/shares, a new adapter or source_type, a new
 * non-zero TrancheManager) must come from the ProductFactory.
 *
 * Product models
 *   - Multichain (`create_product`): a hub Valuation contract prices vaults on any chain; each
 *     chain with a vault (hub included) binds the product's own TrancheManager
 *     (`multichain_tranche_managers`). Settlement is always asynchronous.
 *   - Single-chain (`create_single_chain_product`): vaults, TrancheManager, Valuation, Adapters and
 *     a Ledger contract all on one chain. Adapters are one flat list (weights sum to 10_000). The
 *     Ledger plays the Investments precompile's role on that chain. Settlement may be `Sync`
 *     (settled in the request's own transaction).
 *   - get_product, get_tranches and get_adapters work for both models.
 *     get_multichain_adapters and get_multichain_tranche_managers are multichain only;
 *     get_tranche_manager and get_ledger are single-chain only.
 *
 * Addresses: anything on a product or spoke chain (vault, adapter, asset, shares, collateral NFT,
 * TrancheManager, single-chain Valuation/base asset/Ledger, borrower) is `bytes32` so non-EVM chains
 * fit; EVM addresses are left-padded (`bytes32(uint256(uint160(a)))`). Hub-local addresses
 * (multichain Valuation, product_admin, Orchestrator) are `address`.
 *
 * Address: 0x0000000000000000000000000000000000000600
 */
interface TrancheSystemUniversal {
    enum TrancheType {
        Junior,
        Senior
    }

    enum SourceType {
        OffchainSource,
        OnchainSource
    }

    /// @dev Action of set_tranche.
    enum CrudAction {
        Add,
        Remove,
        Update
    }

    /// @param chain_id     The EVM chain nft_contract is deployed on
    /// @param nft_contract ERC-721 contract address of the collateral, on chain_id
    /// @param nft_token_id Token ID of the collateral NFT
    struct CollateralInput {
        uint64 chain_id;
        bytes32 nft_contract;
        uint256 nft_token_id;
    }

    /// @param base_asset                  The product's denomination asset on the hub. Immutable;
    ///                                     every NAV and price recorded for the product is in this asset
    /// @param valuation_address           Hub Valuation contract for this product
    /// @param settlement_start_timestamp  Unix time the first settlement cycle begins; must be after
    ///                                     the creating block's time. Cycle k starts at
    ///                                     settlement_start_timestamp + k * settlement_length_secs.
    ///                                     Read off-chain by the settlement operator; no on-chain logic uses it
    /// @param settlement_length_secs      Length of one cycle in seconds; must be greater than
    ///                                     settlement_offset_secs
    /// @param settlement_offset_secs      Width in seconds of the settlement window at the end of each
    ///                                     cycle; order submission closes when it opens
    struct ValuationInput {
        address base_asset;
        address valuation_address;
        uint64 settlement_start_timestamp;
        uint64 settlement_length_secs;
        uint64 settlement_offset_secs;
    }

    /// @param chain_id      Chain ID where the tranche's vault is deployed
    /// @param vault_address Vault address identifying this tranche, as bytes32 (EVM addresses left-padded)
    struct VaultInput {
        uint64 chain_id;
        bytes32 vault_address;
    }

    /// @param tranche_type Junior or Senior
    /// @param apr          Fixed APR, 1e18 fixed-point (1e18 = 100%); Senior only
    /// @param vault        The ERC-7540 vault identifying this tranche
    /// @param asset        The token investors deposit into `vault`, on `vault.chain_id`. May differ
    ///                     between tranches and from ValuationInput.base_asset
    /// @param shares       The vault's share token, on `vault.chain_id`
    /// @param priority     Waterfall priority within `vault.chain_id`; 0 = paid first on that chain
    struct TrancheInput {
        TrancheType tranche_type;
        uint256 apr;
        VaultInput vault;
        bytes32 asset;
        bytes32 shares;
        uint8 priority;
    }

    /// @param source_type    OffchainSource or OnchainSource
    /// @param source_address The yield source's address (e.g. a money market); for OffchainSource,
    ///                       the loan book. Lives on the parent MultichainAdapter's chain
    ///                       (single-chain: the product's chain)
    /// @param weightBps      Weight within the parent MultichainAdapter (or the single-chain flat
    ///                       list), basis points; the list sums to 10_000
    /// @param borrower       OffchainSource only: the borrower's address on this adapter's chain, as
    ///                       bytes32 (EVM addresses left-padded); bytes32(0) otherwise
    /// @param collaterals    OffchainSource only: collateral NFTs backing the loan book; empty otherwise
    struct AdapterInput {
        SourceType source_type;
        bytes32 source_address;
        uint16 weightBps;
        bytes32 borrower;
        CollateralInput[] collaterals;
    }

    /// @param adapter_address MultichainAdapter contract address
    /// @param chain_id        Chain ID this MultichainAdapter routes capital to
    /// @param weightBps       Valuation's top-level allocation weight, basis points (10_000 = 100%)
    /// @param adapters        Yield-source Adapters this MultichainAdapter manages
    struct MultichainAdapterInput {
        bytes32 adapter_address;
        uint64 chain_id;
        uint16 weightBps;
        AdapterInput[] adapters;
    }

    /// @param chain_id                Chain ID this TrancheManager is deployed on (hub included)
    /// @param tranche_manager_address This product's TrancheManager on `chain_id`. Each product
    ///                                binds its own
    struct MultichainTrancheManagerInput {
        uint64 chain_id;
        bytes32 tranche_manager_address;
    }

    /// @dev Result of get_multichain_product_details: the four create_product inputs.
    /// @param valuation                   See ValuationInput
    /// @param tranches                    Same order as get_tranches
    /// @param multichain_adapters         See MultichainAdapterInput
    /// @param multichain_tranche_managers See MultichainTrancheManagerInput
    struct MultichainProductDetails {
        ValuationInput valuation;
        TrancheInput[] tranches;
        MultichainAdapterInput[] multichain_adapters;
        MultichainTrancheManagerInput[] multichain_tranche_managers;
    }

    /// @param is_sync                      True = settled in the request's own transaction, with no
    ///                                     settlement cycle (single-chain only). False = cycles as in
    ///                                     ValuationInput
    /// @param settlement_start_timestamp  Ignored when is_sync; otherwise as in ValuationInput
    /// @param settlement_length_secs      Ignored when is_sync; otherwise as in ValuationInput
    /// @param settlement_offset_secs      Ignored when is_sync; otherwise as in ValuationInput
    struct SettlementModeInput {
        bool is_sync;
        uint64 settlement_start_timestamp;
        uint64 settlement_length_secs;
        uint64 settlement_offset_secs;
    }

    /// @param base_asset          The product's denomination asset, on the product's chain
    /// @param valuation_address   The Valuation contract, on the product's chain
    /// @param settlement_mode     Sync or Async settlement — see SettlementModeInput
    struct SingleChainValuationInput {
        bytes32 base_asset;
        bytes32 valuation_address;
        SettlementModeInput settlement_mode;
    }

    /// @dev Result of get_singlechain_product_details: the create_single_chain_product inputs.
    /// @param chain_id        The chain every contract of this product lives on
    /// @param valuation       See SingleChainValuationInput
    /// @param tranches        Same order as get_tranches
    /// @param tranche_manager The TrancheManager contract, on chain_id
    /// @param adapters        Flat Adapter list, see AdapterInput
    /// @param ledger          The Ledger contract, on chain_id
    struct SingleChainProductDetails {
        uint64 chain_id;
        SingleChainValuationInput valuation;
        TrancheInput[] tranches;
        bytes32 tranche_manager;
        AdapterInput[] adapters;
        bytes32 ledger;
    }

    /// @dev `product_admin` is the caller (or, for curated creation, the installed Manager).
    event ProductCreated(
        uint64 product_id,
        address product_admin,
        address base_asset,
        address valuation_address,
        uint64 settlement_start_timestamp,
        uint64 settlement_length_secs,
        uint64 settlement_offset_secs
    );
    event TrancheSet(
        uint64 product_id,
        CrudAction action,
        TrancheType tranche_type,
        uint256 apr,
        uint64 vault_chain_id,
        bytes32 vault_address,
        bytes32 asset,
        bytes32 shares,
        uint8 priority
    );
    event AdaptersSet(
        uint64 product_id,
        bytes32 parent_adapter_address,
        uint64 parent_chain_id,
        AdapterInput[] adapters
    );
    event MultichainAdaptersSet(
        uint64 product_id,
        MultichainAdapterInput[] multichain_adapters
    );
    event MultichainTrancheManagersSet(
        uint64 product_id,
        MultichainTrancheManagerInput[] multichain_tranche_managers
    );
    /// @dev `product_admin` as in ProductCreated.
    event SingleChainProductCreated(
        uint64 product_id,
        address product_admin,
        uint64 chain_id,
        bytes32 base_asset,
        bytes32 valuation_address,
        bytes32 tranche_manager,
        bytes32 ledger,
        bool is_sync,
        uint64 settlement_start_timestamp,
        uint64 settlement_length_secs,
        uint64 settlement_offset_secs
    );

    /**
     * @notice Create a multichain product: its Valuation binding, tranches, MultichainAdapter
     *         routing table with nested Adapters, and per-chain TrancheManager bindings.
     * @dev Root grants ProductAdmin for `product_id` beforehand; the caller must hold it.
     *      Each chain's tranches are ordered by their `priority` field, not array position.
     *      Reverts if `product_id` is taken; `tranches` is empty; a chain breaks the tranche rules
     *      above (shared priority, Junior before Senior, more than one Junior, no Senior, two of
     *      the same `tranche_type`); a vault was ever registered to any product (even if removed since);
     *      `multichain_adapters` weights do not sum to 10_000; a non-empty nested `adapters` list
     *      does not sum to 10_000; a nested Adapter appears under two entries;
     *      `settlement_offset_secs >= settlement_length_secs`; or `settlement_start_timestamp` is
     *      not after the current block time.
     *      Emits ProductCreated.
     * @param product_id                   Product ID granted to the caller
     * @param valuation                    Valuation binding and settlement cadence
     * @param tranches                     Tranches on every chain
     * @param multichain_adapters          MultichainAdapter routing entries with their nested Adapters
     * @param multichain_tranche_managers  Per-chain TrancheManager bindings (hub included)
     */
    function create_product(
        uint64 product_id,
        ValuationInput calldata valuation,
        TrancheInput[] calldata tranches,
        MultichainAdapterInput[] calldata multichain_adapters,
        MultichainTrancheManagerInput[] calldata multichain_tranche_managers
    ) external;

    /**
     * @notice Create a single-chain product: vaults, TrancheManager, Valuation, Adapters and Ledger
     *         all on `chain_id`.
     * @dev Same authorization as create_product. `tranches` follows create_product's rules, and
     *      every `vault.chain_id` must equal `chain_id`. `adapters` weights must sum to 10_000.
     *      When not `is_sync`, the same settlement checks as create_product apply.
     *      Emits SingleChainProductCreated.
     * @param product_id        Product ID granted to the caller
     * @param chain_id          The chain every contract of this product lives on
     * @param valuation         Base asset, Valuation contract and settlement mode
     * @param tranches          Tranches; every vault.chain_id must equal chain_id
     * @param tranche_manager   The TrancheManager contract, on chain_id
     * @param adapters          Flat Adapter list
     * @param ledger            The Ledger contract, on chain_id
     */
    function create_single_chain_product(
        uint64 product_id,
        uint64 chain_id,
        SingleChainValuationInput calldata valuation,
        TrancheInput[] calldata tranches,
        bytes32 tranche_manager,
        AdapterInput[] calldata adapters,
        bytes32 ledger
    ) external;

    /**
     * @notice Register a multichain product created through the ProductFactory (curated creation).
     * @dev Caller must be the ProductFactory. `product_id` must have prefix 4 (`4 << 32 | seq`).
     *      `product_admin` (the product's Manager contract) becomes its ProductAdmin in the same
     *      call; reverts if that slot is taken or `product_admin` is zero. Otherwise validated as
     *      create_product. Emits ProductCreated.
     * @param product_id                  Factory-allocated product ID
     * @param product_admin               The product's Manager contract
     * @param valuation                   Same as create_product
     * @param tranches                    Same as create_product
     * @param multichain_adapters         Same as create_product
     * @param multichain_tranche_managers Same as create_product
     */
    function create_product_permissionless(
        uint64 product_id,
        address product_admin,
        ValuationInput calldata valuation,
        TrancheInput[] calldata tranches,
        MultichainAdapterInput[] calldata multichain_adapters,
        MultichainTrancheManagerInput[] calldata multichain_tranche_managers
    ) external;

    /**
     * @notice Register a single-chain product created through the ProductFactory.
     * @dev Same rules as create_product_permissionless, with prefix 3. Emits
     *      SingleChainProductCreated.
     * @param product_id      Factory-allocated product ID
     * @param product_admin   The product's Manager contract
     * @param chain_id        Same as create_single_chain_product
     * @param valuation       Same as create_single_chain_product
     * @param tranches        Same as create_single_chain_product
     * @param tranche_manager Same as create_single_chain_product
     * @param adapters        Same as create_single_chain_product
     * @param ledger          Same as create_single_chain_product
     */
    function create_single_chain_product_permissionless(
        uint64 product_id,
        address product_admin,
        uint64 chain_id,
        SingleChainValuationInput calldata valuation,
        TrancheInput[] calldata tranches,
        bytes32 tranche_manager,
        AdapterInput[] calldata adapters,
        bytes32 ledger
    ) external;

    /**
     * @notice Add, remove or update one tranche of a product, identified by its vault.
     * @dev Caller must hold ProductAdmin. The full struct is always passed; fields an action does
     *      not use are ignored. Priority and shifts apply within `tranche.vault.chain_id` only.
     *        - Add: registers `tranche.vault` with all fields. Reverts if the vault belongs to a
     *          different product (a product may re-add its own removed vault). An occupied
     *          priority shifts the rest of that chain down. A chain with no tranches gets a new
     *          group. On a single-chain product, `vault.chain_id` must be the product's chain.
     *        - Remove: uses only `tranche.vault`. Reverts if it is not found on that chain or has
     *          outstanding investments. Lower-priority tranches on that chain shift up. Removing a
     *          chain's last tranche drops that chain's group.
     *        - Update: changes `apr`, `asset`, `shares` and `priority` of `tranche.vault` (never its
     *          chain). Reverts if the Junior/Senior kind differs (remove and re-add to change it).
     *          A new `apr` also moves every other vault of the product with the same
     *          `tranche_type` (kind and old rate), on any chain, in the same call. A new priority
     *          re-inserts as in Add.
     *      Every action reverts if the affected chain would break the per-chain tranche rules.
     *      Remove also reverts if it would take the product's last tranche, or the last live vault
     *      of its `tranche_type`.
     *      Emits TrancheSet; an Update emits one more per other vault whose `apr` it changed.
     * @param product_id The product whose tranche is changed
     * @param action     Add, Remove or Update
     * @param tranche    The tranche data; field use per `action` above
     */
    function set_tranche(
        uint64 product_id,
        CrudAction action,
        TrancheInput calldata tranche
    ) external;

    /**
     * @notice Replace one Adapter list atomically: a MultichainAdapter's nested `adapters`
     *         (multichain) or the product's flat list (single-chain).
     * @dev Caller must hold ProductAdmin. Multichain: the parent is (`parent_adapter_address`,
     *      `parent_chain_id`), which must exist. Single-chain: both are ignored.
     *      Pass the full intended list, not a delta.
     *      Reverts unless the weights sum to 10_000 (an empty list is allowed under a
     *      MultichainAdapter, not for a single-chain product), if a `source_address` repeats, or
     *      if a `source_address` is registered under another list (keeping one from this list's
     *      previous version is fine).
     *      Emits AdaptersSet.
     * @param product_id             The product whose adapters are replaced
     * @param parent_adapter_address Multichain only: the parent MultichainAdapter
     * @param parent_chain_id        Multichain only: the parent's chain ID
     * @param adapters               The full new list
     */
    function set_adapters(
        uint64 product_id,
        bytes32 parent_adapter_address,
        uint64 parent_chain_id,
        AdapterInput[] calldata adapters
    ) external;

    /**
     * @notice Replace a multichain product's MultichainAdapter routing table atomically.
     * @dev Caller must hold ProductAdmin; reverts for a single-chain product. Pass the full
     *      intended table, not a delta. The replace is deep: each entry's nested `adapters` is
     *      replaced too, so resupply unchanged nested lists.
     *      Reverts unless the top-level weights sum to 10_000, if a non-empty nested list does not
     *      sum to 10_000, if an (`adapter_address`, `chain_id`) pair repeats, if a nested
     *      `source_address` repeats within an entry, or if the same nested Adapter appears under
     *      two entries.
     *      Emits MultichainAdaptersSet.
     * @param product_id          The product whose table is replaced
     * @param multichain_adapters The full new table
     */
    function set_multichain_adapters(
        uint64 product_id,
        MultichainAdapterInput[] calldata multichain_adapters
    ) external;

    /**
     * @notice Replace a multichain product's per-chain TrancheManager table atomically.
     * @dev Caller must hold ProductAdmin; reverts for a single-chain product (it has one fixed
     *      `tranche_manager`). Pass the full intended table, not a delta. A chain need not have a
     *      tranche (e.g. an adapter-only chain).
     *      Emits MultichainTrancheManagersSet.
     * @param product_id                   The product whose table is replaced
     * @param multichain_tranche_managers  The full new table
     */
    function set_multichain_tranche_managers(
        uint64 product_id,
        MultichainTrancheManagerInput[] calldata multichain_tranche_managers
    ) external;

    /**
     * @notice A product's Valuation binding and settlement cadence. Both models.
     * @dev Reverts if `product_id` does not exist. For a single-chain `Sync` product the three
     *      settlement fields are 0.
     * @param product_id The product to look up
     */
    function get_product(
        uint64 product_id
    )
        external
        view
        returns (
            bytes32 base_asset,
            bytes32 valuation,
            uint64 settlement_start_timestamp,
            uint64 settlement_length_secs,
            uint64 settlement_offset_secs
        );

    /**
     * @notice A product's tranches, grouped by `vault.chain_id` (ascending), each chain in its
     *         waterfall order. Both models.
     * @dev Reverts if `product_id` does not exist. Each entry's `priority` is its current position
     *      within its own chain.
     * @param product_id The product to look up
     */
    function get_tranches(
        uint64 product_id
    ) external view returns (TrancheInput[] memory tranches);

    /**
     * @notice A multichain product's MultichainAdapter routing table, with nested Adapters.
     * @dev Reverts if `product_id` does not exist or is single-chain.
     * @param product_id The product to look up
     */
    function get_multichain_adapters(
        uint64 product_id
    )
        external
        view
        returns (MultichainAdapterInput[] memory multichain_adapters);

    /// @param chain_id Chain ID these adapters live on
    /// @param adapters Individual Adapters on this chain
    struct AdaptersByChain {
        uint64 chain_id;
        AdapterInput[] adapters;
    }

    /**
     * @notice A product's Adapters grouped by chain. Both models.
     * @dev Reverts if `product_id` does not exist. Multichain: one entry per MultichainAdapter
     *      (its chain and nested Adapters; its own address and weight are in
     *      get_multichain_adapters). Single-chain: one entry with the flat list.
     * @param product_id The product to look up
     */
    function get_adapters(
        uint64 product_id
    ) external view returns (AdaptersByChain[] memory adapters_by_chain);

    /**
     * @notice A multichain product's per-chain TrancheManager bindings.
     * @dev Reverts if `product_id` does not exist or is single-chain (see get_tranche_manager).
     * @param product_id The product to look up
     */
    function get_multichain_tranche_managers(
        uint64 product_id
    )
        external
        view
        returns (
            MultichainTrancheManagerInput[] memory multichain_tranche_managers
        );

    /**
     * @notice A single-chain product's TrancheManager contract.
     * @dev Reverts if `product_id` does not exist or is multichain (see
     *      get_multichain_tranche_managers).
     * @param product_id The product to look up
     * @return tranche_manager The TrancheManager contract, on the product's chain
     */
    function get_tranche_manager(
        uint64 product_id
    ) external view returns (bytes32 tranche_manager);

    /**
     * @notice A single-chain product's Ledger contract.
     * @dev Reverts if `product_id` does not exist or is multichain (a multichain product records
     *      to the Investments precompile instead).
     * @param product_id The product to look up
     * @return ledger The Ledger contract, on the product's chain
     */
    function get_ledger(
        uint64 product_id
    ) external view returns (bytes32 ledger);

    /**
     * @notice A multichain product's full configuration in one call: get_product, get_tranches,
     *         get_multichain_adapters and get_multichain_tranche_managers together.
     * @dev Reverts if `product_id` does not exist or is single-chain.
     * @param product_id The product to look up
     * @return details See MultichainProductDetails
     */
    function get_multichain_product_details(
        uint64 product_id
    ) external view returns (MultichainProductDetails memory details);

    /**
     * @notice A single-chain product's full configuration in one call: get_product, get_tranches,
     *         get_adapters, get_tranche_manager and get_ledger together.
     * @dev Reverts if `product_id` does not exist or is multichain.
     *      `valuation.settlement_mode.is_sync` states the settlement mode explicitly.
     * @param product_id The product to look up
     * @return details See SingleChainProductDetails
     */
    function get_singlechain_product_details(
        uint64 product_id
    ) external view returns (SingleChainProductDetails memory details);

    /**
     * @notice The global hub Orchestrator contract.
     * @dev Set by root; the zero address until set. Never reverts.
     * @return orchestrator The Orchestrator contract, or the zero address if unset
     */
    function get_orchestrator() external view returns (address orchestrator);
}
