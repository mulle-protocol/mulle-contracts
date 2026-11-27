// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC173 } from "./interfaces/IERC173.sol";
import { LibDiamond } from "./libraries/LibDiamond.sol";

/// @title  OwnershipFacet
/// @notice IERC173 ownership with a two-step transfer. transferOwnership only sets a pending owner;
///         ownership changes when that address calls acceptOwnership. Passing address(0) cancels the pending transfer.
///         The diamond owner controls diamondCut, skipRoute, sweepDust and keeper registration, so a typo or
///         zero address must not transfer it immediately. Same scheme as the Orchestrator, adapters, hooks and gateway.
contract OwnershipFacet is IERC173 {
    // Fixed slot for the pending owner, outside DiamondStorage, so it does not affect that layout.
    bytes32 internal constant PENDING_OWNER_SLOT = 0x0918220acb6b763846af2bb1f746870f5c9a4cef7c24d5654154f25fe94da0ed;

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    error NotPendingOwner();

    function transferOwnership(address _newOwner) external override {
        LibDiamond.enforceIsContractOwner();
        _setPending(_newOwner);
        emit OwnershipTransferStarted(LibDiamond.contractOwner(), _newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != _pending()) revert NotPendingOwner();
        _setPending(address(0));
        LibDiamond.setContractOwner(msg.sender);
    }

    function owner() external view override returns (address owner_) {
        owner_ = LibDiamond.contractOwner();
    }

    function pendingOwner() external view returns (address) { return _pending(); }

    function _pending() internal view returns (address p) { bytes32 s = PENDING_OWNER_SLOT; assembly { p := sload(s) } }
    function _setPending(address p) internal { bytes32 s = PENDING_OWNER_SLOT; assembly { sstore(s, p) } }
}
