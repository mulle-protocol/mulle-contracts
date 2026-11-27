// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title  IShareToken
/// @notice Tranche share token (ERC20 with a transfer restriction hook). Only the Manager can mint and burn.
interface IShareToken is IERC20 {
    function initialize(string memory name_, string memory symbol_, uint8 decimals_, address owner_, address manager_) external;
    /// @notice Set the transfer restriction hook. Owner only (the owner is the Manager; set once at product deployment).
    function setHook(address h) external;
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    /// @notice Called by the Manager when a vault link changes; the share emits the ERC-7575 `VaultUpdate` event.
    function notifyVaultUpdate(address asset, address vault) external;
}

/// @notice Transfer restriction hook; the only compliance extension point of ShareToken. Returns 0 to allow,
///         otherwise a restriction code.
/// @dev    ERC-1404: the token delegates the detect/message views to this hook.
///         ERC-3643: a hook wrapping compliance.canTransfer and identityRegistry.isVerified is enough; the token and
///         core need no changes.
///         from == address(0) is a mint check. Burns do not call the hook.
interface ITransferHook {
    function checkTransfer(address from, address to, uint256 amount) external view returns (uint8);
    function messageFor(uint8 code) external view returns (string memory);
}

/// @notice ERC-1404 views that wallets and integrators query before a transfer.
interface IERC1404 {
    function detectTransferRestriction(address from, address to, uint256 value) external view returns (uint8);
    function messageForTransferRestriction(uint8 restrictionCode) external view returns (string memory);
}
