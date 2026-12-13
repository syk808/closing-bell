// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IAggregatorV3} from "./interfaces/IAggregatorV3.sol";
import {IRobinhoodStockToken} from "./interfaces/IRobinhoodStockToken.sol";
import {IPredictionMarket} from "./interfaces/IPredictionMarket.sol";
import {PredictionMarket} from "./PredictionMarket.sol";

/// @title MarketFactory
/// @notice EIP-1167 minimal-proxy factory for USDG-collateralized ClosingBell equity prediction markets.
/// @dev Enforces curated Chainlink feed allowlisting by default (preventing spoofed-feed rug markets),
///      requires atomic initial liquidity above `MINIMUM_LIQUIDITY` (eliminating uninitialized-pool front-runs),
///      and enforces minimum close-to-resolve and staleness-to-grace buffers.
contract MarketFactory is Ownable {
    using SafeERC20 for IERC20;

    uint32 public constant MIN_STALENESS = 60; // 1 minute
    uint32 public constant MAX_STALENESS = 24 hours;
    uint32 public constant MAX_GRACE_PERIOD = 7 days;
    uint32 public constant MIN_RESOLVE_BUFFER = 5 minutes;
    uint32 public constant MIN_GRACE_BUFFER = 1 hours;
    uint256 public constant MINIMUM_LIQUIDITY = 1_000;
    uint16 public constant MAX_FEE_BPS = 500;

    address public immutable collateral; // Paxos USDG (6 decimals)
    address public immutable resolver; // ChainlinkEquityResolver
    address public immutable marketImplementation; // PredictionMarket EIP-1167 master copy

    mapping(address => bool) public approvedFeed;
    mapping(address => address) public approvedStockTokenForFeed;

    address[] private _markets;
    mapping(address => bool) public isMarket;

    struct CreateMarketParams {
        string ticker;
        string question;
        string uri;
        address priceFeed;
        address stockToken;
        bool stripMultiplier;
        bool isGreaterOrEqual;
        uint256 strikePrice; // 8-decimal USD strike
        uint64 bettingCloseTime;
        uint64 resolveTime;
        uint32 maxStaleness;
        uint32 invalidGracePeriod;
        uint16 feeBps;
        uint256 initialLiquidity; // required > MINIMUM_LIQUIDITY (1,000) to prevent uninitialized pool attacks
    }

    event FeedApprovalUpdated(address indexed priceFeed, address indexed stockToken, bool approved);
    event MarketCreated(
        uint256 indexed marketId,
        address indexed market,
        address indexed creator,
        string ticker,
        uint256 strikePrice,
        uint64 bettingCloseTime,
        uint64 resolveTime
    );

    error ZeroAddress();
    error InvalidParameters();
    error FeedNotApproved(address priceFeed);
    error StockTokenMismatch(address expected, address actual);
    error InvalidFeedDecimals();
    error InvalidMultiplier();
    error InsufficientInitialLiquidity();

    constructor(address collateral_, address resolver_, address initialOwner_) Ownable(initialOwner_) {
        if (collateral_ == address(0) || resolver_ == address(0)) revert ZeroAddress();
        collateral = collateral_;
        resolver = resolver_;
        marketImplementation = address(new PredictionMarket());
    }

    /// @notice Approve or revoke a vetted Chainlink equity price feed (and its paired Robinhood stock token if any).
    function setFeedApproval(address priceFeed, address stockToken, bool approved) external onlyOwner {
        if (priceFeed == address(0)) revert ZeroAddress();
        if (approved) {
            if (IAggregatorV3(priceFeed).decimals() > 18) revert InvalidFeedDecimals();
            if (stockToken != address(0) && IRobinhoodStockToken(stockToken).uiMultiplier() == 0) {
                revert InvalidMultiplier();
            }
        }
        approvedFeed[priceFeed] = approved;
        approvedStockTokenForFeed[priceFeed] = approved ? stockToken : address(0);
        emit FeedApprovalUpdated(priceFeed, stockToken, approved);
    }

    function marketCount() external view returns (uint256) {
        return _markets.length;
    }

    function marketAt(uint256 index) external view returns (address) {
        return _markets[index];
    }

    function getAllMarkets() external view returns (address[] memory) {
        return _markets;
    }

    /// @notice Clone, initialize, and atomically seed a new USDG equity PredictionMarket.
    function createMarket(CreateMarketParams calldata p) external returns (address market) {
        if (!approvedFeed[p.priceFeed]) revert FeedNotApproved(p.priceFeed);
        if (p.initialLiquidity <= MINIMUM_LIQUIDITY) revert InsufficientInitialLiquidity();

        if (
            bytes(p.ticker).length == 0 || bytes(p.question).length == 0 || p.strikePrice == 0
                // forge-lint: disable-next-line(block-timestamp)
                || p.bettingCloseTime <= block.timestamp
                || p.resolveTime < uint256(p.bettingCloseTime) + uint256(MIN_RESOLVE_BUFFER)
                || p.maxStaleness < MIN_STALENESS || p.maxStaleness > MAX_STALENESS
                || p.invalidGracePeriod < uint256(p.maxStaleness) + uint256(MIN_GRACE_BUFFER)
                || p.invalidGracePeriod > MAX_GRACE_PERIOD || p.feeBps > MAX_FEE_BPS
        ) {
            revert InvalidParameters();
        }

        if (p.stripMultiplier) {
            address expectedToken = approvedStockTokenForFeed[p.priceFeed];
            if (p.stockToken == address(0)) revert ZeroAddress();
            if (expectedToken != address(0) && p.stockToken != expectedToken) {
                revert StockTokenMismatch(expectedToken, p.stockToken);
            }
            if (IRobinhoodStockToken(p.stockToken).uiMultiplier() == 0) revert InvalidMultiplier();
        }

        IPredictionMarket.MarketConfig memory cfg = IPredictionMarket.MarketConfig({
            ticker: p.ticker,
            question: p.question,
            collateral: collateral,
            resolver: resolver,
            priceFeed: p.priceFeed,
            stockToken: p.stockToken,
            stripMultiplier: p.stripMultiplier,
            isGreaterOrEqual: p.isGreaterOrEqual,
            strikePrice: p.strikePrice,
            bettingCloseTime: p.bettingCloseTime,
            resolveTime: p.resolveTime,
            maxStaleness: p.maxStaleness,
            invalidGracePeriod: p.invalidGracePeriod,
            feeBps: p.feeBps
        });

        market = Clones.clone(marketImplementation);
        PredictionMarket pm = PredictionMarket(market);
        pm.initialize(cfg, p.uri);

        uint256 marketId = _markets.length;
        _markets.push(market);
        isMarket[market] = true;

        emit MarketCreated(
            marketId, market, msg.sender, p.ticker, p.strikePrice, p.bettingCloseTime, p.resolveTime
        );

        IERC20(collateral).safeTransferFrom(msg.sender, address(this), p.initialLiquidity);
        IERC20(collateral).forceApprove(market, p.initialLiquidity);
        pm.seedInitialLiquidity(msg.sender, p.initialLiquidity);
        IERC20(collateral).forceApprove(market, 0);
    }
}
