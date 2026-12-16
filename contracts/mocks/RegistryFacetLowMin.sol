// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import {RegistryFacet} from "../hub/diamond/facets/RegistryFacet.sol";

/// @dev Test only, not deployed. RegistryFacet with the minimum request lowered to 1, because the tests use
///      seed amounts of 1 unit.
contract RegistryFacetLowMin is RegistryFacet {
    function _minMinRequest() internal pure override returns (uint256) { return 1; }
}
