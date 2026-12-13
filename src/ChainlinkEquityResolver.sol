// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";
import {IRobinhoodStockToken} from "./interfaces/IRobinhoodStockToken.sol";
import {IPredictionMarket} from "./interfaces/IPredictionMarket.sol";

/// @title ChainlinkEquityResolver
/// @notice Permissionless, trustless Chainlink settlement adapter for Robinhood Chain equity prediction markets.
/// @dev Enforces:
///      1) On-chain proof that `roundId` is the FIRST non-empty Chainlink update at or after `resolveTime`
///         (within `maxStaleness`), handling skipped/reverting intermediate rounds AND cross-phase upgrades.
///      2) Optional Robinhood Stock Token `uiMultiplier()` stripping with a strict timely-settlement window
///         (`block.timestamp <= updatedAt + maxStaleness`) so later dividend/split changes cannot flip outcomes.
///      3) Proof-backed `resolveInvalidWithProof` (prevents losers from hijacking valid markets) plus a
///         long-horizon emergency escape hatch (`EMERGENCY_INVALID_DELAY = 7 days`) if a feed permanently reverts.
contract ChainlinkEquityResolver {
    uint8 public constant TARGET_PRICE_DECIMALS = 8;
    uint256 public constant MULTIPLIER_SCALE = 1e18;
    uint256 public constant MAX_SKIPPED_ROUNDS = 16;
    uint256 public constant EMERGENCY_INVALID_DELAY = 7 days;

    error TooEarlyToResolve(uint256 currentTime, uint256 resolveTime);
    error MarketAlreadyResolved();
    error InvalidRoundId();
    error InvalidPreviousRoundId();
    error InvalidPriceAnswer(int256 answer);
    error IncompleteRound();
    error RoundBeforeResolveTime(uint256 updatedAt, uint256 resolveTime);
    error RoundTooStaleAfterResolveTime(uint256 updatedAt, uint256 deadline);
    error NotFirstRoundAfterResolveTime(uint80 roundId, uint256 updatedAt, uint256 resolveTime);
    error SkippedRoundsExceeded();
    error InvalidMultiplier();
    error MultiplierSettlementWindowExpired(uint256 currentTime, uint256 deadline);
    error InvalidProofFailed();
    error GracePeriodNotElapsed(uint256 currentTime, uint256 unlockTime);
    error EmergencyDelayNotElapsed(uint256 currentTime, uint256 unlockTime);
    error UnsupportedFeedDecimals(uint8 decimals);

    /// @notice Resolve `market` using `roundId`, proving on-chain via `prevRoundId` that `roundId` is
    ///         the earliest valid Chainlink update at or after `resolveTime`.
    /// @param market Target PredictionMarket address.
    /// @param roundId Chainlink roundId with `resolveTime <= updatedAt <= resolveTime + maxStaleness`.
    /// @param prevRoundId Last valid Chainlink round prior to `roundId` (`updatedAt < resolveTime`), or `0`
    ///        only when `roundId` is the very first round of phase 1 (`(1 << 64) | 1`).
    function resolveWithRound(address market, uint80 roundId, uint80 prevRoundId)
        public
        returns (IPredictionMarket.Outcome finalOutcome, uint256 normalizedPrice)
    {
        IPredictionMarket pm = IPredictionMarket(market);
        if (pm.outcome() != IPredictionMarket.Outcome.Unresolved) revert MarketAlreadyResolved();

        IPredictionMarket.MarketConfig memory cfg = pm.getConfig();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < cfg.resolveTime) revert TooEarlyToResolve(block.timestamp, cfg.resolveTime);

        (, uint64 aggRound) = _decodeRoundId(roundId);
        if (aggRound == 0) revert InvalidRoundId();

        IAggregatorV3 feed = IAggregatorV3(cfg.priceFeed);
        uint256 updatedAt;
        int256 answer;
        {
            (uint80 rId, int256 ans,, uint256 uAt, uint80 answeredInRound) = _readRound(feed, roundId);
            if (rId != roundId) revert InvalidRoundId();
            if (ans <= 0) revert InvalidPriceAnswer(ans);
            // Compatible with both legacy Chainlink aggregators and modern OCR2 proxies that may return 0.
            if (answeredInRound != 0 && answeredInRound < rId) revert IncompleteRound();
            if (uAt < cfg.resolveTime) revert RoundBeforeResolveTime(uAt, cfg.resolveTime);
            uint256 maxAllowedUpdate = uint256(cfg.resolveTime) + uint256(cfg.maxStaleness);
            if (uAt > maxAllowedUpdate) revert RoundTooStaleAfterResolveTime(uAt, maxAllowedUpdate);
            updatedAt = uAt;
            answer = ans;
        }

        // Prove no earlier round exists at or after `resolveTime` (same phase or cross-phase boundary).
        _verifyIsFirstRoundAtOrAfter(feed, roundId, prevRoundId, cfg.resolveTime);

        // forge-lint: disable-next-line(unsafe-typecast)
        normalizedPrice = _normalizePrice(uint256(answer), feed.decimals());
        if (normalizedPrice == 0) revert InvalidPriceAnswer(answer);

        if (cfg.stripMultiplier && cfg.stockToken != address(0)) {
            // `uiMultiplier()` is a point-in-time view; require timely settlement so later dividends/splits
            // cannot retroactively flip an unsettled historical round.
            uint256 multDeadline = updatedAt + uint256(cfg.maxStaleness);
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp > multDeadline) {
                // forge-lint: disable-next-line(block-timestamp)
                revert MultiplierSettlementWindowExpired(block.timestamp, multDeadline);
            }
            uint256 mult = IRobinhoodStockToken(cfg.stockToken).uiMultiplier();
            if (mult == 0) revert InvalidMultiplier();
            normalizedPrice = Math.mulDiv(normalizedPrice, MULTIPLIER_SCALE, mult, Math.Rounding.Floor);
            if (normalizedPrice == 0) revert InvalidPriceAnswer(answer);
        }

        // Exact complementary semantics: `true` => >= strikePrice, `false` => < strikePrice.
        bool yesWins =
            cfg.isGreaterOrEqual ? (normalizedPrice >= cfg.strikePrice) : (normalizedPrice < cfg.strikePrice);
        finalOutcome = yesWins ? IPredictionMarket.Outcome.Yes : IPredictionMarket.Outcome.No;

        pm.resolve(finalOutcome, normalizedPrice, roundId);
    }

    /// @notice Convenience wrapper that resolves using `latestRoundData()` and searches up to
    ///         `MAX_SKIPPED_ROUNDS` backwards within the same phase to locate `prevRoundId`.
    function resolveLatest(address market)
        external
        returns (IPredictionMarket.Outcome finalOutcome, uint256 normalizedPrice)
    {
        IPredictionMarket.MarketConfig memory cfg = IPredictionMarket(market).getConfig();
        IAggregatorV3 feed = IAggregatorV3(cfg.priceFeed);
        (uint80 latestRoundId,,,,) = _readLatest(feed);
        (uint16 phaseId, uint64 aggRound) = _decodeRoundId(latestRoundId);
        if (aggRound == 0) revert InvalidRoundId();

        uint80 prevRoundId = 0;
        if (aggRound > 1) {
            uint256 maxBack = aggRound - 1 < MAX_SKIPPED_ROUNDS ? uint256(aggRound - 1) : MAX_SKIPPED_ROUNDS;
            for (uint256 i = 1; i <= maxBack; i++) {
                // forge-lint: disable-next-line(unsafe-typecast)
                uint80 candidate = latestRoundId - uint80(i);
                (bool ok, uint256 candUpdatedAt) = _tryReadUpdatedAt(feed, candidate);
                if (ok && candUpdatedAt > 0) {
                    prevRoundId = candidate;
                    break;
                }
            }
        } else if (phaseId > 1) {
            // Cross-phase boundary requires caller to specify the last round of phaseId - 1 via `resolveWithRound`.
            revert InvalidPreviousRoundId();
        }

        return resolveWithRound(market, latestRoundId, prevRoundId);
    }

    /// @notice Trustlessly resolve a market as `Invalid` by proving on-chain that NO valid settlement
    ///         occurred inside `[resolveTime, resolveTime + maxStaleness]` (or that a `stripMultiplier`
    ///         market's timely settlement window permanently elapsed).
    /// @param market Target PredictionMarket address.
    /// @param beforeRoundId Valid round strictly before `resolveTime` (`updatedAt < resolveTime`), or `0`
    ///        when proving a `stripMultiplier` market expired past `resolveTime + invalidGracePeriod` or
    ///        when proving `latestRoundData().updatedAt < resolveTime`.
    /// @param afterRoundId First valid round strictly after `resolveTime + maxStaleness` (`afterRoundId > beforeRoundId`
    ///        within the same phase with only empty/reverted rounds between them), or `0` if the feed never
    ///        updated again after `resolveTime`.
    function resolveInvalidWithProof(address market, uint80 beforeRoundId, uint80 afterRoundId) external {
        IPredictionMarket pm = IPredictionMarket(market);
        if (pm.outcome() != IPredictionMarket.Outcome.Unresolved) revert MarketAlreadyResolved();

        IPredictionMarket.MarketConfig memory cfg = pm.getConfig();
        uint256 maxAllowedUpdate = uint256(cfg.resolveTime) + uint256(cfg.maxStaleness);
        uint256 graceUnlock = uint256(cfg.resolveTime) + uint256(cfg.invalidGracePeriod);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < graceUnlock) revert GracePeriodNotElapsed(block.timestamp, graceUnlock);

        // If `stripMultiplier` is enabled, any round inside `[resolveTime, resolveTime + maxStaleness]` had
        // multiplier deadline `<= resolveTime + 2 * maxStaleness`. Once past BOTH `graceUnlock` AND
        // `resolveTime + 2 * maxStaleness`, normal resolution is permanently impossible, so `Invalid` is safe.
        if (cfg.stripMultiplier && beforeRoundId == 0 && afterRoundId == 0) {
            uint256 multExpiry = uint256(cfg.resolveTime) + (2 * uint256(cfg.maxStaleness));
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp > multExpiry) {
                pm.resolve(IPredictionMarket.Outcome.Invalid, 0, 0);
                return;
            }
            revert InvalidProofFailed();
        }

        IAggregatorV3 feed = IAggregatorV3(cfg.priceFeed);

        if (afterRoundId == 0) {
            // Case 1: Feed never updated at or after `resolveTime` — latest round is still before `resolveTime`.
            (,,, uint256 latestUpdatedAt,) = _readLatest(feed);
            if (latestUpdatedAt == 0 || latestUpdatedAt >= cfg.resolveTime) revert InvalidProofFailed();
        } else {
            // Case 2: Consecutive (allowing skipped empty rounds) pair straddles `[resolveTime, maxAllowedUpdate]`,
            // OR `afterRoundId` fell in-window with an invalid (`<= 0`) answer.
            _verifyInvalidWindowMiss(feed, beforeRoundId, afterRoundId, cfg.resolveTime, maxAllowedUpdate);
        }

        pm.resolve(IPredictionMarket.Outcome.Invalid, 0, 0);
    }

    function _verifyInvalidWindowMiss(
        IAggregatorV3 feed,
        uint80 beforeRoundId,
        uint80 afterRoundId,
        uint64 resolveTime,
        uint256 maxAllowedUpdate
    ) internal view {
        (uint16 bPhase, uint64 bAgg) = _decodeRoundId(beforeRoundId);
        (uint16 aPhase, uint64 aAgg) = _decodeRoundId(afterRoundId);
        if (bAgg == 0 || aAgg == 0 || bPhase != aPhase || afterRoundId <= beforeRoundId) {
            revert InvalidProofFailed();
        }
        if (afterRoundId - beforeRoundId > MAX_SKIPPED_ROUNDS) revert SkippedRoundsExceeded();

        {
            (uint80 bId,,, uint256 bUpdatedAt,) = _readRound(feed, beforeRoundId);
            if (bId != beforeRoundId || bUpdatedAt == 0 || bUpdatedAt >= resolveTime) {
                revert InvalidProofFailed();
            }
        }

        for (uint80 mid = beforeRoundId + 1; mid < afterRoundId; mid++) {
            (bool ok, uint256 midUpdatedAt) = _tryReadUpdatedAt(feed, mid);
            if (ok && midUpdatedAt > 0) revert InvalidProofFailed();
        }

        (uint80 aId, int256 aAnswer,, uint256 aUpdatedAt,) = _readRound(feed, afterRoundId);
        if (aId != afterRoundId || aUpdatedAt == 0) revert InvalidProofFailed();

        bool missedWindow = aUpdatedAt > maxAllowedUpdate;
        bool badInWindowAnswer = (aUpdatedAt >= resolveTime && aUpdatedAt <= maxAllowedUpdate && aAnswer <= 0);
        if (!missedWindow && !badInWindowAnswer) revert InvalidProofFailed();
    }

    /// @notice Last-resort escape hatch if the underlying Chainlink feed permanently reverts or is decommissioned.
    ///         Callable only after `resolveTime + EMERGENCY_INVALID_DELAY` (7 days).
    function resolveInvalidEmergency(address market) external {
        IPredictionMarket pm = IPredictionMarket(market);
        if (pm.outcome() != IPredictionMarket.Outcome.Unresolved) revert MarketAlreadyResolved();

        IPredictionMarket.MarketConfig memory cfg = pm.getConfig();
        uint256 emergencyUnlock = uint256(cfg.resolveTime) + EMERGENCY_INVALID_DELAY;
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < emergencyUnlock) revert EmergencyDelayNotElapsed(block.timestamp, emergencyUnlock);

        pm.resolve(IPredictionMarket.Outcome.Invalid, 0, 0);
    }

    function _verifyIsFirstRoundAtOrAfter(
        IAggregatorV3 feed,
        uint80 roundId,
        uint80 prevRoundId,
        uint64 resolveTime
    ) internal view {
        (uint16 phaseId, uint64 aggRound) = _decodeRoundId(roundId);
        // Very first round ever in phase 1 has no predecessor.
        if (phaseId <= 1 && aggRound == 1) {
            if (prevRoundId != 0) revert InvalidPreviousRoundId();
            return;
        }

        if (prevRoundId == 0) revert InvalidPreviousRoundId();
        (uint16 prevPhase, uint64 prevAgg) = _decodeRoundId(prevRoundId);
        if (prevAgg == 0) revert InvalidPreviousRoundId();

        (uint80 pId,,, uint256 prevUpdatedAt,) = _readRound(feed, prevRoundId);
        if (pId != prevRoundId || prevUpdatedAt == 0 || prevUpdatedAt >= resolveTime) {
            revert NotFirstRoundAfterResolveTime(prevRoundId, prevUpdatedAt, resolveTime);
        }

        if (aggRound > 1) {
            // Same-phase proof: `prevRoundId < roundId` and every round strictly between them is absent/empty.
            if (prevPhase != phaseId || prevRoundId >= roundId) revert InvalidPreviousRoundId();
            if (roundId - prevRoundId > MAX_SKIPPED_ROUNDS) revert SkippedRoundsExceeded();

            for (uint80 mid = prevRoundId + 1; mid < roundId; mid++) {
                (bool ok, uint256 midUpdatedAt) = _tryReadUpdatedAt(feed, mid);
                if (ok && midUpdatedAt > 0) {
                    revert NotFirstRoundAfterResolveTime(mid, midUpdatedAt, resolveTime);
                }
            }
        } else {
            // Cross-phase boundary (`aggRound == 1 && phaseId > 1`):
            // Prove `prevRoundId` is the final valid round of `phaseId - 1` (no `prevRoundId + 1` exists in that phase).
            if (prevPhase != phaseId - 1) revert InvalidPreviousRoundId();
            (bool nextOk, uint256 nextUpdatedAt) = _tryReadUpdatedAt(feed, prevRoundId + 1);
            if (nextOk && nextUpdatedAt > 0) {
                revert NotFirstRoundAfterResolveTime(prevRoundId + 1, nextUpdatedAt, resolveTime);
            }
        }
    }

    function _decodeRoundId(uint80 roundId) internal pure returns (uint16 phaseId, uint64 aggRound) {
        // Chainlink EACAggregatorProxy packs phaseId in upper 16 bits and aggregatorRoundId in lower 64 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        phaseId = uint16(roundId >> 64);
        // forge-lint: disable-next-line(unsafe-typecast)
        aggRound = uint64(roundId);
    }

    function _readRound(IAggregatorV3 feed, uint80 roundId)
        internal
        view
        returns (uint80 rId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        (rId, answer, startedAt, updatedAt, answeredInRound) = feed.getRoundData(roundId);
    }

    function _readLatest(IAggregatorV3 feed)
        internal
        view
        returns (uint80 rId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        (rId, answer, startedAt, updatedAt, answeredInRound) = feed.latestRoundData();
    }

    function _tryReadUpdatedAt(IAggregatorV3 feed, uint80 roundId)
        internal
        view
        returns (bool ok, uint256 updatedAt)
    {
        try feed.getRoundData(roundId) returns (uint80 rId, int256, uint256, uint256 uAt, uint80) {
            if (rId == roundId) return (true, uAt);
            return (false, 0);
        } catch {
            return (false, 0);
        }
    }

    function _normalizePrice(uint256 rawPrice, uint8 feedDecimals) internal pure returns (uint256) {
        if (feedDecimals > 18) revert UnsupportedFeedDecimals(feedDecimals);
        if (feedDecimals == TARGET_PRICE_DECIMALS) return rawPrice;
        if (feedDecimals < TARGET_PRICE_DECIMALS) {
            return rawPrice * (10 ** (TARGET_PRICE_DECIMALS - feedDecimals));
        }
        return rawPrice / (10 ** (feedDecimals - TARGET_PRICE_DECIMALS));
    }
}
