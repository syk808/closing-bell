// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {BlackScholesQuantPricer} from "../src/BlackScholesQuantPricer.sol";
import {ClosingBellAnalyticsLens} from "../src/ClosingBellAnalyticsLens.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";

/// @title BlackScholesQuantPricerTest
/// @notice Verifies mathematical accuracy, fuzz invariants, and exact numerical parity with
///         `stylus-pricer/src/math.rs` (Arbitrum Stylus Rust/WASM engine).
contract BlackScholesQuantPricerTest is Test {
    BlackScholesQuantPricer internal pricer;

    function setUp() public {
        pricer = new BlackScholesQuantPricer();
    }

    function test_ParityWithStylusDigitalCallPutReference() public view {
        // S=100, K=100, T=1y, vol=20%, r=5% -> d2=0.15 -> Phi(0.15) ~= 559,618 (exact match to Rust Stylus test)
        uint256 pCall = pricer.fairProbability(100_00000000, 100_00000000, 31_536_000, 2000, 500, true);
        uint256 pPut = pricer.fairProbability(100_00000000, 100_00000000, 31_536_000, 2000, 500, false);
        assertApproxEqAbs(pCall, 559_618, 5);
        assertEq(pCall + pPut, 1_000_000);
    }

    function test_PinRiskFeeEscalatesNearExpiryAtm() public view {
        (, int256 farDelta,,, uint16 farFee) =
            pricer.binaryGreeks(145_00000000, 145_00000000, 85 days, 5000, 450, true);
        (, int256 nearDelta,,, uint16 nearFee) =
            pricer.binaryGreeks(145_00000000, 145_00000000, 2 hours, 5000, 450, true);

        assertGt(nearDelta, farDelta * 10);
        assertGt(nearFee, farFee);
        assertLe(nearFee, pricer.MAX_SUGGESTED_FEE_BPS());
    }

    function test_ImpliedVolatilityRoundtripItmOtmAndDriftCap() public view {
        // ITM call (a > 0): true vol = 55% (5500 bps)
        uint256 pItm = pricer.fairProbability(155_00000000, 145_00000000, 85 days, 5500, 450, true);
        (uint256 ivItm, bool okItm) = pricer.impliedVolatility(pItm, 155_00000000, 145_00000000, 85 days, 450, true);
        assertTrue(okItm);
        assertApproxEqAbs(ivItm, 5500, 2);

        // OTM call below risk-neutral cap (a < 0): true vol = 40% (4000 bps)
        uint256 pOtm = pricer.fairProbability(130_00000000, 145_00000000, 85 days, 4000, 450, true);
        (uint256 ivOtm, bool okOtm) = pricer.impliedVolatility(pOtm, 130_00000000, 145_00000000, 85 days, 450, true);
        assertTrue(okOtm);
        assertApproxEqAbs(ivOtm, 4000, 2);

        // OTM call trading above risk-neutral Black-Scholes ceiling -> solvable=false
        (uint256 ivCap, bool okCap) =
            pricer.impliedVolatility(580_000, 142_50000000, 145_00000000, 85 days, 450, true);
        assertFalse(okCap);
        assertEq(ivCap, 0);
    }

    function test_BinaryPutImpliedVolatilityRoundtrip() public view {
        uint256 pPut = pricer.fairProbability(388_10000000, 380_00000000, 85 days, 6200, 450, false);
        (uint256 iv, bool ok) = pricer.impliedVolatility(pPut, 388_10000000, 380_00000000, 85 days, 450, false);
        assertTrue(ok);
        assertApproxEqAbs(iv, 6200, 2);
    }

    function test_NearForwardAtmRightBranchImpliedVolRoundtrip() public view {
        // S=$143.48, K=$145, T=85d, r=4.5% -> tiny sigma* (~2.25%); true vol 55% lives on decreasing right branch
        uint256 pNear = pricer.fairProbability(143_48000000, 145_00000000, 85 days, 5500, 450, true);
        (uint256 iv, bool ok) = pricer.impliedVolatility(pNear, 143_48000000, 145_00000000, 85 days, 450, true);
        assertTrue(ok);
        assertApproxEqAbs(iv, 5500, 2);
    }

    function test_EndToEndLensWithLiveQuantPricer() public {
        TestnetUSDG usdg = new TestnetUSDG();
        ChainlinkEquityResolver resolver = new ChainlinkEquityResolver();
        MarketFactory factory = new MarketFactory(address(usdg), address(resolver), address(this));
        ClosingBellAnalyticsLens lens = new ClosingBellAnalyticsLens(address(pricer));

        MockEquityFeed feed = new MockEquityFeed(8, "NVDA / USD", 142_50000000);
        MockRobinhoodStockToken token = new MockRobinhoodStockToken("NVDA", 1e18);
        factory.setFeedApproval(address(feed), address(token), true);
        usdg.mint(address(this), 50_000 * 1e6);
        usdg.approve(address(factory), type(uint256).max);

        address mkt = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "Will NVDA >= $145.00?",
                uri: "",
                priceFeed: address(feed),
                stockToken: address(token),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 145_00000000,
                bettingCloseTime: uint64(block.timestamp + 85 days),
                resolveTime: uint64(block.timestamp + 85 days + 15 minutes),
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 25_000 * 1e6
            })
        );

        ClosingBellAnalyticsLens.MarketAnalytics memory a = lens.analyzeMarket(mkt, 5500, 450);
        assertEq(a.stylusEngineVersion, 2);
        assertGt(a.stylusFairProbE6, 350_000);
        assertLt(a.stylusFairProbE6, 500_000);
        assertGt(a.deltaE6, 0);
        assertGe(a.suggestedFeeBps, 30);
    }

    function testFuzz_CallPutComplementAndBounds(
        uint256 spotE8,
        uint256 strikeE8,
        uint256 tSec,
        uint256 volBps,
        int256 rateBps
    ) public view {
        spotE8 = bound(spotE8, 1_00000000, 10_000_00000000);
        strikeE8 = bound(strikeE8, 1_00000000, 10_000_00000000);
        tSec = bound(tSec, 0, 5 * 365 days);
        volBps = bound(volBps, 100, 50_000);
        rateBps = bound(rateBps, -2_000, 5_000);

        uint256 pCall = pricer.fairProbability(spotE8, strikeE8, tSec, volBps, rateBps, true);
        uint256 pPut = pricer.fairProbability(spotE8, strikeE8, tSec, volBps, rateBps, false);

        assertLe(pCall, 1_000_000);
        assertLe(pPut, 1_000_000);
        // Complement holds within 1e-6 rounding tolerance (exact except half-up tie at 0.5000005)
        assertApproxEqAbs(pCall + pPut, 1_000_000, 1);

        (,,,, uint16 fee) = pricer.binaryGreeks(spotE8, strikeE8, tSec, volBps, rateBps, true);
        assertGe(fee, pricer.BASE_FEE_BPS());
        assertLe(fee, pricer.MAX_SUGGESTED_FEE_BPS());
    }
}
