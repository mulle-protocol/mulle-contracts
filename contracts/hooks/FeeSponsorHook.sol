// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title  FeeSponsorHook - CCCP fee sponsor pool (one per chain, behind Proxy1967)
/// @notice When a message carrying funds arrives with less than the declared amount because of bridge fees, a registered
///         receiving contract (Manager or Orchestrator) draws the shortfall from this pool, so its ledger matches the
///         declared amount. Not called when the fee is zero. If the pool is empty the draw fails (the caller ignores the
///         failure); refill with fund().
contract FeeSponsorHook is Initializable {
    using SafeERC20 for IERC20;

    IERC20  public asset;
    address public owner;
    mapping(address => bool) public clients; // receiving contracts allowed to draw
    address public pendingOwner; // two-step ownership transfer; appended at the end of storage

    event Sponsored(address indexed client, uint256 amount);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error NotClient();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); } // implementation is used only behind Proxy1967

    function initialize(address asset_) external initializer { asset = IERC20(asset_); owner = msg.sender; }

    event ClientSet(address indexed client, bool enabled);
    event Funded(address indexed from, uint256 amount);
    event Swept(address indexed to, uint256 amount);
    function setClient(address c, bool ok) external onlyOwner { clients[c] = ok; emit ClientSet(c, ok); }
    function fund(uint256 amt) external { asset.safeTransferFrom(msg.sender, address(this), amt); emit Funded(msg.sender, amt); }
    function sweep(address to, uint256 amt) external onlyOwner { asset.safeTransfer(to, amt); emit Swept(to, amt); }
    /// @notice Two-step ownership transfer: takes effect only when the new owner calls acceptOwnership (protects against
    ///         a mistyped address). address(0) cancels.
    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }

    /// @notice Pays the receive shortfall (declared - actually received) to the caller. Clients only.
    ///         Reverts if the balance is insufficient (the caller catches it).
    function sponsor(uint256 amount) external {
        if (!clients[msg.sender]) revert NotClient();
        asset.safeTransfer(msg.sender, amount);
        emit Sponsored(msg.sender, amount);
    }
}
