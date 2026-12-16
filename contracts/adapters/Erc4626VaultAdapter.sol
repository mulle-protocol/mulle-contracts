// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IAdapter, SettleMode } from "../interfaces/IAdapter.sol";
import { MsgCodec } from "../MsgCodec.sol";
import { IMorpho, Id, MarketParams, Market } from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import { SharesMathLib } from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";
import { MarketParamsLib } from "@morpho-org/morpho-blue/src/libraries/MarketParamsLib.sol";

/// @notice Subset of ERC-4626 used by this adapter (maxWithdraw/maxRedeem are not used: Morpho Vault V2 always returns 0).
interface IVault4626 {
    function asset() external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function deposit(uint256 assets, address onBehalf) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address onBehalf) external returns (uint256 shares);
}
/// @notice Morpho Vault V2 liquidity path: withdrawals come only from vault idle, then the liquidityAdapter
///         (a Morpho market whose MarketParams are in liquidityData).
interface IVaultV2Liquidity {
    function liquidityAdapter() external view returns (address);
    function liquidityData() external view returns (bytes memory);
}
interface IMorphoMarketAdapter { function morpho() external view returns (address); }

/// @title  Erc4626VaultAdapter - simple deposit adapter for an ERC-4626 vault (including Morpho Vault V2); can serve as
///         the product's reserve slot
/// @notice Supply: requestSupply deposits into the vault immediately (SYNC). If the vault rejects (cap, pause), funds stay
///         idle and rebalance() (anyone, called by pokeAdapters) retries. Withdraw: idle first, then vault withdraw (SYNC,
///         sent directly to the controller). If the vault reverts for lack of liquidity, it retries with what can be
///         withdrawn now (vault idle + remaining liquidity in the liquidityAdapter market), and otherwise returns idle only;
///         MultichainAdapter records the shortfall and withdraws it later. No ASYNC.
///         Valuation = idle + previewRedeem(held shares). payoutFirst (owner) tells MultichainAdapter to draw redeem
///         payouts from this adapter first.
/// @dev    Used only behind Proxy1967 (initialize's msg.sender becomes owner). The vault is trusted; approval is granted
///         per deposit for that amount only.
contract Erc4626VaultAdapter is Initializable, IAdapter {
    using SafeERC20 for IERC20;

    IERC20 public assetToken;
    IVault4626 public vault;
    address public owner;
    address public controller;   // MultichainAdapter
    bool public payoutFirst;     // draw redeem payouts from this adapter first (reserve)
    address public pendingOwner; // two-step ownership transfer; appended at the end of storage

    event ControllerSet(address controller);
    event PayoutFirstSet(bool on);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event Supplied(bytes32 indexed requestId, uint256 assets, uint256 deposited);
    event Deposited(uint256 assets, uint256 shares);
    event WithdrawRequested(bytes32 indexed requestId, uint256 requested, uint256 realized);

    error NotOwner();
    error NotPendingOwner();
    error NotController();
    error ControllerLocked();
    error SyncOnly();
    error OutOfGas();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyController() { if (msg.sender != controller) revert NotController(); _; }

    constructor() { _disableInitializers(); }

    function initialize(address vault_) external initializer {
        vault = IVault4626(vault_);
        assetToken = IERC20(IVault4626(vault_).asset());
        owner = msg.sender;
    }

    /// @notice Controller can be set only once; otherwise the owner could point it at itself and withdraw the position.
    function setController(address c) external onlyOwner {
        if (controller != address(0)) revert ControllerLocked();
        controller = c;
        emit ControllerSet(c);
    }
    function setPayoutFirst(bool on) external onlyOwner { payoutFirst = on; emit PayoutFirstSet(on); }
    /// @notice Two-step ownership transfer: takes effect only when the new owner calls acceptOwnership (protects against
    ///         a mistyped address). address(0) cancels.
    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }

    function name() external view returns (string memory) { return IERC20Metadata(address(vault)).name(); }
    function asset() external view returns (address) { return address(assetToken); }

    // Supply

    function requestSupply(uint256 assets, bytes32 requestId, address, address) external onlyController returns (uint256, SettleMode) {
        if (assetToken.allowance(msg.sender, address(this)) >= assets) assetToken.safeTransferFrom(msg.sender, address(this), assets);
        emit Supplied(requestId, assets, _depositIdle());
        return (0, SettleMode.SYNC);
    }

    /// @notice Anyone (called by pokeAdapters before settlement). Re-deposits idle funds the vault previously rejected.
    function rebalance() external { _depositIdle(); }

    /// @dev Tries to deposit all idle funds; on failure they stay idle (valued at face, withdrawn first). Returns the amount deposited.
    function _depositIdle() internal returns (uint256 amt) {
        amt = assetToken.balanceOf(address(this));
        if (amt == 0) return 0;
        assetToken.forceApprove(address(vault), amt);
        try vault.deposit(amt, address(this)) returns (uint256 sh) { emit Deposited(amt, sh); } catch { amt = 0; }
        assetToken.forceApprove(address(vault), 0);
    }

    // Withdraw (SYNC)

    /// @notice Idle first, then vault withdraw (sent directly to the controller). realized = total sent (may be less than requested).
    function requestWithdraw(uint256 assets, bytes32 requestId, address, address)
        external onlyController returns (uint256, SettleMode, uint256 realized)
    {
        realized = Math.min(assetToken.balanceOf(address(this)), assets);
        if (realized != 0) assetToken.safeTransfer(controller, realized);
        uint256 want = Math.min(assets - realized, vault.previewRedeem(vault.balanceOf(address(this))));
        if (want != 0 && !_withdraw(want)) {
            uint256 liq;
            try this.liquidity() returns (uint256 l) { liq = l; } catch {} // if the liquidity path cannot be read, idle only
            want = Math.min(want, liq);
            if (want != 0 && !_withdraw(want)) want = 0;
        }
        realized += want;
        emit WithdrawRequested(requestId, assets, realized);
        return (0, SettleMode.SYNC, realized);
    }

    function _withdraw(uint256 a) internal returns (bool ok) {
        uint256 g = gasleft();
        try vault.withdraw(a, controller, address(this)) { ok = true; } catch {
            if (gasleft() < g / 16) revert OutOfGas(); // do not treat out-of-gas as "no liquidity" (same rule as MultichainAdapter)
        }
    }

    /// @notice Upper bound on assets withdrawable from the vault now: vault idle + (Vault V2) what the liquidityAdapter can
    ///         withdraw from its Morpho market (the smaller of its supply and the market's remaining liquidity). Non-V2 vaults:
    ///         vault idle only. Approximate (interest not accrued); the withdrawal itself is authoritative.
    function liquidity() public view returns (uint256 liq) {
        liq = assetToken.balanceOf(address(vault));
        try IVaultV2Liquidity(address(vault)).liquidityAdapter() returns (address la) {
            if (la == address(0)) return liq;
            MarketParams memory mp = abi.decode(IVaultV2Liquidity(address(vault)).liquidityData(), (MarketParams));
            IMorpho morpho = IMorpho(IMorphoMarketAdapter(la).morpho());
            Id id = MarketParamsLib.id(mp);
            Market memory m = morpho.market(id);
            uint256 ss = morpho.position(id, la).supplyShares;
            liq += Math.min(SharesMathLib.toAssetsDown(ss, m.totalSupplyAssets, m.totalSupplyShares), m.totalSupplyAssets - m.totalBorrowAssets);
        } catch {}
    }

    function isReady(uint256) external pure returns (bool) { return false; }
    function claim(uint256) external pure returns (uint256) { revert SyncOnly(); }
    function claimBatch(uint256[] calldata) external pure returns (uint256) { revert SyncOnly(); }
    function pendingRequests() external pure returns (uint256[] memory) { return new uint256[](0); }
    function pendingSupplies() external pure returns (uint256[] memory) { return new uint256[](0); }
    function pendingWithdraws() external pure returns (uint256[] memory) { return new uint256[](0); }

    // Valuation

    function totalAssets() public view returns (uint256) {
        return assetToken.balanceOf(address(this)) + vault.previewRedeem(vault.balanceOf(address(this)));
    }

    function assetPositions() external view returns (MsgCodec.AssetPosition[] memory pos) {
        uint256 amt = totalAssets();
        pos = new MsgCodec.AssetPosition[](1);
        pos[0] = MsgCodec.AssetPosition(address(assetToken), amt, 1e18, amt, true);
    }
}
