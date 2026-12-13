// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @title MockEquityFeed
/// @notice Chainlink V3-compatible historical price feed for local tests and Robinhood Chain Testnet demos.
contract MockEquityFeed is IAggregatorV3 {
    struct Round {
        int256 answer;
        uint256 startedAt;
        uint256 updatedAt;
        uint80 answeredInRound;
    }

    uint8 private immutable _decimals;
    string private _description;
    address public owner;

    uint16 public currentPhase = 1;
    uint64 public currentAggregatorRound;
    uint80 public latestRoundId;
    mapping(uint80 => Round) private _rounds;

    error OnlyOwner();
    error RoundNotFound();

    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    constructor(uint8 decimals_, string memory description_, int256 initialAnswer) {
        _decimals = decimals_;
        _description = description_;
        owner = msg.sender;
        _pushRound(initialAnswer, block.timestamp);
    }

    function decimals() external view override returns (uint8) {
        return _decimals;
    }

    function description() external view override returns (string memory) {
        return _description;
    }

    function pushRound(int256 answer, uint256 updatedAt) external onlyOwner returns (uint80 roundId) {
        return _pushRound(answer, updatedAt);
    }

    /// @notice Test helper to simulate a Chainlink aggregator phase upgrade (aggregatorRound resets to 1).
    function advancePhase(int256 answer, uint256 updatedAt) external onlyOwner returns (uint80 roundId) {
        currentPhase += 1;
        currentAggregatorRound = 0;
        return _pushRound(answer, updatedAt);
    }

    /// @notice Test helper to simulate a skipped / missing aggregator round (getRoundData reverts on skipped ID).
    function skipRound() external onlyOwner returns (uint80 skippedRoundId) {
        currentAggregatorRound += 1;
        skippedRoundId = (uint80(currentPhase) << 64) | uint80(currentAggregatorRound);
    }

    /// @notice Test helper to simulate a modern L2 OCR2 feed returning answeredInRound = 0.
    function pushOcr2Round(int256 answer, uint256 updatedAt) external onlyOwner returns (uint80 roundId) {
        currentAggregatorRound += 1;
        roundId = (uint80(currentPhase) << 64) | uint80(currentAggregatorRound);
        latestRoundId = roundId;
        _rounds[roundId] = Round({
            answer: answer,
            startedAt: updatedAt,
            updatedAt: updatedAt,
            answeredInRound: 0
        });
    }

    /// @notice Test helper to inject an incomplete round (`answeredInRound < roundId`).
    function pushIncompleteRound(int256 answer, uint256 updatedAt) external onlyOwner returns (uint80 roundId) {
        currentAggregatorRound += 1;
        roundId = (uint80(currentPhase) << 64) | uint80(currentAggregatorRound);
        latestRoundId = roundId;
        _rounds[roundId] = Round({
            answer: answer,
            startedAt: updatedAt,
            updatedAt: updatedAt,
            answeredInRound: roundId > 1 ? roundId - 1 : 0
        });
    }

    function getRoundData(uint80 _roundId)
        external
        view
        override
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        Round memory r = _rounds[_roundId];
        if (r.updatedAt == 0) revert RoundNotFound();
        return (_roundId, r.answer, r.startedAt, r.updatedAt, r.answeredInRound);
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        Round memory r = _rounds[latestRoundId];
        return (latestRoundId, r.answer, r.startedAt, r.updatedAt, r.answeredInRound);
    }

    function _pushRound(int256 answer, uint256 updatedAt) internal returns (uint80 roundId) {
        currentAggregatorRound += 1;
        roundId = (uint80(currentPhase) << 64) | uint80(currentAggregatorRound);
        latestRoundId = roundId;
        _rounds[roundId] = Round({
            answer: answer,
            startedAt: updatedAt,
            updatedAt: updatedAt,
            answeredInRound: roundId
        });
    }
}
