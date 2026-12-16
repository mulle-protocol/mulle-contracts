// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import {RequestFacet} from "../spoke/diamond/facets/RequestFacet.sol";

/// @dev Test only, not deployed. RequestFacet with only the senior deposit check disabled, because the tests
///      deposit into the senior tranche right after seeding (before the first COLLECT).
contract RequestFacetNoSeniorGate is RequestFacet {
    function _seniorNeedsHubCap() internal pure override returns (bool) { return false; }
}
