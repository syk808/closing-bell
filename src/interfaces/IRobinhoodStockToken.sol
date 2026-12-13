// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IRobinhoodStockToken
/// @notice Minimal interface for Robinhood Chain tokenized equities exposing `uiMultiplier()`.
/// @dev Chainlink tokenized-equity feeds report Total Return Value = Underlying Equity Price * uiMultiplier() / 1e18.
interface IRobinhoodStockToken {
    function uiMultiplier() external view returns (uint256);
}
