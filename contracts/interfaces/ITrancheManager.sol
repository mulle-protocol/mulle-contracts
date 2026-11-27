// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @title  ITrancheManager
/// @notice Manager callbacks and views used by the vaults.
/// @dev    The vault transfers assets or shares to the Manager before calling request*.
///         The Manager identifies the product and tranche from msg.sender (the vault). The Manager is global, so
///         views take (vault, controller).
interface ITrancheManager {
    // Called by the vault (msg.sender = vault)
    function requestDeposit(address controller, address owner, uint256 assets) external;
    function requestRedeem(address controller, address owner, uint256 shares) external;
    function claimDeposit(address controller, address receiver) external returns (uint256 shares);
    function claimRedeem(address controller, address receiver) external returns (uint256 assets);

    // Views
    function pendingDepositRequest(address vault, address controller) external view returns (uint256 assets);
    function claimableDepositShares(address vault, address controller) external view returns (uint256 shares);
    function claimableDepositAssets(address vault, address controller) external view returns (uint256 assets);
    function pendingRedeemRequest(address vault, address controller) external view returns (uint256 shares);
    function claimableRedeemAssets(address vault, address controller) external view returns (uint256 assets);
    function claimableRedeemShares(address vault, address controller) external view returns (uint256 shares);
    function trancheAssets(address vault) external view returns (uint256);
    /// @notice ERC-7575 lookup: the vault for a share token and asset (address(0) if unregistered or the asset differs).
    function vaultFor(address share, address asset) external view returns (address);
}
