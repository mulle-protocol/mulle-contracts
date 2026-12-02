// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  ITrancheVault
/// @notice Tranche entry point (ERC-7540/7575). The vault cannot mint; the Manager does.
/// @dev    The Manager reads the token address from `share()` rather than storing it.
interface ITrancheVault {
    function asset() external view returns (address);
    function share() external view returns (address);
    function tranche() external view returns (uint8);
    function totalAssets() external view returns (uint256);
    function gate() external view returns (address);
    function manager() external view returns (address);
    function isPartnerToken(address token) external view returns (bool);
    function isOperator(address controller, address operator) external view returns (bool);
}
