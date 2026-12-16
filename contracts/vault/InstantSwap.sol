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
    function isPartnerToken(address token) external view returns (bool);
}
interface ISwapPartnerToken {
    function partner() external view returns (address);
    function wrap(uint256 amount, address to) external;
    function unwrap(uint256 amount, address to) external;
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
///         These swaps bypass the vault, so this path is not counted in partner accounting.
///         Partner path: the functions that take a partnerToken (a PartnerShareToken registered on that vault) pay and
///         take that partner's wrapped token instead of the share. A deposit wraps the share into that token for the
///         user, and a withdrawal takes the wrapped token and unwraps it, so the volume counts toward that partner
///         (the wrapped token's supply).
///         The check is Dojang (no data) or a signature by that token's partner key (with data). Keys of other
///         partners and the directPartner key are not accepted.
///         Price, fees, limit and balances are the same as the regular path. Balances hold only shares and assets
///         (no wrapped tokens).
///         The partner path accepts only tokens the owner enabled with setPartnerToken (off by default). To stop one
///         partner, disable its token (its vault path stays open).
///         A signature carries no path or token: one issued for the partner path also works for that partner's other
///         tokens and, on a gate whose directPartner is 0, for the regular path (instantDeposit, instantWithdraw).
///         A gate that issues partner signatures must set directPartner.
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
    mapping(address partnerToken => bool) public partnerTokenOn; // PartnerShareTokens with the partner path enabled (off by default)
    uint256 private _lock; // reentrancy lock: 2 = a swap function is running
    uint256 public minAssets; // min asset amount per swap (in assets, before fees). 0 = no minimum. Appended at the end of storage

    event InstantDeposit(address indexed vault, address indexed user, uint256 assets, uint256 shares, uint256 fee);
    event InstantWithdraw(address indexed vault, address indexed user, uint256 shares, uint256 assets, uint256 fee);
    event InstantDepositPartner(address indexed vault, address indexed partnerToken, address indexed user, uint256 assets, uint256 shares, uint256 fee);
    event InstantWithdrawPartner(address indexed vault, address indexed partnerToken, address indexed user, uint256 shares, uint256 assets, uint256 fee);
    event VaultSet(address indexed vault, bool enabled);
    event PartnerTokenSet(address indexed partnerToken, bool on);
    event PausedSet(bool paused);
    event MaxAssetsSet(uint256 maxAssets);
    event MinAssetsSet(uint256 minAssets);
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
    error ChannelMismatch(); // signing key's partner is not the gate's directPartner (on the partner path, the token's partner)
    error BadPartnerToken(); // not a PartnerShareToken registered on that vault
    error PartnerTokenOff(); // the owner has not enabled the partner path for this token
    error WrapMismatch();    // wrap or unwrap moved a different share amount than requested
    error Reentered();
    error NoPrice();
    error ZeroAmount();
    error OverLimit(uint256 assets, uint256 maxAssets);
    error UnderLimit(uint256 assets, uint256 minAssets);
    error InsufficientInventory(address token, uint256 have, uint256 need);

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    /// @dev Shared by the six swap functions. A reentry during a partner token's wrap or unwrap would let one incoming
    ///      share amount pass the balance checks more than once.
    modifier nonReentrant() {
        if (_lock == 2) revert Reentered();
        _lock = 2;
        _;
        _lock = 1;
    }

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
    function instantDeposit(address vault, uint256 assets) external nonReentrant returns (uint256) { return _deposit(vault, assets, msg.data[0:0]); }

    /// @notice instantDeposit checked by signature. data = gate signature (deposit purpose, vault = this contract).
    ///         Empty data falls back to the Dojang check.
    function instantDeposit(address vault, uint256 assets, bytes calldata data) external nonReentrant returns (uint256) { return _deposit(vault, assets, data); }

    function _deposit(address vault, uint256 assets, bytes calldata data) private returns (uint256 shares) {
        uint256 fee;
        (shares, fee) = quoteDeposit(vault, assets);
        _check(vault, assets, ACTION_DEPOSIT, data, address(0));
        if (shares == 0) revert ZeroAmount();
        IERC20 share = IERC20(ISwapVault(vault).share());
        _has(share, shares);
        IERC20(ISwapVault(vault).asset()).safeTransferFrom(msg.sender, address(this), assets);
        share.safeTransfer(msg.sender, shares);
        emit InstantDeposit(vault, msg.sender, assets, shares, fee);
    }

    /// @notice Partner-path deposit: the user receives the same amount of partnerToken (that vault's PartnerShareToken)
    ///         instead of shares. data = gate signature by that token's partner key (deposit purpose, vault = this
    ///         contract). Empty data falls back to the Dojang check.
    function instantDepositPartner(address vault, uint256 assets, bytes calldata data, address partnerToken) external nonReentrant returns (uint256 shares) {
        if (partnerToken == address(0)) revert BadPartnerToken();
        uint256 fee;
        (shares, fee) = quoteDeposit(vault, assets);
        _check(vault, assets, ACTION_DEPOSIT, data, partnerToken);
        if (shares == 0) revert ZeroAmount();
        IERC20 share = IERC20(ISwapVault(vault).share());
        _has(share, shares);
        IERC20(ISwapVault(vault).asset()).safeTransferFrom(msg.sender, address(this), assets);
        // Check by balance that wrap took exactly `shares`; taking less would leave more wrapped tokens than held shares
        uint256 before = share.balanceOf(address(this));
        share.forceApprove(partnerToken, shares);
        ISwapPartnerToken(partnerToken).wrap(shares, msg.sender);
        if (share.balanceOf(address(this)) + shares != before) revert WrapMismatch();
        share.forceApprove(partnerToken, 0);
        emit InstantDepositPartner(vault, partnerToken, msg.sender, assets, shares, fee);
    }

    /// @notice Pays shares and receives assets immediately: assets = shares x last settled price - fee.
    ///         The caller must approve the shares to this contract first.
    function instantWithdraw(address vault, uint256 shares) external nonReentrant returns (uint256) { return _withdraw(vault, shares, msg.data[0:0]); }

    /// @notice instantWithdraw checked by signature. data = gate signature (redeem purpose, vault = this contract).
    ///         Empty data falls back to the Dojang check.
    function instantWithdraw(address vault, uint256 shares, bytes calldata data) external nonReentrant returns (uint256) { return _withdraw(vault, shares, data); }

    function _withdraw(address vault, uint256 shares, bytes calldata data) private returns (uint256 assets) {
        uint256 fee;
        (assets, fee) = quoteWithdraw(vault, shares);
        _check(vault, assets + fee, ACTION_REDEEM, data, address(0));
        if (assets == 0) revert ZeroAmount();
        IERC20 asset = IERC20(ISwapVault(vault).asset());
        _has(asset, assets);
        IERC20(ISwapVault(vault).share()).safeTransferFrom(msg.sender, address(this), shares);
        asset.safeTransfer(msg.sender, assets);
        emit InstantWithdraw(vault, msg.sender, shares, assets, fee);
    }

    /// @notice Partner-path withdrawal: the user pays `shares` of partnerToken instead of shares (approve it to this
    ///         contract first). This contract unwraps it and keeps the shares.
    ///         data = gate signature by that token's partner key (redeem purpose, vault = this contract). Empty data
    ///         falls back to the Dojang check.
    function instantWithdrawPartner(address vault, uint256 shares, bytes calldata data, address partnerToken) external nonReentrant returns (uint256 assets) {
        if (partnerToken == address(0)) revert BadPartnerToken();
        uint256 fee;
        (assets, fee) = quoteWithdraw(vault, shares);
        _check(vault, assets + fee, ACTION_REDEEM, data, partnerToken);
        if (assets == 0) revert ZeroAmount();
        IERC20 asset = IERC20(ISwapVault(vault).asset());
        _has(asset, assets);
        // Check the received shares by balance before paying assets; otherwise an unwrap that returns no shares would pay out assets alone
        IERC20 share = IERC20(ISwapVault(vault).share());
        uint256 before = share.balanceOf(address(this));
        IERC20(partnerToken).safeTransferFrom(msg.sender, address(this), shares);
        ISwapPartnerToken(partnerToken).unwrap(shares, address(this));
        if (share.balanceOf(address(this)) != before + shares) revert WrapMismatch();
        asset.safeTransfer(msg.sender, assets);
        emit InstantWithdrawPartner(vault, partnerToken, msg.sender, shares, assets, fee);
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

    /// @notice Enables or disables the partner path for a PartnerShareToken. Vault registration (isPartnerToken) is
    ///         checked separately on every call.
    function setPartnerToken(address partnerToken, bool on) external onlyOwner {
        if (partnerToken == address(0)) revert ZeroAddress();
        partnerTokenOn[partnerToken] = on;
        emit PartnerTokenSet(partnerToken, on);
    }

    function setPaused(bool p) external onlyOwner { paused = p; emit PausedSet(p); }

    function setMaxAssets(uint256 m) external onlyOwner { maxAssets = m; emit MaxAssetsSet(m); }
    function setMinAssets(uint256 m) external onlyOwner { minAssets = m; emit MinAssetsSet(m); }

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

    /// @dev partnerToken 0 = regular path (signature by the directPartner key). Otherwise it must be a PartnerShareToken
    ///      registered on that vault and enabled by the owner, and the signature must come from that token's partner key.
    function _check(address vault, uint256 assetValue, uint8 action, bytes calldata data, address partnerToken) private {
        if (paused) revert Paused();
        if (!enabled[vault]) revert NotVault();
        if (partnerToken != address(0)) {
            if (!ISwapVault(vault).isPartnerToken(partnerToken)) revert BadPartnerToken();
            if (!partnerTokenOn[partnerToken]) revert PartnerTokenOff();
        }
        if (assetValue == 0) revert ZeroAmount();
        if (assetValue > maxAssets) revert OverLimit(assetValue, maxAssets);
        if (assetValue < minAssets) revert UnderLimit(assetValue, minAssets);
        if (data.length == 0) {
            if (!isVerified(vault, msg.sender)) revert NotVerified(msg.sender);
            return;
        }
        // Signature path: the gate checks signature, expiry and reuse (and reverts NotVault if this contract is not registered)
        ISwapGate gate = ISwapGate(ISwapVault(vault).gate());
        if (address(gate) == address(0)) revert NotVerified(msg.sender);
        address signedBy = gate.check(msg.sender, action, data);
        if (partnerToken != address(0)) {
            // The partner path cannot skip this match: only that token's partner key
            if (signedBy != ISwapPartnerToken(partnerToken).partner()) revert ChannelMismatch();
            return;
        }
        address expected = gate.directPartner();
        if (expected != address(0) && signedBy != expected) revert ChannelMismatch();
    }

    function _has(IERC20 token, uint256 need) private view {
        uint256 have = token.balanceOf(address(this));
        if (have < need) revert InsufficientInventory(address(token), have, need);
    }
}
