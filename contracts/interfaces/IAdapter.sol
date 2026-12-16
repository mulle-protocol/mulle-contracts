// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @notice SYNC: completed in the same tx. ASYNC: a pending request is created and later claimed once isReady.
enum SettleMode { SYNC, ASYNC }

/// @title  IAdapter
/// @notice Yield adapter called by a chain's MultichainAdapter. Handles supply, withdrawal and valuation for one
///         yield source. A new yield source is added by implementing this interface.
/// @dev    Fund flow (controller = the product's MultichainAdapter on this chain):
///         - Supply: the controller approves `assets`, the adapter pulls them with transferFrom inside requestSupply,
///           then the controller resets the allowance to 0. Supply must be SYNC; the core never claims pending
///           supplies, and MultichainAdapter reverts if ASYNC is returned.
///         - Withdraw: SYNC sends `realized` to the controller in the same tx. ASYNC returns a pending request id;
///           once isReady, the controller calls claim and `realized` is sent to the controller. The adapter may pay
///           less than requested (liquidity, limits). The controller measures what arrived in the same tx by balance
///           and records the ASYNC `realized` as the amount the pending request will pay on claim (0 = the rest of
///           the request). The controller tracks any shortfall and withdraws it again. Never create a pending
///           request that pays 0.
///         - totalAssets is the full valuation, including amounts pending withdrawal.
///         claimBatch, pendingRequests, pendingSupplies and pendingWithdraws are for off-chain queries and tooling;
///         the core does not call them.
interface IAdapter {
    /// @notice Name of the wrapped yield source, for display only. Not used by on-chain logic.
    function name() external view returns (string memory);

    /// @notice Base asset handled by this adapter.
    function asset() external view returns (address);

    /// @notice Supply to the yield source, pulling the controller's approved amount. `mode` must be SYNC.
    /// @param  requestId Reference of the hub ROUTE, for events and tracing.
    /// @dev    `user` and `vault` are for adapters that record investors; the core passes address(0).
    function requestSupply(uint256 assets, bytes32 requestId, address user, address vault) external returns (uint256 reqId, SettleMode mode);

    /// @notice Withdraw from the yield source. SYNC sends `realized` to the controller immediately. ASYNC returns the
    ///         pending request id and the amount it will pay (`realized`, 0 = the rest of the request); part may
    ///         already have been sent in the same tx. requestId, user and vault are as in requestSupply.
    function requestWithdraw(uint256 assets, bytes32 requestId, address user, address vault) external returns (uint256 reqId, SettleMode mode, uint256 realized);

    /// @notice Whether a pending ASYNC withdrawal can be claimed.
    function isReady(uint256 reqId) external view returns (bool);

    /// @notice Complete an ASYNC withdrawal: send `realized` to the controller and return it.
    function claim(uint256 reqId) external returns (uint256 realized);

    /// @notice Claim several pending requests and return the total. Reverts if any of them is not ready.
    function claimBatch(uint256[] calldata reqIds) external returns (uint256 totalRealized);

    /// @notice Pending request ids (always empty for SYNC-only adapters); also split into supplies and withdrawals.
    function pendingRequests() external view returns (uint256[] memory reqIds);
    function pendingSupplies() external view returns (uint256[] memory reqIds);
    function pendingWithdraws() external view returns (uint256[] memory reqIds);

    /// @notice Current valuation (principal plus unrealized yield, including pending withdrawals). Input to chain NAV.
    function totalAssets() external view returns (uint256);
}
