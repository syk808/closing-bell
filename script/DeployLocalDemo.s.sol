// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";

/// @title DeployLocalDemo
/// @notice Deploys full ClosingBell stack + 3 realistic equity markets (NVDA, AAPL, TSLA) to local Anvil
///         and seeds initial trades so odds curves & LP fees are immediately live on first load.
contract DeployLocalDemo is Script {
    function run() external {
        // Default Anvil account #0 (public test key, NEVER used with real funds)
        uint256 deployerKey =
            vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80));
        address deployer = vm.addr(deployerKey);

        vm.startBroadcast(deployerKey);

        TestnetUSDG usdg = new TestnetUSDG();
        ChainlinkEquityResolver resolver = new ChainlinkEquityResolver();
        MarketFactory factory = new MarketFactory(address(usdg), address(resolver), deployer);

        MockEquityFeed nvdaFeed = new MockEquityFeed(8, "NVDA / USD", 142_50000000);
        MockRobinhoodStockToken nvdaToken = new MockRobinhoodStockToken("NVDA", 1e18);
        factory.setFeedApproval(address(nvdaFeed), address(nvdaToken), true);

        MockEquityFeed aaplFeed = new MockEquityFeed(8, "AAPL / USD", 232_40000000);
        MockRobinhoodStockToken aaplToken = new MockRobinhoodStockToken("AAPL", 1_012000000000000000); // 1.012x div
        factory.setFeedApproval(address(aaplFeed), address(aaplToken), true);

        MockEquityFeed tslaFeed = new MockEquityFeed(8, "TSLA / USD", 388_10000000);
        MockRobinhoodStockToken tslaToken = new MockRobinhoodStockToken("TSLA", 1e18);
        factory.setFeedApproval(address(tslaFeed), address(tslaToken), true);

        usdg.mint(deployer, 150_000 * 1e6);
        usdg.approve(address(factory), type(uint256).max);

        address nvdaMarket = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "Will NVDA close at or above $145.00 on Friday?",
                uri: "",
                priceFeed: address(nvdaFeed),
                stockToken: address(nvdaToken),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 145_00000000,
                bettingCloseTime: uint64(block.timestamp + 3 days),
                resolveTime: uint64(block.timestamp + 3 days + 15 minutes),
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 25_000 * 1e6
            })
        );

        address aaplMarket = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "AAPL",
                question: "Will AAPL spot close at or above $235.00 after dividend adjustment?",
                uri: "",
                priceFeed: address(aaplFeed),
                stockToken: address(aaplToken),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 235_00000000,
                bettingCloseTime: uint64(block.timestamp + 5 days),
                resolveTime: uint64(block.timestamp + 5 days + 15 minutes),
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 20_000 * 1e6
            })
        );

        address tslaMarket = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "TSLA",
                question: "Will TSLA finish strictly below $380.00 by Monday open?",
                uri: "",
                priceFeed: address(tslaFeed),
                stockToken: address(tslaToken),
                stripMultiplier: true,
                isGreaterOrEqual: false,
                strikePrice: 380_00000000,
                bettingCloseTime: uint64(block.timestamp + 2 days),
                resolveTime: uint64(block.timestamp + 2 days + 15 minutes),
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 15_000 * 1e6
            })
        );

        // Seed realistic initial market skew so markets don't all sit flat at 50/50
        usdg.approve(nvdaMarket, type(uint256).max);
        PredictionMarket(nvdaMarket).buy(true, 4_200 * 1e6, 0);

        usdg.approve(aaplMarket, type(uint256).max);
        PredictionMarket(aaplMarket).buy(false, 2_800 * 1e6, 0);

        usdg.approve(tslaMarket, type(uint256).max);
        PredictionMarket(tslaMarket).buy(false, 3_600 * 1e6, 0);

        // Mint USDG for Anvil demo trader account #1 (0x70997970C51812dc3A010C7d01b50e0d17dc79C8)
        usdg.mint(address(0x70997970C51812dc3A010C7d01b50e0d17dc79C8), 10_000 * 1e6);

        vm.stopBroadcast();

        console2.log("DEPLOY_JSON_START");
        console2.log(
            string.concat(
                '{"chainId":',
                vm.toString(block.chainid),
                ',"usdg":"',
                vm.toString(address(usdg)),
                '","resolver":"',
                vm.toString(address(resolver)),
                '","factory":"',
                vm.toString(address(factory)),
                '","markets":["',
                vm.toString(nvdaMarket),
                '","',
                vm.toString(aaplMarket),
                '","',
                vm.toString(tslaMarket),
                '"]}'
            )
        );
        console2.log("DEPLOY_JSON_END");
    }
}
