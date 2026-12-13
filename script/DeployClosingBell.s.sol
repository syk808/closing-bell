// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";

/// @title DeployClosingBell
/// @notice Deployment script for Robinhood Chain Mainnet (4663) or Testnet (46630).
/// @dev On Mainnet, uses official Paxos USDG (0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168).
///      On Testnet (when COLLATERAL_ADDRESS is unset), deploys TestnetUSDG + demo feeds & sample markets.
contract DeployClosingBell is Script {
    address public constant ROBINHOOD_MAINNET_USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        address collateralAddr = vm.envOr("COLLATERAL_ADDRESS", address(0));

        vm.startBroadcast(deployerKey);

        if (collateralAddr == address(0)) {
            if (block.chainid == 4663) {
                collateralAddr = ROBINHOOD_MAINNET_USDG;
            } else {
                TestnetUSDG usdg = new TestnetUSDG();
                collateralAddr = address(usdg);
                console2.log("Deployed TestnetUSDG:", collateralAddr);
            }
        }

        ChainlinkEquityResolver resolver = new ChainlinkEquityResolver();
        MarketFactory factory = new MarketFactory(collateralAddr, address(resolver), deployer);

        console2.log("Deployed ChainlinkEquityResolver:", address(resolver));
        console2.log("Deployed MarketFactory:", address(factory));
        console2.log("PredictionMarket Implementation:", factory.marketImplementation());

        // Seed sample demo market on testnet / local anvil only
        if (block.chainid != 4663) {
            MockEquityFeed nvdaFeed = new MockEquityFeed(8, "NVDA / USD", 140e8);
            MockRobinhoodStockToken nvdaToken = new MockRobinhoodStockToken("NVDA", 1e18);
            factory.setFeedApproval(address(nvdaFeed), address(nvdaToken), true);

            uint256 seedAmount = 10_000 * 1e6;
            TestnetUSDG(collateralAddr).mint(deployer, seedAmount);
            TestnetUSDG(collateralAddr).approve(address(factory), seedAmount);

            address nvdaMarket = factory.createMarket(
                MarketFactory.CreateMarketParams({
                    ticker: "NVDA",
                    question: "Will NVDA close >= $145.00 on Friday?",
                    uri: "",
                    priceFeed: address(nvdaFeed),
                    stockToken: address(nvdaToken),
                    stripMultiplier: true,
                    isGreaterOrEqual: true,
                    strikePrice: 145e8,
                    bettingCloseTime: uint64(block.timestamp + 6 days),
                    resolveTime: uint64(block.timestamp + 7 days),
                    maxStaleness: 2 hours,
                    invalidGracePeriod: 24 hours,
                    feeBps: 30,
                    initialLiquidity: seedAmount
                })
            );
            console2.log("Deployed Demo NVDA Market:", nvdaMarket);
        }

        vm.stopBroadcast();
    }
}
