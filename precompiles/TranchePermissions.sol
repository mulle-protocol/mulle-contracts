// SPDX-License-Identifier: GPL-3.0-only
pragma solidity >=0.8.0;

/**
 * @title Tranche Permissions Precompile Interface
 * @notice Role-based permissions for tranche products (ProductAdmin, OracleFeeder) and the
 *         per-tranche investor whitelist.
 *
 *   - Product and spoke-chain addresses are `bytes32`: EVM addresses left-padded
 *     (`bytes32(uint256(uint160(a)))`), Solana/Stellar keys as-is.
 *   - `Role.ProductAdmin` is granted by root only. grant_permission/revoke_permission with
 *     `role == ProductAdmin` always revert here, since a precompile call never carries a root origin.
 *   - An investor is an address on the vault's own chain, not a hub account.
 *   - Every investor grant/revoke is propagated in the same call: the precompile then calls the hub
 *     Orchestrator's `sendWhitelist(uint64 chainId, uint64 productId, bytes32 vault, bytes32 investor, uint8 action)`
 *     (`action`: 0 = revoke, 1 = grant), which applies it to a hub vault or relays it to the spoke
 *     chain. The call reverts if the Orchestrator address (root-set) is not configured or the
 *     Orchestrator call fails. Only the spoke-side relay can be retried on its own.
 *
 * Address: 0x0000000000000000000000000000000000000602
 */
interface TranchePermissionsUniversal {
    /// @dev Tranche investors are not a role — see grant_tranche_investor.
    enum Role {
        ProductAdmin,
        OracleFeeder
    }

    /// @param chain_id      Chain ID where the tranche's vault is deployed
    /// @param vault_address The vault's address on chain_id, as bytes32 (EVM addresses left-padded)
    struct VaultInput {
        uint64 chain_id;
        bytes32 vault_address;
    }

    event PermissionGranted(uint64 product_id, Role role, address who);
    event PermissionRevoked(uint64 product_id, Role role, address who);
    event TrancheInvestorGranted(
        uint64 product_id,
        uint64 vault_chain_id,
        bytes32 vault_address,
        bytes32 investor
    );
    event TrancheInvestorRevoked(
        uint64 product_id,
        uint64 vault_chain_id,
        bytes32 vault_address,
        bytes32 investor
    );

    /**
     * @notice Grant `role` to `who` for `product_id`.
     * @dev `role == ProductAdmin` always reverts (root only). `OracleFeeder` requires the caller to
     *      hold ProductAdmin for `product_id`. Reverts if `who` already holds `role`.
     *      Emits PermissionGranted.
     * @param product_id The product this permission applies to
     * @param role       ProductAdmin or OracleFeeder
     * @param who        Hub (EVM) address receiving the role
     */
    function grant_permission(uint64 product_id, Role role, address who) external;

    /**
     * @notice Revoke `role` from `who` for `product_id`.
     * @dev Same authorization as grant_permission. Reverts if `who` does not hold `role`.
     *      Emits PermissionRevoked.
     * @param product_id The product this permission applies to
     * @param role       ProductAdmin or OracleFeeder
     * @param who        Hub (EVM) address losing the role
     */
    function revoke_permission(uint64 product_id, Role role, address who) external;

    /**
     * @notice Whitelist `investor` for `vault` of `product_id`.
     * @dev Caller must hold ProductAdmin for `product_id`; `vault` must be an active tranche of it
     *      and the product must be Multichain. Reverts if already granted. Calls
     *      Orchestrator.sendWhitelist(chainId, productId, vault, investor, 1) in the same call.
     *      Emits TrancheInvestorGranted.
     * @param product_id The product `vault` belongs to
     * @param vault      The tranche the whitelist applies to
     * @param investor   The investor's address on vault.chain_id, as bytes32 (EVM addresses left-padded)
     */
    function grant_tranche_investor(
        uint64 product_id,
        VaultInput calldata vault,
        bytes32 investor
    ) external;

    /**
     * @notice Remove `investor` from `vault`'s whitelist of `product_id`.
     * @dev Same rules as grant_tranche_investor; reverts if not granted. Calls
     *      Orchestrator.sendWhitelist(..., 0). Emits TrancheInvestorRevoked.
     * @param product_id The product `vault` belongs to
     * @param vault      The tranche the whitelist applies to
     * @param investor   The investor's address on vault.chain_id, as bytes32
     */
    function revoke_tranche_investor(
        uint64 product_id,
        VaultInput calldata vault,
        bytes32 investor
    ) external;

    /**
     * @notice Whether `investor` is whitelisted for `vault` under `product_id`.
     * @dev The whitelist is keyed by `(product_id, vault, investor)`: a product ID the vault is not
     *      bound to reads `false`.
     * @param product_id The product `vault` is bound to
     * @param vault      The tranche whose whitelist is checked
     * @param investor   The investor's address on vault.chain_id, as bytes32
     */
    function is_tranche_investor(
        uint64 product_id,
        VaultInput calldata vault,
        bytes32 investor
    ) external view returns (bool);

    /**
     * @notice Whether `who` holds `role` for `product_id`.
     * @param product_id The product to check
     * @param role       ProductAdmin or OracleFeeder
     * @param who        EVM address to check
     */
    function has_role(
        uint64 product_id,
        Role role,
        address who
    ) external view returns (bool);

    /**
     * @notice Whether `who` is the global ProductFactory, the one contract allowed to register
     *         curated products (product ID prefixes 3 and 4) on TrancheSystemUniversal. Set by root.
     * @param who EVM address to check
     */
    function is_product_factory(address who) external view returns (bool);

    /**
     * @notice The global ProductFactory address (zero address if unset).
     */
    function get_product_factory() external view returns (address factory);
}
