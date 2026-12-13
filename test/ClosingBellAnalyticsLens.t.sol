// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";
import {ClosingBellAnalyticsLens} from "../src/ClosingBellAnalyticsLens.sol";
import {IClosingBellStylusPricer} from "../src/interfaces/IClosingBellStylusPricer.sol";

/// @dev Deterministic mock simulating the Rust/WASM Stylus pricer ABI for offline Foundry unit tests.
contract MockStylusPricer is IClosingBellStylusPricer {
    uint256 public lastSpotE8;
    uint256 public lastStrikeE8;
    uint256 public lastTimeSec;

    function engineVersion() external pure returns (uint256) {
        return 1;
    }

    function fairProbability(
        uint256 spotE8,
        uint256 strikeE8,
        uint256,
        uint256,
        int256,
        bool isGreaterOrEqual
    ) external pure returns (uint256 probE6) {
        bool inMoney = isGreaterOrEqual ? (spotE8 >= strikeE8) : (spotE8 < strikeE8);
        return inMoney ? 620_000 : 380_000;
    }

    function binaryGreeks(
        uint256 spotE8,
        uint256 strikeE8,
        uint256 timeToExpirySec,
        uint256,
        int256,
        bool isGreaterOrEqual
    )
        external
        pure
        returns (uint256 probE6, int256 deltaE6, int256 gammaE6, int256 vegaE6, uint16 suggestedFeeBps)
    {
        bool inMoney = isGreaterOrEqual ? (spotE8 >= strikeE8) : (spotE8 < strikeE8);
        probE6 = inMoney ? 620_000 : 380_000;
        deltaE6 = isGreaterOrEqual ? int256(12_500) : -int256(12_500);
        gammaE6 = -int256(320);
        vegaE6 = -int256(1_400);
        suggestedFeeBps = timeToExpirySec < 1 days ? 140 : 30;
    }

    function impliedVolatility(
        uint256 marketProbE6,
        uint256,
        uint256,
        uint256,
        int256,
        bool
    ) external pure returns (uint256 volBps, bool solvable) {
        if (marketProbE6 > 550_000) return (0, false);
        return (4_850, true);
    }
}

contract ClosingBellAnalyticsLensTest is Test {
    TestnetUSDG internal usdg;
    ChainlinkEquityResolver internal resolver;
    MarketFactory internal factory;
    MockEquityFeed internal aaplFeed;
    MockRobinhoodStockToken internal aaplToken;
    MockStylusPricer internal mockStylus;
    ClosingBellAnalyticsLens internal lens;
    address internal market;

    function setUp() public {
        usdg = new TestnetUSDG();
        resolver = new ChainlinkEquityResolver();
        factory = new MarketFactory(address(usdg), address(resolver), address(this));
        mockStylus = new MockStylusPricer();
        lens = new ClosingBellAnalyticsLens(address(mockStylus));

        // Total Return Feed = $237.82, uiMultiplier = 1.012x => Normalized Spot = $235.00 exactly!
        aaplFeed = new MockEquityFeed(8, "AAPL / USD", 237_82000000);
        aaplToken = new MockRobinhoodStockToken("AAPL", 1_012000000000000000);
        factory.setFeedApproval(address(aaplFeed), address(aaplToken), true);

        usdg.mint(address(this), 50_000 * 1e6);
        usdg.approve(address(factory), type(uint256).max);

        market = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "AAPL",
                question: "Will AAPL close >= $235.00?",
                uri: "",
                priceFeed: address(aaplFeed),
                stockToken: address(aaplToken),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 235_00000000,
                bettingCloseTime: uint64(block.timestamp + 10 days),
                resolveTime: uint64(block.timestamp + 10 days + 15 minutes),
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 20_000 * 1e6
            })
        );
    }

    function test_AnalyzeMarketStripsMultiplierAndComputesEdge() public view {
        ClosingBellAnalyticsLens.MarketAnalytics memory a = lens.analyzeMarket(market, 4500, 450);

        assertEq(a.market, market);
        assertEq(a.rawFeedPriceE8, 237_82000000);
        assertEq(a.uiMultiplierE18, 1_012000000000000000);
        // 237.82 / 1.012 = 235.00000000
        assertEq(a.normalizedSpotE8, 235_00000000);
        assertEq(a.fpmmProbE6, 500_000);
        assertEq(a.stylusFairProbE6, 620_000);
        // (500_000 - 620_000) / 100 = -1200 bps
        assertEq(a.edgeBps, -1200);
        assertEq(a.impliedVolBps, 4_850);
        assertTrue(a.ivSolvable);
        assertEq(a.currentFeeBps, 30);
        assertEq(a.suggestedFeeBps, 30);
        assertEq(a.stylusEngineVersion, 1);
    }

    function test_AnalyzeMarketEscalatesSuggestedFeeNearClose() public {
        vm.warp(block.timestamp + 10 days - 2 hours);
        ClosingBellAnalyticsLens.MarketAnalytics memory a = lens.analyzeMarket(market, 4500, 450);
        assertEq(a.suggestedFeeBps, 140);
    }

    function test_AnalyzeBatchReturnsMultipleMarkets() public view {
        address[] memory list = new address[](1);
        list[0] = market;
        ClosingBellAnalyticsLens.MarketAnalytics[] memory out = lens.analyzeBatch(list, 4500, 450);
        assertEq(out.length, 1);
        assertEq(out[0].normalizedSpotE8, 235_00000000);
    }

    function test_RevertZeroPricer() public {
        vm.expectRevert(ClosingBellAnalyticsLens.ZeroAddress.selector);
        new ClosingBellAnalyticsLens(address(0));
    }

    function test_RevertOnZeroMultiplier() public {
        aaplToken.setUiMultiplier(0);
        vm.expectRevert(ClosingBellAnalyticsLens.InvalidMultiplier.selector);
        lens.analyzeMarket(market, 4500, 450);
    }
}
