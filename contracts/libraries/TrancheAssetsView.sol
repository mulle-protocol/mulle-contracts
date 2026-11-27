// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ITrancheVault } from "../interfaces/ITrancheVault.sol";
import { IShareToken } from "../interfaces/IShareToken.sol";

/// @title  TrancheAssetsView - computes ITrancheManager.trancheAssets (used by TrancheVault.totalAssets)
/// @notice Public library (separately deployed, linked via delegatecall) to reduce spoke AdminFacet size.
library TrancheAssetsView {
    /// @param vault          vault of the tranche (address(0) if not set)
    /// @param lastSharePrice last finalized settle price cached on this chain (WAD)
    function trancheAssets(address vault, uint256 lastSharePrice) public view returns (uint256) {
        if (vault == address(0)) return 0;
        uint256 supply = IShareToken(ITrancheVault(vault).share()).totalSupply();
        return lastSharePrice * supply / 1e18;
    }

}
