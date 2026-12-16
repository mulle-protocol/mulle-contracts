// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ITrancheSystemU } from "../interfaces/ITrancheSystemU.sol";

/// @dev Test stand-in for the universal TrancheSystem precompile (0x600). Stores only product existence and emits
///      the raw calldata as an event; tests decode it in JS, because re-encoding nested struct arrays hits
///      "stack too deep" with the legacy code generator. Does not check ProductAdmin.
contract MockTrancheSystemU {
    mapping(uint64 => bool) internal exists;
    event CreateProductCalled(uint64 indexed pid, bytes data);
    event SetAdaptersCalled(uint64 indexed pid, bytes data);

    /// @dev Permissionless product. Skips the caller == ProductFactory check and records only the admin
    ///      (tests check that it is the ProductManager).
    mapping(uint64 => address) public productAdmin;
    function create_product_permissionless(
        uint64 pid,
        address admin,
        ITrancheSystemU.ValuationInput calldata,
        ITrancheSystemU.TrancheInput[] calldata,
        ITrancheSystemU.MultichainAdapterInput[] calldata,
        ITrancheSystemU.MultichainTrancheManagerInput[] calldata
    ) external {
        require(!exists[pid], "ProductExists");
        require(admin != address(0) && admin != msg.sender, "BadAdmin");
        exists[pid] = true;
        productAdmin[pid] = admin;
        emit CreateProductCalled(pid, msg.data);
    }
    function set_multichain_adapters(uint64 pid, ITrancheSystemU.MultichainAdapterInput[] calldata) external {
        require(exists[pid], "NoProduct");
        emit SetAdaptersCalled(pid, msg.data);
    }
    event SetTrancheCalled(uint64 indexed pid, uint8 action, bytes32 vault, uint256 apr);
    /// @dev Tranches added or removed with set_tranche (action 0 = Add, 1 = Remove). Adding the same vault twice or
    ///      removing a missing one is rejected. Tranches from create_product are not tracked here (only emitted).
    ///      Update (2) is not checked.
    mapping(uint64 => mapping(uint64 => mapping(bytes32 => bool))) public addedTranche; // productId => chainId => vault
    function set_tranche(uint64 pid, uint8 action, ITrancheSystemU.TrancheInput calldata t) external {
        require(exists[pid], "NoProduct");
        if (action == 0) { require(!addedTranche[pid][t.vault.chain_id][t.vault.vault_address], "TrancheExists"); addedTranche[pid][t.vault.chain_id][t.vault.vault_address] = true; }
        if (action == 1) { require(addedTranche[pid][t.vault.chain_id][t.vault.vault_address], "NoTranche"); delete addedTranche[pid][t.vault.chain_id][t.vault.vault_address]; }
        emit SetTrancheCalled(pid, action, t.vault.vault_address, t.apr);
    }
    event SetManagersCalled(uint64 indexed pid, uint256 count, bytes data);
    function set_multichain_tranche_managers(uint64 pid, ITrancheSystemU.MultichainTrancheManagerInput[] calldata m) external {
        require(exists[pid], "NoProduct");
        emit SetManagersCalled(pid, m.length, msg.data);
    }
}
