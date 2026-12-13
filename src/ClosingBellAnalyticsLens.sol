// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";
import {IRobinhoodStockToken} from "./interfaces/IRobinhoodStockToken.sol";
import {IPredictionMarket} from "./interfaces/IPredictionMarket.sol";
import {IClosingBellStylusPricer} from "./interfaces/IClosingBellStylusPricer.sol";

interface IPredictionMarketView is IPredictionMarket {
    function impliedYesProbabilityE6() external view returns (uint256);
    function reserveYes() external view returns (uint256);
    function reserveNo() external view returns (uint256);
}

/// @title ClosingBellAnalyticsLens
/// @notice Cross-VM Solidity -> Arbitrum Stylus (Rust/WASM) quantitative analytics router.
/// @dev Reads live EVM state from `PredictionMarket`, Chainlink `AggregatorV3`, and Robinhood
///      `IRobinhoodStockToken.uiMultiplier()`, normalizes Total Return Value back to pure spot
///      using the exact same floor rounding as `ChainlinkEquityResolver`, and calls the Rust/WASM
///      `ClosingBellStylusPricer` cross-VM in a single RPC call for Black-Scholes fair value,
///      binary Greeks, pin-risk dynamic LP fee recommendation, and market-implied volatility.
contract ClosingBellAnalyticsLens {
    uint8 public constant TARGET_PRICE_DECIMALS = 8;
    uint256 public constant MULTIPLIER_SCALE = 1e18;
    uint256 public constant PROB_SCALE = 1e6;

    IClosingBellStylusPricer public immutable stylusPricer;

    struct MarketAnalytics {
        address market;
        uint256 rawFeedPriceE8;
        uint256 uiMultiplierE18;
        uint256 normalizedSpotE8;
        uint256 strikePriceE8;
        uint256 timeToExpirySec;
        uint256 fpmmProbE6;
        uint256 stylusFairProbE6;
        int256 edgeBps; // (fpmmProbE6 - stylusFairProbE6) / 100
        int256 deltaE6;
        int256 gammaE6;
        int256 vegaE6;
        uint256 impliedVolBps;
        bool ivSolvable;
        uint16 currentFeeBps;
        uint16 suggestedFeeBps;
        uint256 stylusEngineVersion;
    }

    error ZeroAddress();
    error InvalidFeedPrice(int256 answer);
    error UnsupportedFeedDecimals(uint8 decimals);
    error InvalidMultiplier();

    constructor(address stylusPricer_) {
        if (stylusPricer_ == address(0)) revert ZeroAddress();
        stylusPricer = IClosingBellStylusPricer(stylusPricer_);
    }

    /// @notice Analyze a single ClosingBell prediction market via cross-VM Solidity -> Stylus execution.
    /// @param market Deployed `PredictionMarket` clone address.
    /// @param refVolBps Reference annualized equity volatility in bps (e.g. `5000` = 50.00%).
    /// @param riskFreeRateBps Reference risk-free rate in bps (e.g. `450` = 4.50%).
    function analyzeMarket(address market, uint256 refVolBps, int256 riskFreeRateBps)
        public
        view
        returns (MarketAnalytics memory a)
    {
        IPredictionMarketView pm = IPredictionMarketView(market);
        IPredictionMarket.MarketConfig memory cfg = pm.getConfig();

        a.market = market;
        a.strikePriceE8 = cfg.strikePrice;
        a.currentFeeBps = cfg.feeBps;

        {
            IAggregatorV3 feed = IAggregatorV3(cfg.priceFeed);
            (, int256 answer,,,) = feed.latestRoundData();
            if (answer <= 0) revert InvalidFeedPrice(answer);
            // forge-lint: disable-next-line(unsafe-typecast)
            a.rawFeedPriceE8 = _normalizePrice(uint256(answer), feed.decimals());
        }

        if (cfg.stripMultiplier && cfg.stockToken != address(0)) {
            uint256 mult = IRobinhoodStockToken(cfg.stockToken).uiMultiplier();
            if (mult == 0) revert InvalidMultiplier();
            a.uiMultiplierE18 = mult;
            a.normalizedSpotE8 = Math.mulDiv(a.rawFeedPriceE8, MULTIPLIER_SCALE, mult, Math.Rounding.Floor);
        } else {
            a.uiMultiplierE18 = MULTIPLIER_SCALE;
            a.normalizedSpotE8 = a.rawFeedPriceE8;
        }

        IPredictionMarket.Outcome out = pm.outcome();
        if (out == IPredictionMarket.Outcome.Yes) {
            a.fpmmProbE6 = PROB_SCALE;
            a.timeToExpirySec = 0;
        } else if (out == IPredictionMarket.Outcome.No) {
            a.fpmmProbE6 = 0;
            a.timeToExpirySec = 0;
        } else if (out == IPredictionMarket.Outcome.Invalid) {
            a.fpmmProbE6 = PROB_SCALE / 2;
            a.timeToExpirySec = 0;
        } else {
            a.fpmmProbE6 = pm.impliedYesProbabilityE6();
            // forge-lint: disable-next-line(block-timestamp)
            a.timeToExpirySec = cfg.resolveTime > block.timestamp ? uint256(cfg.resolveTime) - block.timestamp : 0;
        }

        (a.stylusFairProbE6, a.deltaE6, a.gammaE6, a.vegaE6, a.suggestedFeeBps) = stylusPricer.binaryGreeks(
            a.normalizedSpotE8,
            a.strikePriceE8,
            a.timeToExpirySec,
            refVolBps,
            riskFreeRateBps,
            cfg.isGreaterOrEqual
        );

        if (out == IPredictionMarket.Outcome.Unresolved && a.timeToExpirySec > 0) {
            (a.impliedVolBps, a.ivSolvable) = stylusPricer.impliedVolatility(
                a.fpmmProbE6,
                a.normalizedSpotE8,
                a.strikePriceE8,
                a.timeToExpirySec,
                riskFreeRateBps,
                cfg.isGreaterOrEqual
            );
        }

        // forge-lint: disable-next-line(unsafe-typecast)
        a.edgeBps = (int256(a.fpmmProbE6) - int256(a.stylusFairProbE6)) / 100;
        a.stylusEngineVersion = stylusPricer.engineVersion();
    }

    /// @notice Batch-analyze multiple ClosingBell markets in one cross-VM RPC call.
    function analyzeBatch(address[] calldata markets, uint256 refVolBps, int256 riskFreeRateBps)
        external
        view
        returns (MarketAnalytics[] memory out)
    {
        uint256 len = markets.length;
        out = new MarketAnalytics[](len);
        for (uint256 i = 0; i < len; i++) {
            out[i] = analyzeMarket(markets[i], refVolBps, riskFreeRateBps);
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
