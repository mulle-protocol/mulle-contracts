// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Test proxy for implementations that call _disableInitializers in the constructor (e.g. OrchestratorHub).
contract TestProxy is ERC1967Proxy {
    constructor(address impl, bytes memory data) ERC1967Proxy(impl, data) {}
}
