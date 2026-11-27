// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IDiamondCut } from "./interfaces/IDiamondCut.sol";
import { LibDiamond } from "./libraries/LibDiamond.sol";

/// @title  DiamondCutFacet
/// @notice EIP-2535 diamondCut, unchanged from the reference implementation. Owner only.
contract DiamondCutFacet is IDiamondCut {
    function diamondCut(
        FacetCut[] calldata _diamondCut,
        address _init,
        bytes calldata _calldata
    ) external override {
        LibDiamond.enforceIsContractOwner();
        LibDiamond.diamondCut(_diamondCut, _init, _calldata);
    }
}
