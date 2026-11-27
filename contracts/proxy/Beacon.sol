// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

// Imported so the UpgradeableBeacon artifact is compiled. Used as the implementation beacon for per-product
// vaults, share tokens and MultichainAdapter.
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
