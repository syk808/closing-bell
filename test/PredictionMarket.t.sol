// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC1155Receiver} from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {IPredictionMarket} from "../src/interfaces/IPredictionMarket.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";

contract ReentrantAttacker is IERC1155Receiver {
    PredictionMarket public target;
    ChainlinkEquityResolver public resolver;
    uint8 public mode; // 1=reenter buy, 2=reenter resolve during removeLiquidity
    bool public attacked;

    constructor(PredictionMarket target_, ChainlinkEquityResolver resolver_) {
        target = target_;
        resolver = resolver_;
    }

    function triggerBuy(uint256 amount) external {
        mode = 1;
        attacked = false;
        target.buy(true, amount, 0);
    }

    function triggerRemoveAndResolve(uint256 lpShares) external {
        mode = 2;
        attacked = false;
        target.removeLiquidity(lpShares, 0, 0, 0);
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata)
        external
        override
        returns (bytes4)
    {
        if (mode != 0 && !attacked) {
            attacked = true;
            if (mode == 1) {
                target.buy(true, 100e6, 0);
            } else if (mode == 2) {
                resolver.resolveLatest(address(target));
            }
        }
        return IERC1155Receiver.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        return IERC1155Receiver.onERC1155BatchReceived.selector;
    }

    function supportsInterface(bytes4 interfaceId) external pure override returns (bool) {
        return interfaceId == type(IERC1155Receiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract PredictionMarketTest is Test {
    TestnetUSDG internal usdg;
    ChainlinkEquityResolver internal resolver;
    MarketFactory internal factory;
    MockEquityFeed internal feed;
    MockRobinhoodStockToken internal nvda;
    PredictionMarket internal market;

    address internal lp1 = makeAddr("lp1");
    address internal lp2 = makeAddr("lp2");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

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

        usdg.mint(lp1, 1_000_000e6);
        usdg.mint(lp2, 1_000_000e6);
        usdg.mint(alice, 1_000_000e6);
        usdg.mint(bob, 1_000_000e6);

        vm.startPrank(lp1);
        usdg.approve(address(factory), type(uint256).max);
        address mAddr = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "Will NVDA close >= $145.00 on Friday?",
                uri: "https://closingbell.example/nvda.json",
                priceFeed: address(feed),
                stockToken: address(nvda),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 145e8,
                bettingCloseTime: closeTime,
                resolveTime: resolveTime,
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 10_000e6
            })
        );
        vm.stopPrank();

        market = PredictionMarket(mAddr);

        vm.prank(lp1);
        usdg.approve(address(market), type(uint256).max);
        vm.prank(lp2);
        usdg.approve(address(market), type(uint256).max);
        vm.prank(alice);
        usdg.approve(address(market), type(uint256).max);
        vm.prank(bob);
        usdg.approve(address(market), type(uint256).max);
    }

    function test_FactoryClonesSetupAndMinimumLiquidityLock() public view {
        assertEq(factory.marketCount(), 1);
        assertEq(factory.marketAt(0), address(market));
        assertTrue(factory.isMarket(address(market)));
        assertEq(market.factory(), address(factory));

        assertEq(market.reserveYes(), 10_000e6);
        assertEq(market.reserveNo(), 10_000e6);
        assertEq(market.totalLpSupply(), 10_000e6);
        assertEq(market.lpBalanceOf(market.DEAD_ADDRESS()), market.MINIMUM_LIQUIDITY());
        assertEq(market.lpBalanceOf(lp1), 10_000e6 - market.MINIMUM_LIQUIDITY());
        assertEq(market.impliedYesProbabilityE6(), 500_000);
        assertEq(market.collateralBalance(), 10_000e6);
        assertEq(usdg.balanceOf(address(market)), 10_000e6);
        // Factory leaves zero lingering allowance on market
        assertEq(usdg.allowance(address(factory), address(market)), 0);
    }

    function test_FactoryRejectsUnapprovedFeedAndBadParams() public {
        // Unapproved spoof feed rejected (M-01)
        MockEquityFeed fakeFeed = new MockEquityFeed(8, "FAKE", 140e8);
        MarketFactory.CreateMarketParams memory p = MarketFactory.CreateMarketParams({
            ticker: "NVDA",
            question: "Q",
            uri: "",
            priceFeed: address(fakeFeed),
            stockToken: address(nvda),
            stripMultiplier: true,
            isGreaterOrEqual: true,
            strikePrice: 145e8,
            bettingCloseTime: closeTime,
            resolveTime: resolveTime,
            maxStaleness: 2 hours,
            invalidGracePeriod: 24 hours,
            feeBps: 30,
            initialLiquidity: 10_000e6
        });
        vm.expectRevert(abi.encodeWithSelector(MarketFactory.FeedNotApproved.selector, address(fakeFeed)));
        factory.createMarket(p);

        // Uninitialized / dust initialLiquidity rejected (H-01)
        p.priceFeed = address(feed);
        p.initialLiquidity = market.MINIMUM_LIQUIDITY();
        vm.expectRevert(MarketFactory.InsufficientInitialLiquidity.selector);
        factory.createMarket(p);

        // Zero resolve buffer rejected (M-03)
        p.initialLiquidity = 10_000e6;
        p.resolveTime = closeTime + 4 minutes;
        vm.expectRevert(MarketFactory.InvalidParameters.selector);
        factory.createMarket(p);

        // Insufficient grace buffer rejected (H-02)
        p.resolveTime = resolveTime;
        p.invalidGracePeriod = 2 hours; // equals maxStaleness, needs >= maxStaleness + 1h
        vm.expectRevert(MarketFactory.InvalidParameters.selector);
        factory.createMarket(p);

        // feeBps > 500 rejected
        p.invalidGracePeriod = 24 hours;
        p.feeBps = 501;
        vm.expectRevert(MarketFactory.InvalidParameters.selector);
        factory.createMarket(p);

        // Mismatched stock token rejected (M-01)
        p.feeBps = 30;
        MockRobinhoodStockToken fakeToken = new MockRobinhoodStockToken("FAKE", 1e18);
        p.stockToken = address(fakeToken);
        vm.expectRevert(
            abi.encodeWithSelector(MarketFactory.StockTokenMismatch.selector, address(nvda), address(fakeToken))
        );
        factory.createMarket(p);
    }

    function test_ImplementationCannotBeInitializedTwice() public {
        IPredictionMarket.MarketConfig memory cfg = market.getConfig();
        address impl = factory.marketImplementation();
        vm.expectRevert(PredictionMarket.AlreadyInitialized.selector);
        PredictionMarket(impl).initialize(cfg, "");
        vm.expectRevert(PredictionMarket.AlreadyInitialized.selector);
        market.initialize(cfg, "");
    }

    function test_SeedInitialLiquidityRestrictedToFactory() public {
        vm.prank(alice);
        vm.expectRevert(PredictionMarket.OnlyFactory.selector);
        market.seedInitialLiquidity(alice, 5_000e6);
    }

    function test_AddLiquiditySandwichBlockedByMinLpMinted() public {
        // Victim quotes expected LP shares before attacker front-runs (H-01)
        (uint256 expectedLp,,) = market.quoteAddLiquidity(50_000e6);
        uint256 minLp = (expectedLp * 99) / 100; // 1% slippage tolerance

        // Attacker front-runs with large YES buy to skew pool
        vm.prank(alice);
        market.buy(true, 100_000e6, 0);

        // Victim's addLiquidity reverts cleanly instead of getting sandwiched
        (uint256 skewedLp,,) = market.quoteAddLiquidity(50_000e6);
        assertLt(skewedLp, minLp);
        vm.prank(lp2);
        vm.expectRevert(abi.encodeWithSelector(PredictionMarket.SlippageExceeded.selector, skewedLp, minLp));
        market.addLiquidity(50_000e6, minLp);
    }

    function test_RemoveLiquiditySlippageProtected() public {
        // Move pool so removing liquidity returns USDG + NO shares (L-03)
        vm.prank(alice);
        market.buy(true, 5_000e6, 0);

        uint256 lpShares = market.lpBalanceOf(lp1) / 2;
        vm.prank(lp1);
        vm.expectRevert(); // minUsdgOut unreasonably high
        market.removeLiquidity(lpShares, 5_000e6, 0, 0);
    }

    function test_BuyMatchesQuoteAndMovesProbability() public {
        (uint256 expectedShares, uint256 expectedFee) = market.quoteBuy(true, 1_000e6);
        assertEq(expectedFee, 3e6);

        uint256 kBefore = market.reserveYes() * market.reserveNo();
        vm.prank(alice);
        uint256 shares = market.buy(true, 1_000e6, expectedShares);

        assertEq(shares, expectedShares);
        assertEq(market.balanceOf(alice, market.YES_ID()), shares);
        assertGt(shares, 997e6);
        assertGt(market.impliedYesProbabilityE6(), 500_000);
        assertGe(market.reserveYes() * market.reserveNo(), kBefore);
        assertEq(market.lpFeesBalance(), expectedFee);
        assertEq(market.totalSupply(market.YES_ID()) + market.reserveYes(), market.collateralBalance());
        assertEq(market.totalSupply(market.NO_ID()) + market.reserveNo(), market.collateralBalance());
    }

    function test_ZeroFeeMarketSwapsWorkCleanly() public {
        vm.prank(lp1);
        address zeroFeeAddr = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "Zero fee market",
                uri: "",
                priceFeed: address(feed),
                stockToken: address(nvda),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 145e8,
                bettingCloseTime: closeTime,
                resolveTime: resolveTime,
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 0,
                initialLiquidity: 10_000e6
            })
        );
        PredictionMarket zm = PredictionMarket(zeroFeeAddr);
        vm.prank(alice);
        usdg.approve(address(zm), type(uint256).max);

        uint256 startBal = usdg.balanceOf(alice);
        vm.startPrank(alice);
        uint256 shares = zm.buy(true, 2_000e6, 0);
        uint256 back = zm.sell(true, shares, 0);
        vm.stopPrank();

        assertLe(usdg.balanceOf(alice), startBal);
        assertApproxEqAbs(back, 2_000e6, 2); // zero fee, <=2 wei rounding in pool's favor
        assertEq(zm.lpFeesBalance(), 0);
    }

    function test_QuotesReturnZeroWhenClosed() public {
        vm.warp(closeTime);
        (uint256 qb, uint256 fb) = market.quoteBuy(true, 1_000e6);
        (uint256 qs, uint256 fs) = market.quoteSell(true, 1_000e6);
        (uint256 ql,,) = market.quoteAddLiquidity(1_000e6);
        assertEq(qb, 0);
        assertEq(fb, 0);
        assertEq(qs, 0);
        assertEq(fs, 0);
        assertEq(ql, 0);
    }

    function test_SellMatchesQuoteAndRoundTripHasNoFreeMoney() public {
        vm.prank(alice);
        uint256 shares = market.buy(true, 2_000e6, 0);

        (uint256 expectedUsdg, uint256 expectedFee) = market.quoteSell(true, shares);
        assertGt(expectedUsdg, 0);
        assertGt(expectedFee, 0);

        uint256 kBefore = market.reserveYes() * market.reserveNo();
        uint256 balBefore = usdg.balanceOf(alice);

        vm.prank(alice);
        uint256 got = market.sell(true, shares, expectedUsdg);

        assertEq(got, expectedUsdg);
        assertEq(usdg.balanceOf(alice) - balBefore, got);
        assertLt(got, 2_000e6);
        assertGe(market.reserveYes() * market.reserveNo(), kBefore);
        assertEq(market.balanceOf(alice, market.YES_ID()), 0);
    }

    function test_ImbalancedAddAndRemoveLiquidityPreservesPriceAndIsolatesHistoricalFees() public {
        vm.prank(alice);
        market.buy(true, 5_000e6, 0);

        uint256 probBefore = market.impliedYesProbabilityE6();
        uint256 lp1PendingBefore = market.pendingLpFees(lp1);
        assertGt(lp1PendingBefore, 0);

        (uint256 quotedLp, uint256 quotedExYes, uint256 quotedExNo) = market.quoteAddLiquidity(5_000e6);
        vm.prank(lp2);
        uint256 lp2Shares = market.addLiquidity(5_000e6, quotedLp);
        assertEq(lp2Shares, quotedLp);
        assertEq(market.balanceOf(lp2, market.YES_ID()), quotedExYes);
        assertEq(market.balanceOf(lp2, market.NO_ID()), quotedExNo);

        assertApproxEqAbs(market.impliedYesProbabilityE6(), probBefore, 1);
        assertEq(market.pendingLpFees(lp2), 0);

        vm.prank(bob);
        market.buy(false, 4_000e6, 0);
        assertGt(market.pendingLpFees(lp2), 0);
        assertGt(market.pendingLpFees(lp1), lp1PendingBefore);

        uint256 lp2BalBefore = usdg.balanceOf(lp2);
        vm.prank(lp2);
        (uint256 usdgOut, uint256 yesRet, uint256 noRet, uint256 feesPaid) =
            market.removeLiquidity(lp2Shares, 0, 0, 0);
        assertGt(usdgOut, 0);
        assertGt(feesPaid, 0);
        assertEq(usdg.balanceOf(lp2) - lp2BalBefore, usdgOut + feesPaid);
        assertTrue(yesRet > 0 || noRet > 0 || (market.reserveYes() == market.reserveNo()));
        assertEq(market.lpBalanceOf(lp2), 0);
    }

    function test_CompleteSetMintAndMergeEvenAfterCloseBeforeResolve() public {
        vm.prank(alice);
        market.mintCompleteSet(1_500e6);
        assertEq(market.balanceOf(alice, market.YES_ID()), 1_500e6);
        assertEq(market.balanceOf(alice, market.NO_ID()), 1_500e6);

        vm.warp(closeTime + 1);
        vm.prank(alice);
        vm.expectRevert(PredictionMarket.MarketNotOpen.selector);
        market.buy(true, 100e6, 0);

        uint256 balBefore = usdg.balanceOf(alice);
        vm.prank(alice);
        market.mergeCompleteSet(1_500e6);
        assertEq(usdg.balanceOf(alice) - balBefore, 1_500e6);
        assertEq(market.balanceOf(alice, market.YES_ID()), 0);
        assertEq(market.balanceOf(alice, market.NO_ID()), 0);
    }

    function test_ResolutionYesRedeemAndPostResolutionLpWithdrawal() public {
        vm.prank(alice);
        uint256 aliceYes = market.buy(true, 3_000e6, 0);
        vm.prank(bob);
        market.buy(false, 1_000e6, 0);

        uint80 prevId = feed.pushRound(144e8, resolveTime - 30);
        uint80 rId = feed.pushRound(150e8, resolveTime + 60);
        vm.warp(resolveTime + 5 minutes);
        resolver.resolveWithRound(address(market), rId, prevId);

        assertEq(uint256(market.outcome()), uint256(IPredictionMarket.Outcome.Yes));
        assertEq(market.settlementPrice(), 150e8);

        uint256 aliceBefore = usdg.balanceOf(alice);
        vm.prank(alice);
        uint256 payout = market.redeem();
        assertEq(payout, aliceYes);
        assertEq(usdg.balanceOf(alice) - aliceBefore, aliceYes);

        vm.prank(bob);
        vm.expectRevert(PredictionMarket.NothingToRedeem.selector);
        market.redeem();

        uint256 lp1BalBefore = usdg.balanceOf(lp1);
        uint256 lp1Shares = market.lpBalanceOf(lp1);
        vm.prank(lp1);
        (uint256 usdgOut, uint256 yesRet, uint256 noRet, uint256 feesPaid) =
            market.removeLiquidity(lp1Shares, 0, 0, 0);
        assertGt(usdgOut, 0);
        assertEq(yesRet, 0);
        assertEq(noRet, 0);
        assertGt(feesPaid, 0);
        assertEq(usdg.balanceOf(lp1) - lp1BalBefore, usdgOut + feesPaid);
        assertGe(usdg.balanceOf(address(market)), market.collateralBalance() + market.lpFeesBalance());
    }

    function test_ReentrancyViaERC1155CallbackBlockedOnBuyAndResolve() public {
        ReentrantAttacker attacker = new ReentrantAttacker(market, resolver);
        usdg.mint(address(attacker), 50_000e6);
        vm.prank(address(attacker));
        usdg.approve(address(market), type(uint256).max);

        // Mode 1: reenter buy() inside onERC1155Received
        vm.expectRevert();
        attacker.triggerBuy(500e6);

        // Mode 2: reenter resolve() inside removeLiquidity's ERC-1155 surplus callback (L-01)
        vm.prank(alice);
        market.buy(true, 5_000e6, 0);
        vm.prank(address(attacker));
        uint256 lpAmt = market.addLiquidity(5_000e6, 0);

        feed.pushRound(144e8, resolveTime - 30);
        feed.pushRound(150e8, resolveTime + 10);
        vm.warp(resolveTime + 20);

        vm.expectRevert(); // Blocked by `nonReentrant` on `resolve()`
        attacker.triggerRemoveAndResolve(lpAmt);
    }

    function testFuzz_BuySellNoFreeMoney(bool buyYes, uint256 usdgIn) public {
        usdgIn = bound(usdgIn, 1_000, 500_000e6);
        uint256 startBal = usdg.balanceOf(alice);

        vm.startPrank(alice);
        uint256 shares = market.buy(buyYes, usdgIn, 0);
        (uint256 qSell,) = market.quoteSell(buyYes, shares);
        if (qSell > 0) {
            market.sell(buyYes, shares, 0);
        }
        vm.stopPrank();

        assertLe(usdg.balanceOf(alice), startBal);
        assertGe(usdg.balanceOf(address(market)), market.collateralBalance() + market.lpFeesBalance());
    }

    function testFuzz_AddRemoveLiquiditySolvency(uint256 tradeAmt, uint256 addAmt) public {
        tradeAmt = bound(tradeAmt, 10e6, 50_000e6);
        addAmt = bound(addAmt, 10e6, 50_000e6);

        vm.prank(alice);
        market.buy(true, tradeAmt, 0);

        (uint256 qLp,,) = market.quoteAddLiquidity(addAmt);
        vm.prank(lp2);
        uint256 lpShares = market.addLiquidity(addAmt, qLp);

        vm.prank(lp2);
        market.removeLiquidity(lpShares, 0, 0, 0);

        assertEq(market.totalSupply(market.YES_ID()) + market.reserveYes(), market.collateralBalance());
        assertEq(market.totalSupply(market.NO_ID()) + market.reserveNo(), market.collateralBalance());
        assertGe(usdg.balanceOf(address(market)), market.collateralBalance() + market.lpFeesBalance());
    }
}
