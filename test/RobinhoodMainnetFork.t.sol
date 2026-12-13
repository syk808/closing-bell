// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IRobinhoodStockToken} from "../src/interfaces/IRobinhoodStockToken.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {IPredictionMarket} from "../src/interfaces/IPredictionMarket.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";

/// @title RobinhoodMainnetForkTest
/// @notice Proves live ABI & math parity against production Robinhood Chain Mainnet (4663) contracts:
///         Paxos USDG + ERC-8056 NVDA / AAPL / TSLA Stock Tokens (`uiMultiplier()`).
/// @dev Opt-in via `RUN_FORK_TESTS=true forge test --match-contract RobinhoodMainnetForkTest --evm-version cancun -vv`
///      so offline CI remains deterministic while live mainnet parity is verifiable on demand.
contract RobinhoodMainnetForkTest is Test {
    address internal constant MAINNET_USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant MAINNET_NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address internal constant MAINNET_AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    address internal constant MAINNET_TSLA = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;

    function _skipUnlessForkEnabled() internal returns (bool) {
        if (!vm.envOr("RUN_FORK_TESTS", false)) {
            return true;
        }
        vm.createSelectFork("robinhood_mainnet");
        return false;
    }

    function test_MainnetUsdgAndLiveStockTokenMultipliers() public {
        if (_skipUnlessForkEnabled()) return;

        assertEq(block.chainid, 4663);
        assertEq(IERC20Metadata(MAINNET_USDG).decimals(), 6);

        uint256 nvdaMult = IRobinhoodStockToken(MAINNET_NVDA).uiMultiplier();
        uint256 aaplMult = IRobinhoodStockToken(MAINNET_AAPL).uiMultiplier();
        uint256 tslaMult = IRobinhoodStockToken(MAINNET_TSLA).uiMultiplier();

        // Dividend-paying NVDA & AAPL trade with uiMultiplier() >= 1e18; TSLA == 1e18.
        assertGe(nvdaMult, 1e18);
        assertGe(aaplMult, 1e18);
        assertGe(tslaMult, 1e18);
    }

    function test_MainnetFactoryAndResolverWithLiveUsdgAndNvdaMultiplier() public {
        if (_skipUnlessForkEnabled()) return;

        ChainlinkEquityResolver resolver = new ChainlinkEquityResolver();
        MarketFactory factory = new MarketFactory(MAINNET_USDG, address(resolver), address(this));

        uint256 liveNvdaMult = IRobinhoodStockToken(MAINNET_NVDA).uiMultiplier();
        // Construct a feed reporting $145.00 * liveNvdaMult (total return) against a $145.00 spot strike
        uint256 totalReturnAtStrike = (145_00000000 * liveNvdaMult) / 1e18;
        // Slightly below strike after stripping live dividend multiplier!
        int256 feedPriceJustBelowAfterStrip = int256(totalReturnAtStrike - 1);

        MockEquityFeed feed = new MockEquityFeed(8, "NVDA / USD", feedPriceJustBelowAfterStrip);
        factory.setFeedApproval(address(feed), MAINNET_NVDA, true);

        deal(MAINNET_USDG, address(this), 25_000 * 1e6);
        IERC20Metadata(MAINNET_USDG).approve(address(factory), type(uint256).max);

        uint64 closeTime = uint64(block.timestamp + 1 days);
        uint64 resolveTime = uint64(block.timestamp + 1 days + 15 minutes);

        address mkt = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "Will NVDA spot close >= $145.00?",
                uri: "",
                priceFeed: address(feed),
                stockToken: MAINNET_NVDA,
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 145_00000000,
                bettingCloseTime: closeTime,
                resolveTime: resolveTime,
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 20_000 * 1e6
            })
        );

        // Push a pre-resolve round and a post-resolve round using live mainnet NVDA uiMultiplier()
        vm.warp(resolveTime - 60);
        feed.pushRound(feedPriceJustBelowAfterStrip, block.timestamp);
        vm.warp(resolveTime + 30);
        feed.pushRound(feedPriceJustBelowAfterStrip, block.timestamp);

        (IPredictionMarket.Outcome outcome, uint256 settledSpot) = resolver.resolveLatest(mkt);

        // Without stripping uiMultiplier(), totalReturn > $145.00 would wrongly resolve YES.
        // ClosingBell strips live mainnet NVDA uiMultiplier() and correctly resolves NO!
        if (liveNvdaMult > 1e18) {
            assertGt(uint256(feedPriceJustBelowAfterStrip), 145_00000000);
        }
        assertLt(settledSpot, 145_00000000);
        assertEq(uint8(outcome), uint8(IPredictionMarket.Outcome.No));
    }
}
