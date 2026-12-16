// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  ITranchePermissionsU
/// @notice Investor functions of the hub chain's TranchePermissions universal precompile (0x…0602).
///         Grants and revokes are called by the ProductAdmin (for permissionless products, that product's
///         ProductManager). The precompile forwards them to spokes through the shared Orchestrator's
///         sendWhitelist(uint64,uint64,bytes32,bytes32,uint8). Tests check the selectors against the documented values.
interface ITranchePermissionsU {
    struct VaultInput { uint64 chain_id; bytes32 vault_address; }
    function grant_tranche_investor(uint64 product_id, VaultInput calldata vault, bytes32 investor) external;
    function revoke_tranche_investor(uint64 product_id, VaultInput calldata vault, bytes32 investor) external;
    function is_tranche_investor(uint64 product_id, VaultInput calldata vault, bytes32 investor) external view returns (bool);
}
