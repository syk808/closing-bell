// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IRobinhoodStockToken} from "../interfaces/IRobinhoodStockToken.sol";

/// @title MockRobinhoodStockToken
/// @notice Mock tokenized stock exposing `uiMultiplier()` (18 decimals) for testing dividend/split normalization.
contract MockRobinhoodStockToken is IRobinhoodStockToken {
    uint256 public override uiMultiplier;
    string public symbol;

    constructor(string memory symbol_, uint256 initialMultiplier) {
        symbol = symbol_;
        uiMultiplier = initialMultiplier;
    }

    function setUiMultiplier(uint256 newMultiplier) external {
        uiMultiplier = newMultiplier;
    }
}
