// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IReenterSwap { function instantWithdrawPartner(address vault, uint256 shares, bytes calldata data, address partnerToken) external returns (uint256); }

/// @dev Test only: a faulty partner token with just the shape a vault can register (vault, partner).
///      mode 0: wrap and unwrap move nothing. mode 1: unwrap calls InstantSwap once more, then returns the shares once.
contract MockReentrantPartnerToken {
    address public vault;
    address public partner;
    IERC20 public share;
    address public swap;
    uint8 public mode;
    bool private entered;

    constructor(address vault_, address partner_, IERC20 share_, address swap_) { (vault, partner, share, swap) = (vault_, partner_, share_, swap_); }

    function setMode(uint8 m) external { mode = m; }
    function transferFrom(address, address, uint256) external pure returns (bool) { return true; }
    function wrap(uint256, address) external {}
    function unwrap(uint256 amount, address to) external {
        if (mode == 0) return;
        if (!entered) {
            entered = true;
            IReenterSwap(swap).instantWithdrawPartner(vault, amount, "", address(this));
            return;
        }
        share.transfer(to, amount);
    }
}
