// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IPredictionMarket
/// @notice Shared types and resolver callback interface for ClosingBell binary equity prediction markets.
interface IPredictionMarket {
    enum Outcome {
        Unresolved,
        Yes,
        No,
        Invalid
    }

    struct MarketConfig {
        string ticker;
        string question;
        address collateral;
        address resolver;
        address priceFeed;
        address stockToken;
        bool stripMultiplier;
        bool isGreaterOrEqual;
        uint256 strikePrice; // 8-decimal USD strike price
        uint64 bettingCloseTime;
        uint64 resolveTime;
        uint32 maxStaleness;
        uint32 invalidGracePeriod;
        uint16 feeBps;
    }

    function getConfig() external view returns (MarketConfig memory);

    function outcome() external view returns (Outcome);

    function resolve(Outcome finalOutcome, uint256 settlementPrice, uint80 roundId) external;
}
