// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Test token; anyone can mint.
contract MockERC20 is ERC20 {
    constructor() ERC20("Mock USD", "mUSD") {}
    uint8 private dec = 18;
    function mint(address to, uint256 amount) external { _mint(to, amount); }
    function setDecimals(uint8 d) external { dec = d; }
    function decimals() public view override returns (uint8) { return dec; }
}
