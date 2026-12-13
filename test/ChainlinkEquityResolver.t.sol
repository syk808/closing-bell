// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {IPredictionMarket} from "../src/interfaces/IPredictionMarket.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";

contract ChainlinkEquityResolverTest is Test {
    TestnetUSDG internal usdg;
    ChainlinkEquityResolver internal resolver;
    MarketFactory internal factory;
    MockEquityFeed internal feed;
    MockRobinhoodStockToken internal nvda;

    address internal lp = makeAddr("lp");
    address internal alice = makeAddr("alice");

    uint64 internal closeTime;
    uint64 internal resolveTime;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdg = new TestnetUSDG();
        resolver = new ChainlinkEquityResolver();
        factory = new MarketFactory(address(usdg), address(resolver), address(this));
        feed = new MockEquityFeed(8, "NVDA / USD", 140e8);
        nvda = new MockRobinhoodStockToken("NVDA", 1e18);

        factory.setFeedApproval(address(feed), address(nvda), true);

        closeTime = uint64(block.timestamp + 6 days);
        resolveTime = uint64(block.timestamp + 7 days);

        usdg.mint(lp, 200_000e6);
        usdg.mint(alice, 200_000e6);

        vm.prank(lp);
        usdg.approve(address(factory), type(uint256).max);
    }

    function _createMarket(
        address priceFeed,
        address stockToken,
        bool stripMultiplier,
        bool isGreaterOrEqual,
        uint256 strikePrice
    ) internal returns (PredictionMarket) {
        if (!factory.approvedFeed(priceFeed)) {
            factory.setFeedApproval(priceFeed, stockToken, true);
        }
        vm.prank(lp);
        address m = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "NVDA strike event",
                uri: "",
                priceFeed: priceFeed,
                stockToken: stockToken,
                stripMultiplier: stripMultiplier,
                isGreaterOrEqual: isGreaterOrEqual,
                strikePrice: strikePrice,
                bettingCloseTime: closeTime,
                resolveTime: resolveTime,
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 5_000e6
            })
        );
        return PredictionMarket(m);
    }

    function test_HistoricalRoundProofBlocksDelayedManipulation() public {
        // Non-stripped market can be settled historically hours later with exact closing-bell round proof
        PredictionMarket m = _createMarket(address(feed), address(0), false, true, 145e8);

        uint80 preRound = feed.pushRound(144e8, resolveTime - 60);
        uint80 closingRound = feed.pushRound(146e8, resolveTime + 30);
        uint80 laterRound = feed.pushRound(140e8, resolveTime + 300);

        vm.warp(resolveTime + 5 hours);
        // Rejects cherry-picking `laterRound`
        vm.expectRevert(
            abi.encodeWithSelector(
                ChainlinkEquityResolver.NotFirstRoundAfterResolveTime.selector,
                closingRound,
                resolveTime + 30,
                resolveTime
            )
        );
        resolver.resolveWithRound(address(m), laterRound, closingRound);

        // Also rejects skipping `closingRound` by passing `preRound` as prev for `laterRound`
        vm.expectRevert(
            abi.encodeWithSelector(
                ChainlinkEquityResolver.NotFirstRoundAfterResolveTime.selector,
                closingRound,
                resolveTime + 30,
                resolveTime
            )
        );
        resolver.resolveWithRound(address(m), laterRound, preRound);

        // Exact closingRound with preRound settles YES
        (IPredictionMarket.Outcome out, uint256 settled) =
            resolver.resolveWithRound(address(m), closingRound, preRound);
        assertEq(uint256(out), uint256(IPredictionMarket.Outcome.Yes));
        assertEq(settled, 146e8);
        assertEq(m.settlementRoundId(), closingRound);
    }

    function test_RobinhoodUiMultiplierPreventsDividendFalseResolutionAndBlocksLateSettlement() public {
        // Market A: timely settlement with 5% dividend multiplier strips TRV back to pure spot
        PredictionMarket m1 = _createMarket(address(feed), address(nvda), true, true, 145e8);
        // Market B: delayed settlement past `updatedAt + maxStaleness` is blocked so later dividend cannot flip outcome (H-03)
        PredictionMarket m2 = _createMarket(address(feed), address(nvda), true, true, 145e8);

        nvda.setUiMultiplier(1.05e18);
        uint80 preRound = feed.pushRound(140e8, resolveTime - 60);
        uint80 rId = feed.pushRound(151_20000000, resolveTime + 10); // $144.00 * 1.05 = $151.20

        // Timely settlement on m1 resolves NO ($144 < $145)
        vm.warp(resolveTime + 1 minutes);
        (IPredictionMarket.Outcome out, uint256 settled) = resolver.resolveWithRound(address(m1), rId, preRound);
        assertEq(settled, 144e8);
        assertEq(uint256(out), uint256(IPredictionMarket.Outcome.No));

        // Delayed settlement on m2 after updatedAt + maxStaleness reverts (prevents post-ex-date multiplier flip)
        vm.warp(resolveTime + 10 + 2 hours + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ChainlinkEquityResolver.MultiplierSettlementWindowExpired.selector,
                resolveTime + 10 + 2 hours + 1,
                resolveTime + 10 + 2 hours
            )
        );
        resolver.resolveWithRound(address(m2), rId, preRound);
    }

    function test_CrossPhaseBoundaryRequiresLastRoundOfPriorPhase() public {
        // H-04: prevent cherry-picking phase 2 round 1 if phase 1 already had a valid post-resolveTime round
        PredictionMarket m = _createMarket(address(feed), address(0), false, false, 130e8); // strict < $130 (M-02)

        uint80 p1Before = feed.pushRound(135e8, resolveTime - 30);
        uint80 p2First = feed.advancePhase(128e8, resolveTime + 30);

        vm.warp(resolveTime + 2 minutes);
        // Passing prevRoundId = 0 for phase 2 round 1 MUST revert (H-04)
        vm.expectRevert(ChainlinkEquityResolver.InvalidPreviousRoundId.selector);
        resolver.resolveWithRound(address(m), p2First, 0);

        // Passing the actual final round of phase 1 proves no phase-1 round occurred >= resolveTime
        (IPredictionMarket.Outcome out, uint256 settled) =
            resolver.resolveWithRound(address(m), p2First, p1Before);
        assertEq(uint256(out), uint256(IPredictionMarket.Outcome.Yes)); // 128 < 130
        assertEq(settled, 128e8);
        assertEq(m.settlementRoundId(), p2First);
    }

    function test_StrictLessThanAtExactStrikeBoundary() public {
        // M-02: isGreaterOrEqual = false must use strict `<`, so price == strike resolves NO!
        PredictionMarket m = _createMarket(address(feed), address(0), false, false, 145e8);
        uint80 pre = feed.pushRound(144e8, resolveTime - 10);
        uint80 rId = feed.pushRound(145e8, resolveTime + 10);

        vm.warp(resolveTime + 20);
        (IPredictionMarket.Outcome out,) = resolver.resolveWithRound(address(m), rId, pre);
        assertEq(uint256(out), uint256(IPredictionMarket.Outcome.No));
    }

    function test_SkippedEmptyIntermediateRoundsAndOcr2ZeroAnsweredInRound() public {
        // H-04 + L-05: handles skipped/reverting intermediate rounds AND OCR2 answeredInRound == 0
        PredictionMarket m = _createMarket(address(feed), address(0), false, true, 145e8);

        feed.pushRound(142e8, resolveTime - 60);
        feed.skipRound(); // reverting gap round
        feed.skipRound(); // another reverting gap round
        uint80 ocrRound = feed.pushOcr2Round(149e8, resolveTime + 15);

        vm.warp(resolveTime + 30);
        (IPredictionMarket.Outcome out, uint256 settled) = resolver.resolveLatest(address(m));
        assertEq(uint256(out), uint256(IPredictionMarket.Outcome.Yes));
        assertEq(settled, 149e8);
        assertEq(m.settlementRoundId(), ocrRound);
    }

    function test_NormalizesNon8DecimalFeedsAndRejectsZeroTruncation() public {
        // Deploy BOTH markets before warping past bettingCloseTime!
        MockEquityFeed feed18 = new MockEquityFeed(18, "AAPL / USD", 140e18);
        MockEquityFeed feed6 = new MockEquityFeed(6, "TSLA / USD", 140e6);
        MockEquityFeed feedTiny18 = new MockEquityFeed(18, "TINY / USD", 140e18);

        PredictionMarket m18 = _createMarket(address(feed18), address(0), false, true, 145e8);
        PredictionMarket m6 = _createMarket(address(feed6), address(0), false, true, 145e8);
        PredictionMarket mTiny = _createMarket(address(feedTiny18), address(0), false, true, 145e8);

        uint80 pre18 = feed18.pushRound(140e18, resolveTime - 10);
        uint80 r18 = feed18.pushRound(150e18, resolveTime + 10);

        uint80 pre6 = feed6.pushRound(140e6, resolveTime - 10);
        uint80 r6 = feed6.pushRound(150e6, resolveTime + 10);

        uint80 preTiny = feedTiny18.pushRound(140e18, resolveTime - 10);
        uint80 rTiny = feedTiny18.pushRound(999, resolveTime + 10); // truncates to 0 at 8 decimals (L-05)

        vm.warp(resolveTime + 20);

        (IPredictionMarket.Outcome out18, uint256 price18) = resolver.resolveWithRound(address(m18), r18, pre18);
        assertEq(price18, 150e8);
        assertEq(uint256(out18), uint256(IPredictionMarket.Outcome.Yes));

        (IPredictionMarket.Outcome out6, uint256 price6) = resolver.resolveWithRound(address(m6), r6, pre6);
        assertEq(price6, 150e8);
        assertEq(uint256(out6), uint256(IPredictionMarket.Outcome.Yes));

        vm.expectRevert(abi.encodeWithSelector(ChainlinkEquityResolver.InvalidPriceAnswer.selector, int256(999)));
        resolver.resolveWithRound(address(mTiny), rTiny, preTiny);
    }

    function test_ResolveInvalidBlocksLoserHijackWhenValidRoundExists() public {
        // H-02: Even after invalidGracePeriod, losers CANNOT hijack a market that has a valid Chainlink round!
        PredictionMarket m = _createMarket(address(feed), address(0), false, true, 145e8);

        uint80 pre = feed.pushRound(144e8, resolveTime - 30);
        uint80 validRound = feed.pushRound(150e8, resolveTime + 30); // clearly YES!
        uint80 later = feed.pushRound(148e8, resolveTime + 3 hours);

        vm.warp(resolveTime + 24 hours + 1);

        // Attempting Case 1 (afterRoundId = 0) fails because latestUpdatedAt >= resolveTime
        vm.expectRevert(ChainlinkEquityResolver.InvalidProofFailed.selector);
        resolver.resolveInvalidWithProof(address(m), 0, 0);

        // Attempting Case 2 (straddling pre..later) fails because validRound exists between them!
        vm.expectRevert(ChainlinkEquityResolver.InvalidProofFailed.selector);
        resolver.resolveInvalidWithProof(address(m), pre, later);

        // Passing pre..validRound fails because validRound is valid and in-window!
        vm.expectRevert(ChainlinkEquityResolver.InvalidProofFailed.selector);
        resolver.resolveInvalidWithProof(address(m), pre, validRound);

        // Emergency escape also blocked before 7 days
        vm.expectRevert();
        resolver.resolveInvalidEmergency(address(m));

        // Meanwhile legitimate winner can still settle YES cleanly!
        (IPredictionMarket.Outcome out,) = resolver.resolveWithRound(address(m), validRound, pre);
        assertEq(uint256(out), uint256(IPredictionMarket.Outcome.Yes));
    }

    function test_ResolveInvalidWithProofAndOddShareRefundConservation() public {
        PredictionMarket m = _createMarket(address(feed), address(0), false, true, 145e8);

        vm.startPrank(alice);
        usdg.approve(address(m), type(uint256).max);
        uint256 aliceYes = m.buy(true, 1_000e6, 0);
        vm.stopPrank();

        // Oracle outage: round before resolveTime, then next round misses maxStaleness (resolveTime + 3 hours)
        uint80 pre = feed.pushRound(144e8, resolveTime - 60);
        uint80 postOutage = feed.pushRound(146e8, resolveTime + 3 hours);

        vm.warp(resolveTime + 24 hours);
        resolver.resolveInvalidWithProof(address(m), pre, postOutage);
        assertEq(uint256(m.outcome()), uint256(IPredictionMarket.Outcome.Invalid));

        uint256 aliceBefore = usdg.balanceOf(alice);
        vm.prank(alice);
        uint256 refund = m.redeem();
        assertEq(refund, aliceYes / 2);
        assertEq(usdg.balanceOf(alice) - aliceBefore, aliceYes / 2);
        // I-01: if aliceYes was odd, 1 share remains unburned rather than silently destroyed
        assertEq(m.balanceOf(alice, m.YES_ID()), aliceYes % 2);

        // LP exits cleanly post-resolution
        uint256 lpBal = m.lpBalanceOf(lp);
        uint256 lpBefore = usdg.balanceOf(lp);
        vm.prank(lp);
        (uint256 lpUsdg,,, uint256 lpFees) = m.removeLiquidity(lpBal, 0, 0, 0);
        assertGt(lpUsdg, 0);
        assertEq(usdg.balanceOf(lp) - lpBefore, lpUsdg + lpFees);
        assertGe(usdg.balanceOf(address(m)), m.collateralBalance() + m.lpFeesBalance());
    }
}
