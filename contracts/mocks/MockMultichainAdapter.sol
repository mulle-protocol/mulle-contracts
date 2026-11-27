// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IInvestmentsV2 } from "../interfaces/IInvestmentsV2.sol";

/// @dev Test stand-in for MultichainAdapter; implements only what the spoke Manager calls.
///      Valuations, NAV and ready payouts are set by tests. No access control.
contract MockMultichainAdapter {
    uint256 public navValue;              // returned by chainNav()
    uint256 public payoutReady;           // returned by receiveReady(), consumed once
    uint256 public pokeCount;
    IInvestmentsV2.AdapterValuation[] internal _vals;

    /// @dev Called by the spoke Manager right after creating the beacon proxy. Holds supplied assets and actually
    ///      returns them on withdrawal, because the Manager accounts by balance change, not by return value.
    IERC20 public asset;
    function initialize(address asset_, uint64, address) external { asset = IERC20(asset_); }

    function _give(uint256 want) internal returns (uint256 got) {
        uint256 bal = address(asset) == address(0) ? 0 : asset.balanceOf(address(this));
        got = want < bal ? want : bal;
        if (got > 0) asset.transfer(msg.sender, got);
    }

    function setNav(uint256 v) external { navValue = v; }
    function setPayoutReady(uint256 v) external { payoutReady = v; }
    /// @dev Add n dummy valuations, to test Response chunking (20 per chunk).
    function setValuationCount(uint256 n) external {
        delete _vals;
        for (uint256 i = 0; i < n; i++) {
            IInvestmentsV2.AdapterValuation storage v = _vals.push();
            v.chainId = uint64(i + 1);
            v.adapter = bytes32(uint256(0x1000 + i));
            v.epochId = i;
        }
    }

    function pokeAdapters() external { pokeCount++; }
    function chainNav() external view returns (uint256) { return navValue; }
    function adapterValuations() external view returns (IInvestmentsV2.AdapterValuation[] memory) { return _vals; }
    function receiveReady(uint256) external returns (uint256 realized) { realized = _give(payoutReady); payoutReady = 0; }
    function supplyAll(uint256 amount, bytes32) external { if (address(asset) != address(0)) asset.transferFrom(msg.sender, address(this), amount); }
    /// @dev Like MultichainAdapter, withdraws only what is available (SYNC, so started = realized).
    function withdrawPayout(uint256 amount, bytes32) external returns (uint256, uint256) { uint256 g = _give(amount); return (g, g); }
    uint256 public payoutOwed;
    function addPayoutOwed(uint256 a) external { payoutOwed += a; }
    function freeAssets() external view returns (uint256) { return address(asset) == address(0) ? 0 : asset.balanceOf(address(this)); }
    function syncAllocation(uint256, address[] calldata, uint16[] calldata) external {}
    address public lastDropped;
    function dropRetired(address a) external { lastDropped = a; }
    /// @dev Same shape as MultichainAdapter.allocation(): reports a chain with an allocation (the Manager keeps moves
    ///      below the minimum transfer amount in the adapter bucket).
    struct LocalAllocation { uint256 weightsVersion; address[] adapters; uint16[] weightBps; }
    function allocation() external view returns (LocalAllocation memory a) {
        a.weightsVersion = 1;
        a.adapters = new address[](1);
        a.adapters[0] = address(this);
        a.weightBps = new uint16[](1);
        a.weightBps[0] = 10_000;
    }
}
