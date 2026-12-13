import { parseAbi, parseAbiItem } from "viem";

export const marketEvents = [
  parseAbiItem(
    "event LiquidityAdded(address indexed provider, uint256 usdgIn, uint256 lpMinted, uint256 excessYesReturned, uint256 excessNoReturned)"
  ),
  parseAbiItem(
    "event LiquidityRemoved(address indexed provider, uint256 lpBurned, uint256 usdgOut, uint256 yesReturned, uint256 noReturned, uint256 feesPaid)"
  ),
  parseAbiItem(
    "event SharesBought(address indexed buyer, bool indexed buyYes, uint256 usdgIn, uint256 fee, uint256 sharesOut)"
  ),
  parseAbiItem(
    "event SharesSold(address indexed seller, bool indexed sellYes, uint256 sharesIn, uint256 fee, uint256 usdgOut)"
  ),
  parseAbiItem(
    "event MarketResolved(uint8 indexed finalOutcome, uint256 settlementPrice, uint80 roundId)"
  ),
] as const;

export const erc20Abi = parseAbi([
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function balanceOf(address account) view returns (uint256)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function faucet()",
]);

export const marketFactoryAbi = parseAbi([
  "function collateral() view returns (address)",
  "function resolver() view returns (address)",
  "function marketImplementation() view returns (address)",
  "function marketCount() view returns (uint256)",
  "function getAllMarkets() view returns (address[])",
  "function isMarket(address market) view returns (bool)",
]);

export const predictionMarketAbi = parseAbi([
  "function YES_ID() view returns (uint256)",
  "function NO_ID() view returns (uint256)",
  "function MINIMUM_LIQUIDITY() view returns (uint256)",
  "function getConfig() view returns ((string ticker, string question, address collateral, address resolver, address priceFeed, address stockToken, bool stripMultiplier, bool isGreaterOrEqual, uint256 strikePrice, uint64 bettingCloseTime, uint64 resolveTime, uint32 maxStaleness, uint32 invalidGracePeriod, uint16 feeBps))",
  "function outcome() view returns (uint8)",
  "function settlementPrice() view returns (uint256)",
  "function settlementRoundId() view returns (uint80)",
  "function reserveYes() view returns (uint256)",
  "function reserveNo() view returns (uint256)",
  "function collateralBalance() view returns (uint256)",
  "function lpFeesBalance() view returns (uint256)",
  "function totalLpSupply() view returns (uint256)",
  "function lpBalanceOf(address account) view returns (uint256)",
  "function pendingLpFees(address account) view returns (uint256)",
  "function impliedYesProbabilityE6() view returns (uint256)",
  "function balanceOf(address account, uint256 id) view returns (uint256)",
  "function quoteBuy(bool buyYes, uint256 usdgIn) view returns (uint256 sharesOut, uint256 fee)",
  "function quoteSell(bool sellYes, uint256 sharesIn) view returns (uint256 usdgOut, uint256 fee)",
  "function quoteAddLiquidity(uint256 usdgAmount) view returns (uint256 lpMinted, uint256 excessYes, uint256 excessNo)",
  "function buy(bool buyYes, uint256 usdgIn, uint256 minSharesOut) returns (uint256 sharesOut)",
  "function sell(bool sellYes, uint256 sharesIn, uint256 minUsdgOut) returns (uint256 usdgOut)",
  "function addLiquidity(uint256 usdgAmount, uint256 minLpMinted) returns (uint256 lpMinted)",
  "function removeLiquidity(uint256 lpShares, uint256 minUsdgOut, uint256 minYesOut, uint256 minNoOut) returns (uint256 usdgOut, uint256 yesReturned, uint256 noReturned, uint256 feesPaid)",
  "function claimLpFees() returns (uint256 amount)",
  "function mintCompleteSet(uint256 amount)",
  "function mergeCompleteSet(uint256 amount)",
  "function redeem() returns (uint256 payout)",
  "event LiquidityAdded(address indexed provider, uint256 usdgIn, uint256 lpMinted, uint256 excessYesReturned, uint256 excessNoReturned)",
  "event LiquidityRemoved(address indexed provider, uint256 lpBurned, uint256 usdgOut, uint256 yesReturned, uint256 noReturned, uint256 feesPaid)",
  "event SharesBought(address indexed buyer, bool indexed buyYes, uint256 usdgIn, uint256 fee, uint256 sharesOut)",
  "event SharesSold(address indexed seller, bool indexed sellYes, uint256 sharesIn, uint256 fee, uint256 usdgOut)",
  "event MarketResolved(uint8 indexed finalOutcome, uint256 settlementPrice, uint80 roundId)",
]);

export const resolverAbi = parseAbi([
  "function resolveLatest(address market) returns (uint8 finalOutcome, uint256 normalizedPrice)",
  "function resolveWithRound(address market, uint80 roundId, uint80 prevRoundId) returns (uint8 finalOutcome, uint256 normalizedPrice)",
  "function resolveInvalidWithProof(address market, uint80 beforeRoundId, uint80 afterRoundId)",
]);

export const aggregatorV3Abi = parseAbi([
  "function decimals() view returns (uint8)",
  "function description() view returns (string)",
  "function latestRoundData() view returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)",
  "function pushRound(int256 answer, uint256 updatedAt) returns (uint80 roundId)",
]);

export const stockTokenAbi = parseAbi([
  "function uiMultiplier() view returns (uint256)",
]);

export const stylusPricerAbi = parseAbi([
  "function engineVersion() view returns (uint256)",
  "function fairProbability(uint256 spotE8, uint256 strikeE8, uint256 timeToExpirySec, uint256 volBps, int256 rateBps, bool isGreaterOrEqual) view returns (uint256 probE6)",
  "function binaryGreeks(uint256 spotE8, uint256 strikeE8, uint256 timeToExpirySec, uint256 volBps, int256 rateBps, bool isGreaterOrEqual) view returns (uint256 probE6, int256 deltaE6, int256 gammaE6, int256 vegaE6, uint16 suggestedFeeBps)",
  "function impliedVolatility(uint256 marketProbE6, uint256 spotE8, uint256 strikeE8, uint256 timeToExpirySec, int256 rateBps, bool isGreaterOrEqual) view returns (uint256 volBps, bool solvable)",
]);

export const analyticsLensAbi = parseAbi([
  "function stylusPricer() view returns (address)",
  "function analyzeMarket(address market, uint256 refVolBps, int256 riskFreeRateBps) view returns ((address market, uint256 rawFeedPriceE8, uint256 uiMultiplierE18, uint256 normalizedSpotE8, uint256 strikePriceE8, uint256 timeToExpirySec, uint256 fpmmProbE6, uint256 stylusFairProbE6, int256 edgeBps, int256 deltaE6, int256 gammaE6, int256 vegaE6, uint256 impliedVolBps, bool ivSolvable, uint16 currentFeeBps, uint16 suggestedFeeBps, uint256 stylusEngineVersion))",
  "function analyzeBatch(address[] markets, uint256 refVolBps, int256 riskFreeRateBps) view returns ((address market, uint256 rawFeedPriceE8, uint256 uiMultiplierE18, uint256 normalizedSpotE8, uint256 strikePriceE8, uint256 timeToExpirySec, uint256 fpmmProbE6, uint256 stylusFairProbE6, int256 edgeBps, int256 deltaE6, int256 gammaE6, int256 vegaE6, uint256 impliedVolBps, bool ivSolvable, uint16 currentFeeBps, uint16 suggestedFeeBps, uint256 stylusEngineVersion)[])",
]);
