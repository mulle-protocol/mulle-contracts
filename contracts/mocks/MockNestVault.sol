// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title  MockNestVault
/// @notice Mock of the Nest vault (nOPAL) for testnets, with the same functions NestVaultAdapter calls.
///         This one contract acts as the vault, the share token and the ComplianceProxy (share() = cp = address(this)).
///         Deposit: accepts any attestation data. Instant redeem: 0.15% fee, limited to vault cash excluding
///         reserved claimable assets. Queued redeem: requestRedeem, then the owner (operator role) calls
///         fulfillRedeem, then redeem. The owner raises the rate with setRate and must send the extra USDC needed
///         for redemptions to the vault.
contract MockNestVault is ERC20 {
    using SafeERC20 for IERC20;

    IERC20 public immutable assetToken;
    address public owner;
    uint256 public rate = 1e18;                    // assets per share (1e18 = 1:1 when both have 6 decimals)
    uint32[3] public feePpm = [uint32(1_500), 0, 150]; // kind 0 instant, 1 deposit, 2 queued; same values as the real vault
    mapping(address => uint256) public pendingOf;  // shares waiting in the redeem queue
    mapping(address => uint256) public claimShares;
    mapping(address => uint256) public claimAssets;
    uint256 public reserved;                       // total claimable assets (excluded from the instant redeem buffer)
    bool public redeemPaused;                      // pauses queued redeem requests (simulates requestRedeem reverting)

    event RateSet(uint256 rate);
    event RedeemRequested(address indexed controller, uint256 shares);
    event RedeemFulfilled(address indexed controller, uint256 shares, uint256 assets);

    error NotOwner();
    error NoBuffer();
    error RedeemPaused();

    constructor(address asset_) ERC20("Nest BlackOpal Vault (mock)", "nOPAL-m") {
        assetToken = IERC20(asset_);
        owner = msg.sender;
    }

    function decimals() public pure override returns (uint8) { return 6; }
    function asset() external view returns (address) { return address(assetToken); }
    function share() external view returns (address) { return address(this); }
    function fees(uint8 kind) external view returns (uint32, uint256) { return (feePpm[kind], 0); }

    function setRate(uint256 r) external { if (msg.sender != owner) revert NotOwner(); rate = r; emit RateSet(r); }

    function convertToAssets(uint256 s) public view returns (uint256) { return Math.mulDiv(s, rate, 1e18); }
    function convertToShares(uint256 a) public view returns (uint256) { return Math.mulDiv(a, 1e18, rate); }
    function previewDeposit(uint256 a) external view returns (uint256) { return convertToShares(a); }

    /// @notice Same shape as ComplianceProxy.deposit. The attestation is not checked.
    function deposit(address, uint256 assets, address receiver, address, bytes calldata) external returns (uint256 s) {
        s = convertToShares(assets);
        assetToken.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, s);
    }

    function instantRedeem(uint256 shares, address receiver, address owner_) external returns (uint256 net, uint256 fee) {
        uint256 gross = convertToAssets(shares);
        if (gross > assetToken.balanceOf(address(this)) - reserved) revert NoBuffer();
        _take(owner_, shares);
        _burn(address(this), shares);
        fee = gross * feePpm[0] / 1e6;
        net = gross - fee;
        assetToken.safeTransfer(receiver, net); // the fee stays in the vault
    }

    function setRedeemPaused(bool p) external { if (msg.sender != owner) revert NotOwner(); redeemPaused = p; }

    function requestRedeem(uint256 shares, address controller, address owner_) external returns (uint256) {
        if (redeemPaused) revert RedeemPaused();
        _take(owner_, shares);
        pendingOf[controller] += shares;
        emit RedeemRequested(controller, shares);
        return 0;
    }

    /// @notice Operator fulfills a queued redeem: assets at the current rate minus the queue fee become claimable.
    function fulfillRedeem(address controller, uint256 shares) external returns (uint256 assets) {
        if (msg.sender != owner) revert NotOwner();
        pendingOf[controller] -= shares;
        _burn(address(this), shares);
        uint256 gross = convertToAssets(shares);
        assets = gross - gross * feePpm[2] / 1e6;
        claimShares[controller] += shares;
        claimAssets[controller] += assets;
        reserved += assets;
        emit RedeemFulfilled(controller, shares, assets);
    }

    function pendingRedeemRequest(uint256, address controller) external view returns (uint256) { return pendingOf[controller]; }
    function maxWithdraw(address controller) external view returns (uint256) { return claimAssets[controller]; }
    function claimableRedeemRequest(uint256, address controller) external view returns (uint256) { return claimShares[controller]; }

    /// @notice Claim fulfilled assets, pro rata by shares from the claimable pool.
    function redeem(uint256 shares, address receiver, address controller) external returns (uint256 assets) {
        require(msg.sender == controller, "controller");
        assets = Math.mulDiv(claimAssets[controller], shares, claimShares[controller]);
        claimShares[controller] -= shares;
        claimAssets[controller] -= assets;
        reserved -= assets;
        assetToken.safeTransfer(receiver, assets);
    }

    function _take(address from, uint256 shares) internal {
        if (msg.sender != from) _spendAllowance(from, msg.sender, shares);
        _transfer(from, address(this), shares);
    }
}
