// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IAdapter } from "../interfaces/IAdapter.sol";
import { SettleMode } from "../interfaces/IAdapter.sol";

/// @notice Test yield adapter. Supply and withdraw modes can be switched between SYNC and ASYNC with setModes
///         (the core accepts only SYNC supply). Assets are held as is; minting the asset to this contract simulates
///         yield. No access control.
/// @dev    Upgradeable base used behind Proxy1967.
contract MockYieldAdapter is Initializable, IAdapter {
    using SafeERC20 for IERC20;

    IERC20 public assetToken;
    address public controller;
    SettleMode public supplyMode;
    SettleMode public withdrawMode;

    struct P { uint8 kind; uint256 amount; bool ready; bool claimed; } // kind: 1 = supply, 2 = withdraw
    uint256 public nextId;
    mapping(uint256 => P) public pend;

    constructor() {
        _disableInitializers(); // use only behind Proxy1967
    }

    /// @dev onlyInitializing: called only via super.initialize() from a child's initializer (e.g. MirrorYieldAdapter).
    function initialize(address asset_) public virtual onlyInitializing {
        assetToken = IERC20(asset_);
        nextId = 1;
    }

    function setController(address c) external { controller = c; }
    function setModes(SettleMode d, SettleMode w) external { supplyMode = d; withdrawMode = w; }
    function setReady(uint256 id) external { pend[id].ready = true; }

    function name() external view virtual returns (string memory) { return "Mock Yield Adapter"; }
    function asset() external view returns (address) { return address(assetToken); }

    address public lastSupplyUser;   // user of the last supply (for tests)
    address public lastSupplyVault;  // vault of the last supply
    address public lastWithdrawVault;
    address public lastWithdrawUser; // user of the last withdrawal
    mapping(uint256 => address) public userOf; // user per ASYNC request id

    function requestSupply(uint256 assets, bytes32, address user, address vault) public virtual returns (uint256, SettleMode) {
        assetToken.safeTransferFrom(msg.sender, address(this), assets); // pull the controller's approved amount
        lastSupplyUser = user; lastSupplyVault = vault;
        if (supplyMode == SettleMode.SYNC) return (0, SettleMode.SYNC); // SYNC: supply completes here
        uint256 id = nextId++;
        pend[id] = P(1, assets, false, false);
        userOf[id] = user;
        return (id, SettleMode.ASYNC);
    }

    function requestWithdraw(uint256 assets, bytes32, address user, address vault) public virtual returns (uint256, SettleMode, uint256) {
        lastWithdrawUser = user; lastWithdrawVault = vault;
        if (withdrawMode == SettleMode.SYNC) {
            assetToken.safeTransfer(controller, assets);
            return (0, SettleMode.SYNC, assets);
        }
        uint256 id = nextId++;
        pend[id] = P(2, assets, false, false);
        userOf[id] = user;
        return (id, SettleMode.ASYNC, 0);
    }

    function isReady(uint256 id) external view returns (bool) { return pend[id].ready; }

    function claim(uint256 id) public virtual returns (uint256) {
        P storage p = pend[id];
        require(p.ready && !p.claimed, "not ready");
        p.claimed = true;
        if (p.kind == 2) assetToken.safeTransfer(controller, p.amount); // withdrawal: send to the controller
        return p.amount;
    }

    function claimBatch(uint256[] calldata ids) external returns (uint256 total) {
        for (uint256 i; i < ids.length; i++) total += claim(ids[i]);
    }

    function pendingRequests() external view returns (uint256[] memory) { return _pending(0); }
    function pendingSupplies() external view returns (uint256[] memory) { return _pending(1); }
    function pendingWithdraws() external view returns (uint256[] memory) { return _pending(2); }

    function _pending(uint8 kind) internal view returns (uint256[] memory ids) {
        uint256 n = nextId; uint256 cnt;
        for (uint256 i = 1; i < n; i++) if (pend[i].kind != 0 && !pend[i].claimed && (kind == 0 || pend[i].kind == kind)) cnt++;
        ids = new uint256[](cnt); uint256 j;
        for (uint256 i = 1; i < n; i++) if (pend[i].kind != 0 && !pend[i].claimed && (kind == 0 || pend[i].kind == kind)) ids[j++] = i;
    }

    function totalAssets() external view virtual returns (uint256) { return assetToken.balanceOf(address(this)); }

    /// @notice Simulate a loss by removing held assets.
    function simulateLoss(address to, uint256 amount) external { assetToken.safeTransfer(to, amount); }
}
