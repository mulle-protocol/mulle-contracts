// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { MirrorYieldAdapter } from "./MirrorYieldAdapter.sol";

/// @title  NamedMockAdapter
/// @notice MirrorYieldAdapter with a settable name(), to tell several mock yield sources of one product apart.
///         Interest and accounting are unchanged from MirrorYieldAdapter.
contract NamedMockAdapter is MirrorYieldAdapter {
    string public displayName;

    function setName(string calldata n) external { displayName = n; } // no access control, like setApr

    function name() external view override returns (string memory) { return displayName; }
}
