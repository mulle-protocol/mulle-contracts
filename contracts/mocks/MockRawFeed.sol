// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

/// @notice Test price feed: returns the five latestRoundData values as is, without type checks (can produce responses such
///         as a roundId with high bits set).
contract MockRawFeed {
    uint8 public decimals = 8;
    uint256[5] public words;
    function set(uint256[5] calldata v) external { words = v; }
    function latestRoundData() external view returns (uint256, uint256, uint256, uint256, uint256) {
        return (words[0], words[1], words[2], words[3], words[4]);
    }
}
