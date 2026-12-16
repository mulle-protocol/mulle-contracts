// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IUsdcConverter } from "../interfaces/IUsdcConverter.sol";

/// @title  PairedUsdcConverter - holding contract that swaps two USDC tokens 1:1 (for a single adapter)
/// @notice Swaps the product asset (CCCP USDC) and Etherfuse settlement USDC (Circle USDC) in equal amounts. The owner
///         deposits the tokens to hand out in advance (a plain transfer). Tokens received accumulate here and the owner
///         takes them out. No fee.
///         Only the set adapter can call convert: if anyone could, they could swap one deposited token for the other and
///         empty the amount the adapter needs.
///         Reverts when the balance is short; the adapter's funds stay in the adapter.
/// @dev    Use only behind Proxy1967. The two tokens must have the same decimals.
///         If a separate on-chain 1:1 conversion path appears, the adapter's converter is replaced with a contract that
///         wraps that path as IUsdcConverter.
contract PairedUsdcConverter is Initializable, IUsdcConverter {
    using SafeERC20 for IERC20;

    address public owner;
    address public pendingOwner;
    address public adapter; // the only address that can call convert; set once
    IERC20 public tokenA;
    IERC20 public tokenB;

    event AdapterSet(address adapter);
    event Converted(address indexed from, address indexed to, uint256 amount);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error NotAdapter();
    error AdapterLocked();
    error BadPair();
    error DecimalsMismatch();
    error ZeroAddress();
    error ConvertShort(uint256 have, uint256 need);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); } // the implementation is not used directly; only behind Proxy1967

    function initialize(address owner_, address tokenA_, address tokenB_) external initializer {
        if (owner_ == address(0) || tokenA_ == address(0) || tokenB_ == address(0)) revert ZeroAddress();
        if (tokenA_ == tokenB_) revert BadPair();
        if (IERC20Metadata(tokenA_).decimals() != IERC20Metadata(tokenB_).decimals()) revert DecimalsMismatch();
        (owner, tokenA, tokenB) = (owner_, IERC20(tokenA_), IERC20(tokenB_));
    }

    /// @notice The adapter allowed to call convert; set once. If it could change, the owner could set another address and cut
    ///         off the adapter's conversions.
    function setAdapter(address a) external onlyOwner {
        if (adapter != address(0)) revert AdapterLocked();
        if (a == address(0)) revert ZeroAddress();
        adapter = a;
        emit AdapterSet(a);
    }

    function convert(address from, address to, uint256 amount, uint256 minOut) external returns (uint256 out) {
        if (msg.sender != adapter) revert NotAdapter();
        bool aToB = from == address(tokenA) && to == address(tokenB);
        if (!aToB && !(from == address(tokenB) && to == address(tokenA))) revert BadPair();
        uint256 have = IERC20(to).balanceOf(address(this));
        if (have < amount || amount < minOut) revert ConvertShort(have, amount > minOut ? amount : minOut);
        IERC20(from).safeTransferFrom(msg.sender, address(this), amount);
        IERC20(to).safeTransfer(msg.sender, amount);
        emit Converted(from, to, amount);
        return amount;
    }

    /// @notice Takes out accumulated or deposited tokens (owner).
    function withdraw(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit Withdrawn(token, to, amount);
    }

    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }
}
