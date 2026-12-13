// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";

/// @title DeployRobinhoodTestnet
/// @notice Deploys the full ClosingBell protocol + 3 live USDG equity event markets to Robinhood Chain Testnet (46630).
contract DeployRobinhoodTestnet is Script {
    struct SeedSpec {
        string ticker;
        string question;
        string feedDesc;
        int256 initialFeedPrice;
        uint256 initialMultiplier;
        bool isGreaterOrEqual;
        uint256 strikePrice;
        uint256 initialLiquidity;
        bool seedBuyYes;
        uint256 seedBuyAmount;
    }

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);

        vm.startBroadcast(deployerKey);

        TestnetUSDG usdg = new TestnetUSDG();
        ChainlinkEquityResolver resolver = new ChainlinkEquityResolver();
        MarketFactory factory = new MarketFactory(address(usdg), address(resolver), deployer);

        usdg.mint(deployer, 150_000 * 1e6);
        usdg.approve(address(factory), type(uint256).max);

        address nvdaMarket = _deployMarket(
            factory,
            usdg,
            SeedSpec({
                ticker: "NVDA",
                question: "Will NVDA close at or above $145.00 on settlement day?",
                feedDesc: "NVDA / USD",
                initialFeedPrice: 142_50000000,
                initialMultiplier: 1e18,
                isGreaterOrEqual: true,
                strikePrice: 145_00000000,
                initialLiquidity: 25_000 * 1e6,
                seedBuyYes: true,
                seedBuyAmount: 4_200 * 1e6
            })
        );

        address aaplMarket = _deployMarket(
            factory,
            usdg,
            SeedSpec({
                ticker: "AAPL",
                question: "Will AAPL spot close at or above $235.00 after dividend adjustment?",
                feedDesc: "AAPL / USD",
                initialFeedPrice: 232_40000000,
                initialMultiplier: 1_012000000000000000,
                isGreaterOrEqual: true,
                strikePrice: 235_00000000,
                initialLiquidity: 20_000 * 1e6,
                seedBuyYes: false,
                seedBuyAmount: 2_800 * 1e6
            })
        );

        address tslaMarket = _deployMarket(
            factory,
            usdg,
            SeedSpec({
                ticker: "TSLA",
                question: "Will TSLA finish strictly below $380.00 on settlement day?",
                feedDesc: "TSLA / USD",
                initialFeedPrice: 388_10000000,
                initialMultiplier: 1e18,
                isGreaterOrEqual: false,
                strikePrice: 380_00000000,
                initialLiquidity: 15_000 * 1e6,
                seedBuyYes: false,
                seedBuyAmount: 3_600 * 1e6
            })
        );

        vm.stopBroadcast();

        string memory part1 = string.concat(
            '{"chainId":',
            vm.toString(block.chainid),
            ',"usdg":"',
            vm.toString(address(usdg)),
            '","resolver":"',
            vm.toString(address(resolver)),
            '","factory":"',
            vm.toString(address(factory)),
            '","implementation":"',
            vm.toString(factory.marketImplementation())
        );
        string memory part2 = string.concat(
            '","markets":["',
            vm.toString(nvdaMarket),
            '","',
            vm.toString(aaplMarket),
            '","',
            vm.toString(tslaMarket),
            '"]}'
        );

        console2.log("TESTNET_JSON_START");
        console2.log(string.concat(part1, part2));
        console2.log("TESTNET_JSON_END");
    }

    function _deployMarket(MarketFactory factory, TestnetUSDG usdg, SeedSpec memory s)
        internal
        returns (address market)
    {
        MockEquityFeed feed = new MockEquityFeed(8, s.feedDesc, s.initialFeedPrice);
        MockRobinhoodStockToken token = new MockRobinhoodStockToken(s.ticker, s.initialMultiplier);
        factory.setFeedApproval(address(feed), address(token), true);

        uint64 closeTime = uint64(block.timestamp + 85 days);
        uint64 resolveTime = uint64(block.timestamp + 85 days + 15 minutes);

        market = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: s.ticker,
                question: s.question,
                uri: "",
                priceFeed: address(feed),
                stockToken: address(token),
                stripMultiplier: true,
                isGreaterOrEqual: s.isGreaterOrEqual,
                strikePrice: s.strikePrice,
                bettingCloseTime: closeTime,
                resolveTime: resolveTime,
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: s.initialLiquidity
            })
        );

        usdg.approve(market, type(uint256).max);
        PredictionMarket(market).buy(s.seedBuyYes, s.seedBuyAmount, 0);
    }
}
