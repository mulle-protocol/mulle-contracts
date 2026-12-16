// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  IUsdcConverter - conversion between the product asset (CCCP USDC) and Etherfuse settlement USDC (Circle USDC)
/// @notice Called by EtherfuseAdapter. Only conversions that complete in the same tx fit this shape; paths that arrive
///         later, such as bridges, do not.
interface IUsdcConverter {
    /// @notice Takes amount of from from msg.sender (approval needed) and gives to to msg.sender. Returns the amount given.
    ///         Reverts if it can only give less than minOut.
    function convert(address from, address to, uint256 amount, uint256 minOut) external returns (uint256 out);
}
