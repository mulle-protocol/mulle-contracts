// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

interface ISwapVault {
    function asset() external view returns (address);
    function share() external view returns (address);
    function manager() external view returns (address);
    function gate() external view returns (address);
}
interface ISwapManager {
    struct VaultInfo { uint64 productId; uint8 tranche; bool registered; }
    function vaultInfo(address vault) external view returns (VaultInfo memory);
    function lastSharePrice(uint64 productId, uint8 tranche) external view returns (uint256);
}
interface ISwapGate {
    function vaultCfg(address vault) external view returns (bool enabled, address dojang, bytes32 attesterId);
    function check(address who, uint8 action, bytes calldata data) external returns (address partner);
    function directPartner() external view returns (address);
}
interface ISwapDojang { function isVerified(address addr, bytes32 attesterId) external view returns (bool); }

/// @title  InstantSwap
/// @notice Swaps a vault's asset (e.g. USDC) and its shares immediately at the last settled share price,
///         as a deposit/withdraw path that does not wait for settlement.
///         Swaps are limited to the asset and share balances this contract holds. The owner funds it by plain
///         transfer and withdraws with sweep. If one side is short, that direction reverts with
///         InsufficientInventory and users fall back to the vault's requestDeposit / requestRedeem.
///         The price is the Manager's last settled price (lastSharePrice) and changes only at settlement. A user who
///         expects the next settlement to lower the price can withdraw at the current price, and this contract's
///         balance absorbs the difference (drops larger than the fee are not prevented); pause with setPaused then.
///         Fees are bps of the asset amount (depositFeeBps, withdrawFeeBps, set by owner) and stay in this contract.
///         User checks: without `data`, the caller must be Dojang-verified as configured on the vault's InvestorGate
///         (the gate whitelist is not accepted). With `data`, the gate's signature path is used: this contract
///         must be registered on the gate like a vault (gate.setVault(this, true, 0, 0)), and the signed vault
///         field is this contract's address, not the vault's. A signature is therefore valid for every vault
///         enabled here, so deploy one instance per product.
///         The signing key's partner must equal the gate's directPartner (not checked if directPartner is 0),
///         the same rule as for direct vault requests.
///         Swaps bypass the vault, so they are not counted in partner accounting.
contract InstantSwap is Initializable {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_FEE_BPS = 1000; // 10%, same as the vault withdrawal fee cap
    uint256 internal constant WAD = 1e18;
    uint8 private constant ACTION_DEPOSIT = 0; // InvestorGate signature purposes; same values as the gate's ACTION_*
    uint8 private constant ACTION_REDEEM = 1;

    address public owner;
    address public pendingOwner;
    bool public paused;
    uint256 public maxAssets; // max asset amount per swap (asset units, before fee)
    mapping(address vault => bool) public enabled;
    uint16 public depositFeeBps;  // fee taken from assets paid into instantDeposit, in bps
    uint16 public withdrawFeeBps; // fee taken from assets paid out by instantWithdraw, in bps

    event InstantDeposit(address indexed vault, address indexed user, uint256 assets, uint256 shares, uint256 fee);
    event InstantWithdraw(address indexed vault, address indexed user, uint256 shares, uint256 assets, uint256 fee);
    event VaultSet(address indexed vault, bool enabled);
    event PausedSet(bool paused);
    event MaxAssetsSet(uint256 maxAssets);
    event FeesSet(uint16 depositFeeBps, uint16 withdrawFeeBps);
    event Swept(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error ZeroAddress();
    error BadFee();
    error Paused();
    error NotVault();
    error NotVerified(address who);
    error ChannelMismatch(); // signing key's partner is not the gate's directPartner
    error NoPrice();
    error ZeroAmount();
    error OverLimit(uint256 assets, uint256 maxAssets);
    error InsufficientInventory(address token, uint256 have, uint256 need);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor() { _disableInitializers(); }

    function initialize(address owner_, uint256 maxAssets_, uint16 depositFeeBps_, uint16 withdrawFeeBps_) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        maxAssets = maxAssets_;
        emit OwnershipTransferred(address(0), owner_);
        emit MaxAssetsSet(maxAssets_);
        _setFees(depositFeeBps_, withdrawFeeBps_);
    }

    // ── user ──
    /// @notice Pays assets and receives shares immediately: shares = (assets - fee) / last settled price.
    ///         The caller must approve the asset to this contract first.
    function instantDeposit(address vault, uint256 assets) external returns (uint256) { return _deposit(vault, assets, msg.data[0:0]); }

    /// @notice instantDeposit checked by signature. data = gate signature (deposit purpose, vault = this contract).
    ///         Empty data falls back to the Dojang check.
    function instantDeposit(address vault, uint256 assets, bytes calldata data) external returns (uint256) { return _deposit(vault, assets, data); }

    function _deposit(address vault, uint256 assets, bytes calldata data) private returns (uint256 shares) {
        uint256 fee;
        (shares, fee) = quoteDeposit(vault, assets);
        _check(vault, assets, ACTION_DEPOSIT, data);
        if (shares == 0) revert ZeroAmount();
        IERC20 share = IERC20(ISwapVault(vault).share());
        _has(share, shares);
        IERC20(ISwapVault(vault).asset()).safeTransferFrom(msg.sender, address(this), assets);
        share.safeTransfer(msg.sender, shares);
        emit InstantDeposit(vault, msg.sender, assets, shares, fee);
    }

    /// @notice Pays shares and receives assets immediately: assets = shares x last settled price - fee.
    ///         The caller must approve the shares to this contract first.
    function instantWithdraw(address vault, uint256 shares) external returns (uint256) { return _withdraw(vault, shares, msg.data[0:0]); }

    /// @notice instantWithdraw checked by signature. data = gate signature (redeem purpose, vault = this contract).
    ///         Empty data falls back to the Dojang check.
    function instantWithdraw(address vault, uint256 shares, bytes calldata data) external returns (uint256) { return _withdraw(vault, shares, data); }

    function _withdraw(address vault, uint256 shares, bytes calldata data) private returns (uint256 assets) {
        uint256 fee;
        (assets, fee) = quoteWithdraw(vault, shares);
        _check(vault, assets + fee, ACTION_REDEEM, data);
        if (assets == 0) revert ZeroAmount();
        IERC20 asset = IERC20(ISwapVault(vault).asset());
        _has(asset, assets);
        IERC20(ISwapVault(vault).share()).safeTransferFrom(msg.sender, address(this), shares);
        asset.safeTransfer(msg.sender, assets);
        emit InstantWithdraw(vault, msg.sender, shares, assets, fee);
    }

    // ── views ──
    /// @notice Shares and fee (asset units) for instantDeposit(vault, assets). Ignores limits, inventory and user checks.
    function quoteDeposit(address vault, uint256 assets) public view returns (uint256 shares, uint256 fee) {
        fee = Math.mulDiv(assets, depositFeeBps, BPS, Math.Rounding.Ceil);
        shares = Math.mulDiv(assets - fee, WAD, priceOf(vault));
    }

    /// @notice Assets and fee (asset units) for instantWithdraw(vault, shares). Ignores limits, inventory and user checks.
    function quoteWithdraw(address vault, uint256 shares) public view returns (uint256 assets, uint256 fee) {
        uint256 gross = Math.mulDiv(shares, priceOf(vault), WAD);
        fee = Math.mulDiv(gross, withdrawFeeBps, BPS, Math.Rounding.Ceil);
        assets = gross - fee;
    }

    /// @notice Last settled share price of the vault (1e18 = 1.0).
    function priceOf(address vault) public view returns (uint256 px) {
        ISwapManager m = ISwapManager(ISwapVault(vault).manager());
        ISwapManager.VaultInfo memory vi = m.vaultInfo(vault);
        px = m.lastSharePrice(vi.productId, vi.tranche);
        if (px == 0) revert NoPrice();
    }

    /// @notice True if `who` is verified by the Dojang registry configured for this vault on its gate.
    function isVerified(address vault, address who) public view returns (bool) {
        address gate = ISwapVault(vault).gate();
        if (gate == address(0)) return false;
        (, address dojang, bytes32 attesterId) = ISwapGate(gate).vaultCfg(vault);
        return dojang != address(0) && ISwapDojang(dojang).isVerified(who, attesterId);
    }

    // ── admin ──
    function setVault(address vault, bool on) external onlyOwner {
        if (vault == address(0)) revert ZeroAddress();
        enabled[vault] = on;
        emit VaultSet(vault, on);
    }

    function setPaused(bool p) external onlyOwner { paused = p; emit PausedSet(p); }

    function setMaxAssets(uint256 m) external onlyOwner { maxAssets = m; emit MaxAssetsSet(m); }

    /// @notice Sets fee rates in bps, each at most MAX_FEE_BPS.
    function setFees(uint16 depositFeeBps_, uint16 withdrawFeeBps_) external onlyOwner { _setFees(depositFeeBps_, withdrawFeeBps_); }

    function _setFees(uint16 d, uint16 w) private {
        if (d > MAX_FEE_BPS || w > MAX_FEE_BPS) revert BadFee();
        (depositFeeBps, withdrawFeeBps) = (d, w);
        emit FeesSet(d, w);
    }

    /// @notice Withdraws balances (assets, shares, accrued fees). To fund, transfer tokens to this address.
    function sweep(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit Swept(token, to, amount);
    }

    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // No reentrancy guard: this contract keeps no internal accounting (balances only) and handles only the protocol's
    // share tokens and product assets. Add one before enabling a vault whose asset has transfer callbacks.
    function _check(address vault, uint256 assetValue, uint8 action, bytes calldata data) private {
        if (paused) revert Paused();
        if (!enabled[vault]) revert NotVault();
        if (assetValue == 0) revert ZeroAmount();
        if (assetValue > maxAssets) revert OverLimit(assetValue, maxAssets);
        if (data.length == 0) {
            if (!isVerified(vault, msg.sender)) revert NotVerified(msg.sender);
            return;
        }
        // Signature path: the gate checks signature, expiry and reuse (and reverts NotVault if this contract is not registered)
        ISwapGate gate = ISwapGate(ISwapVault(vault).gate());
        if (address(gate) == address(0)) revert NotVerified(msg.sender);
        address signedBy = gate.check(msg.sender, action, data);
        address expected = gate.directPartner();
        if (expected != address(0) && signedBy != expected) revert ChannelMismatch();
    }

    function _has(IERC20 token, uint256 need) private view {
        uint256 have = token.balanceOf(address(this));
        if (have < need) revert InsufficientInventory(address(token), have, need);
    }
}
