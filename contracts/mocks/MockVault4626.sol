// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC4626 } from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";

/// @dev Test ERC-4626. lend(x) moves assets out as if lent, reducing withdrawable liquidity while keeping them in
///      the valuation. A withdraw above the balance reverts in the token transfer, like an illiquid Morpho Vault V2.
contract MockVault4626 is ERC4626 {
    uint256 public lent;
    constructor(IERC20 a) ERC20("Mock Vault", "mV") ERC4626(a) {}
    function totalAssets() public view override returns (uint256) { return IERC20(asset()).balanceOf(address(this)) + lent; }
    function lend(uint256 x) external { lent += x; IERC20(asset()).transfer(address(0xdead), x); }
    function repayLoan(uint256 x) external { lent -= x; IERC20(asset()).transferFrom(msg.sender, address(this), x); }
}
