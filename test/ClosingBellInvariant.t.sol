// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";
import {ChainlinkEquityResolver} from "../src/ChainlinkEquityResolver.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {IPredictionMarket} from "../src/interfaces/IPredictionMarket.sol";
import {TestnetUSDG} from "../src/mocks/TestnetUSDG.sol";
import {MockEquityFeed} from "../src/mocks/MockEquityFeed.sol";
import {MockRobinhoodStockToken} from "../src/mocks/MockRobinhoodStockToken.sol";

contract ClosingBellHandler is Test {
    TestnetUSDG public usdg;
    ChainlinkEquityResolver public resolver;
    MockEquityFeed public feed;
    address public feedOwner;
    PredictionMarket public market;

    address[] public actors;
    bool public swapKViolated;

    constructor(
        TestnetUSDG usdg_,
        ChainlinkEquityResolver resolver_,
        MockEquityFeed feed_,
        address feedOwner_,
        PredictionMarket market_,
        address[] memory actors_
    ) {
        usdg = usdg_;
        resolver = resolver_;
        feed = feed_;
        feedOwner = feedOwner_;
        market = market_;
        actors = actors_;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function buy(uint256 actorSeed, bool buyYes, uint256 amount) external {
        IPredictionMarket.MarketConfig memory cfg = market.getConfig();
        if (market.outcome() != IPredictionMarket.Outcome.Unresolved || block.timestamp >= cfg.bettingCloseTime) return;

        address user = _actor(actorSeed);
        uint256 bal = usdg.balanceOf(user);
        if (bal < 1_000) return;
        amount = bound(amount, 1_000, bal > 25_000e6 ? 25_000e6 : bal);

        (uint256 qShares,) = market.quoteBuy(buyYes, amount);
        if (qShares == 0) return;

        uint256 kBefore = market.reserveYes() * market.reserveNo();
        vm.prank(user);
        market.buy(buyYes, amount, qShares);
        uint256 kAfter = market.reserveYes() * market.reserveNo();
        if (kAfter < kBefore) swapKViolated = true;
    }

    function sell(uint256 actorSeed, bool sellYes, uint256 shares) external {
        IPredictionMarket.MarketConfig memory cfg = market.getConfig();
        if (market.outcome() != IPredictionMarket.Outcome.Unresolved || block.timestamp >= cfg.bettingCloseTime) return;

        address user = _actor(actorSeed);
        uint256 bal = market.balanceOf(user, sellYes ? market.YES_ID() : market.NO_ID());
        if (bal < 1_000) return;
        shares = bound(shares, 1_000, bal);

        (uint256 qOut,) = market.quoteSell(sellYes, shares);
        if (qOut == 0) return;

        uint256 kBefore = market.reserveYes() * market.reserveNo();
        vm.prank(user);
        market.sell(sellYes, shares, qOut);
        uint256 kAfter = market.reserveYes() * market.reserveNo();
        if (kAfter < kBefore) swapKViolated = true;
    }

    function mintCompleteSet(uint256 actorSeed, uint256 amount) external {
        IPredictionMarket.MarketConfig memory cfg = market.getConfig();
        if (market.outcome() != IPredictionMarket.Outcome.Unresolved || block.timestamp >= cfg.bettingCloseTime) return;

        address user = _actor(actorSeed);
        uint256 bal = usdg.balanceOf(user);
        if (bal < 1_000) return;
        amount = bound(amount, 1_000, bal > 20_000e6 ? 20_000e6 : bal);
        vm.prank(user);
        market.mintCompleteSet(amount);
    }

    function mergeCompleteSet(uint256 actorSeed, uint256 amount) external {
        if (market.outcome() != IPredictionMarket.Outcome.Unresolved) return;
        address user = _actor(actorSeed);
        uint256 y = market.balanceOf(user, market.YES_ID());
        uint256 n = market.balanceOf(user, market.NO_ID());
        uint256 maxMerge = y < n ? y : n;
        if (maxMerge == 0) return;
        amount = bound(amount, 1, maxMerge);
        vm.prank(user);
        market.mergeCompleteSet(amount);
    }

    function addLiquidity(uint256 actorSeed, uint256 amount) external {
        IPredictionMarket.MarketConfig memory cfg = market.getConfig();
        if (market.outcome() != IPredictionMarket.Outcome.Unresolved || block.timestamp >= cfg.bettingCloseTime) return;

        address user = _actor(actorSeed);
        uint256 bal = usdg.balanceOf(user);
        if (bal < 1_000) return;
        amount = bound(amount, 1_000, bal > 30_000e6 ? 30_000e6 : bal);

        (uint256 qLp,,) = market.quoteAddLiquidity(amount);
        if (qLp == 0) return;

        vm.prank(user);
        market.addLiquidity(amount, qLp);
    }

    function removeLiquidity(uint256 actorSeed, uint256 shares) external {
        address user = _actor(actorSeed);
        uint256 lpBal = market.lpBalanceOf(user);
        if (lpBal == 0) return;
        shares = bound(shares, 1, lpBal);
        vm.prank(user);
        market.removeLiquidity(shares, 0, 0, 0);
    }

    function claimLpFees(uint256 actorSeed) external {
        address user = _actor(actorSeed);
        if (market.pendingLpFees(user) == 0) return;
        vm.prank(user);
        market.claimLpFees();
    }

    function resolveMarket(uint8 mode) external {
        if (market.outcome() != IPredictionMarket.Outcome.Unresolved) return;
        IPredictionMarket.MarketConfig memory cfg = market.getConfig();
        uint256 m = mode % 3;
        if (m == 0) {
            vm.startPrank(feedOwner);
            uint80 pre = feed.pushRound(140e8, cfg.resolveTime - 10);
            uint80 rId = feed.pushRound(150e8, cfg.resolveTime + 10);
            vm.stopPrank();
            vm.warp(cfg.resolveTime + 60);
            resolver.resolveWithRound(address(market), rId, pre);
        } else if (m == 1) {
            vm.startPrank(feedOwner);
            uint80 pre = feed.pushRound(140e8, cfg.resolveTime - 10);
            uint80 rId = feed.pushRound(130e8, cfg.resolveTime + 10);
            vm.stopPrank();
            vm.warp(cfg.resolveTime + 60);
            resolver.resolveWithRound(address(market), rId, pre);
        } else {
            vm.startPrank(feedOwner);
            uint80 pre = feed.pushRound(140e8, cfg.resolveTime - 10);
            uint80 postOutage = feed.pushRound(146e8, uint256(cfg.resolveTime) + uint256(cfg.maxStaleness) + 10);
            vm.stopPrank();
            vm.warp(uint256(cfg.resolveTime) + uint256(cfg.invalidGracePeriod) + 1);
            resolver.resolveInvalidWithProof(address(market), pre, postOutage);
        }
    }

    function redeem(uint256 actorSeed) external {
        IPredictionMarket.Outcome out = market.outcome();
        if (out == IPredictionMarket.Outcome.Unresolved) return;
        address user = _actor(actorSeed);
        uint256 y = market.balanceOf(user, market.YES_ID());
        uint256 n = market.balanceOf(user, market.NO_ID());
        uint256 payout = out == IPredictionMarket.Outcome.Yes
            ? y
            : (out == IPredictionMarket.Outcome.No ? n : (y + n) / 2);
        if (payout == 0) return;
        vm.prank(user);
        market.redeem();
    }
}

contract ClosingBellInvariantTest is StdInvariant, Test {
    TestnetUSDG internal usdg;
    ChainlinkEquityResolver internal resolver;
    MarketFactory internal factory;
    MockEquityFeed internal feed;
    MockRobinhoodStockToken internal nvda;
    PredictionMarket internal market;
    ClosingBellHandler internal handler;
    address[] internal actors;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdg = new TestnetUSDG();
        resolver = new ChainlinkEquityResolver();
        factory = new MarketFactory(address(usdg), address(resolver), address(this));
        nvda = new MockRobinhoodStockToken("NVDA", 1e18);

        address feedOwner = makeAddr("feedOwner");
        vm.prank(feedOwner);
        feed = new MockEquityFeed(8, "NVDA / USD", 140e8);
        factory.setFeedApproval(address(feed), address(nvda), true);

        actors = new address[](4);
        actors[0] = makeAddr("inv_lp1");
        actors[1] = makeAddr("inv_lp2");
        actors[2] = makeAddr("inv_trader1");
        actors[3] = makeAddr("inv_trader2");

        for (uint256 i = 0; i < actors.length; i++) {
            usdg.mint(actors[i], 500_000e6);
        }

        vm.startPrank(actors[0]);
        usdg.approve(address(factory), type(uint256).max);
        address mAddr = factory.createMarket(
            MarketFactory.CreateMarketParams({
                ticker: "NVDA",
                question: "Will NVDA close >= $145.00?",
                uri: "",
                priceFeed: address(feed),
                stockToken: address(nvda),
                stripMultiplier: true,
                isGreaterOrEqual: true,
                strikePrice: 145e8,
                bettingCloseTime: uint64(block.timestamp + 6 days),
                resolveTime: uint64(block.timestamp + 7 days),
                maxStaleness: 2 hours,
                invalidGracePeriod: 24 hours,
                feeBps: 30,
                initialLiquidity: 20_000e6
            })
        );
        vm.stopPrank();

        market = PredictionMarket(mAddr);
        for (uint256 i = 0; i < actors.length; i++) {
            vm.prank(actors[i]);
            usdg.approve(address(market), type(uint256).max);
        }

        handler = new ClosingBellHandler(usdg, resolver, feed, feedOwner, market, actors);
        targetContract(address(handler));
    }

    /// @notice Actual USDG held by the market must ALWAYS cover all outcome collateral + all LP fee liabilities.
    function invariant_CollateralAndFeeSolvency() public view {
        assertGe(
            usdg.balanceOf(address(market)),
            market.collateralBalance() + market.lpFeesBalance(),
            "Market USDG balance under-collateralized"
        );
    }

    /// @notice Exact share-to-collateral backing invariant across all market lifecycle states.
    function invariant_ShareBackingExact() public view {
        IPredictionMarket.Outcome out = market.outcome();
        uint256 totalYes = market.totalSupply(market.YES_ID()) + market.reserveYes();
        uint256 totalNo = market.totalSupply(market.NO_ID()) + market.reserveNo();
        uint256 col = market.collateralBalance();

        if (out == IPredictionMarket.Outcome.Unresolved) {
            assertEq(totalYes, col, "Unresolved YES backing mismatch");
            assertEq(totalNo, col, "Unresolved NO backing mismatch");
        } else if (out == IPredictionMarket.Outcome.Yes) {
            assertEq(totalYes, col, "Resolved YES backing mismatch");
        } else if (out == IPredictionMarket.Outcome.No) {
            assertEq(totalNo, col, "Resolved NO backing mismatch");
        } else {
            assertLe((totalYes + totalNo) / 2, col, "Resolved Invalid backing under-collateralized");
        }
    }

    /// @notice FPMM reserves and LP supply must never hit zero after initialization.
    function invariant_ReservesAndSupplyNonZero() public view {
        assertGe(market.totalLpSupply(), market.MINIMUM_LIQUIDITY());
        assertGt(market.reserveYes(), 0);
        assertGt(market.reserveNo(), 0);
    }

    /// @notice No swap (buy or sell) may ever decrease the AMM invariant k = reserveYes * reserveNo.
    function invariant_SwapKMonotonic() public view {
        assertFalse(handler.swapKViolated(), "AMM k decreased on swap");
    }

    /// @notice Sum of all actor LP balances + permanently locked DEAD_ADDRESS equals totalLpSupply exactly.
    function invariant_LpSupplySumExact() public view {
        uint256 sumLp = market.lpBalanceOf(market.DEAD_ADDRESS());
        for (uint256 i = 0; i < actors.length; i++) {
            sumLp += market.lpBalanceOf(actors[i]);
        }
        assertEq(sumLp, market.totalLpSupply(), "LP balance sum mismatch");
    }

    /// @notice Sum of all pending LP fees across all LPs can never exceed lpFeesBalance.
    function invariant_PendingLpFeesNeverExceedBalance() public view {
        uint256 sumFees = 0;
        for (uint256 i = 0; i < actors.length; i++) {
            sumFees += market.pendingLpFees(actors[i]);
        }
        assertLe(sumFees, market.lpFeesBalance(), "Pending LP fees exceed reserve");
    }
}
