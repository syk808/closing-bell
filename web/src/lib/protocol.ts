import {
  createPublicClient,
  createWalletClient,
  custom,
  http,
  type Address,
  type Hex,
  type PublicClient,
  type WalletClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  aggregatorV3Abi,
  analyticsLensAbi,
  erc20Abi,
  marketEvents,
  marketFactoryAbi,
  predictionMarketAbi,
  resolverAbi,
  stockTokenAbi,
} from "./abis";
import { SUPPORTED_NETWORKS, type NetworkKey } from "./chains";
import { DEPLOYMENTS } from "./deployments";

// Well-known public Foundry Anvil test accounts (NEVER hold real funds; active only on local chainId 31337)
export const ANVIL_DEMO_TRADER_KEY =
  "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d" as const; // #1 0x7099...79C8
export const ANVIL_DEMO_ORACLE_KEY =
  "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" as const; // #0 0xf39F...2266

export interface MarketSnapshot {
  address: Address;
  ticker: string;
  question: string;
  collateral: Address;
  resolver: Address;
  priceFeed: Address;
  stockToken: Address;
  stripMultiplier: boolean;
  isGreaterOrEqual: boolean;
  strikePrice: bigint;
  bettingCloseTime: bigint;
  resolveTime: bigint;
  maxStaleness: number;
  invalidGracePeriod: number;
  feeBps: number;
  outcome: number; // 0=Unresolved, 1=Yes, 2=No, 3=Invalid
  settlementPrice: bigint;
  settlementRoundId: bigint;
  reserveYes: bigint;
  reserveNo: bigint;
  collateralBalance: bigint;
  lpFeesBalance: bigint;
  totalLpSupply: bigint;
  impliedYesProbabilityE6: bigint;
  feedPrice8: bigint;
  feedUpdatedAt: bigint;
  uiMultiplier: bigint;
  adjustedSpotPrice8: bigint;
  userYes: bigint;
  userNo: bigint;
  userLp: bigint;
  userPendingFees: bigint;
  userAllowance: bigint;
}

export interface ProtocolSnapshot {
  blockTimestamp: number;
  usdgBalance: bigint;
  markets: MarketSnapshot[];
}

export function makePublicClient(network: NetworkKey): PublicClient {
  const chain = SUPPORTED_NETWORKS[network];
  return createPublicClient({
    chain,
    transport: http(chain.rpcUrls.default.http[0]),
  });
}

export function makeAnvilDemoWallet(role: "trader" | "oracle" = "trader"): WalletClient {
  const account = privateKeyToAccount(
    role === "trader" ? ANVIL_DEMO_TRADER_KEY : ANVIL_DEMO_ORACLE_KEY
  );
  return createWalletClient({
    account,
    chain: SUPPORTED_NETWORKS.anvil,
    transport: http(SUPPORTED_NETWORKS.anvil.rpcUrls.default.http[0]),
  });
}

export interface OddsPoint {
  blockNumber: bigint;
  yesPct: number;
  label: string;
  detail: string;
}

export interface TradeActivityItem {
  txHash: Hex;
  logIndex: number;
  blockNumber: bigint;
  action: string;
  tone: "yes" | "no" | "neutral";
  actor: Address;
  usdgAmount: bigint;
  yesPctAfter: number;
}

export interface MarketActivityData {
  points: OddsPoint[];
  activity: TradeActivityItem[];
}

export async function makeBrowserWallet(network: NetworkKey): Promise<{
  walletClient: WalletClient;
  address: Address;
}> {
  const eth = (window as unknown as {
    ethereum?: Parameters<typeof custom>[0] & {
      request: (args: { method: string; params?: unknown[] }) => Promise<unknown>;
    };
  }).ethereum;
  if (!eth) {
    throw new Error("No browser wallet detected. Install MetaMask or Rabby, or switch to Local Anvil demo mode.");
  }
  const accounts = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
  if (!accounts || accounts.length === 0) {
    throw new Error("Wallet connection returned no account.");
  }
  const chain = SUPPORTED_NETWORKS[network];
  const targetChainHex = `0x${chain.id.toString(16)}`;
  try {
    await eth.request({
      method: "wallet_switchEthereumChain",
      params: [{ chainId: targetChainHex }],
    });
  } catch (switchErr: unknown) {
    const code = (switchErr as { code?: number })?.code;
    if (code === 4902) {
      await eth.request({
        method: "wallet_addEthereumChain",
        params: [
          {
            chainId: targetChainHex,
            chainName: chain.name,
            nativeCurrency: chain.nativeCurrency,
            rpcUrls: [...chain.rpcUrls.default.http],
            blockExplorerUrls: chain.blockExplorers?.default?.url
              ? [chain.blockExplorers.default.url]
              : undefined,
          },
        ],
      });
    }
  }
  const walletClient = createWalletClient({
    account: accounts[0],
    chain,
    transport: custom(eth),
  });
  return { walletClient, address: accounts[0] };
}

function normalizeTo8Decimals(raw: bigint, decimals: number): bigint {
  if (raw <= 0n) return 0n;
  if (decimals === 8) return raw;
  if (decimals < 8) return raw * 10n ** BigInt(8 - decimals);
  return raw / 10n ** BigInt(decimals - 8);
}

export async function fetchProtocolSnapshot(
  network: NetworkKey,
  account: Address | null
): Promise<ProtocolSnapshot> {
  const dep = DEPLOYMENTS[network];
  const ZERO = "0x0000000000000000000000000000000000000000";
  if (!dep.factory || dep.factory === ZERO) {
    return { blockTimestamp: Math.floor(Date.now() / 1000), usdgBalance: 0n, markets: [] };
  }

  const client = makePublicClient(network);
  const [block, marketAddresses, usdgBalance] = await Promise.all([
    client.getBlock({ blockTag: "latest" }),
    client.readContract({
      address: dep.factory,
      abi: marketFactoryAbi,
      functionName: "getAllMarkets",
    }),
    account
      ? client.readContract({
          address: dep.usdg,
          abi: erc20Abi,
          functionName: "balanceOf",
          args: [account],
        })
      : Promise.resolve(0n),
  ]);

  const markets = await Promise.all(
    marketAddresses.map(async (mAddr) => {
      const [
        cfg,
        outcome,
        settlementPrice,
        settlementRoundId,
        reserveYes,
        reserveNo,
        collateralBalance,
        lpFeesBalance,
        totalLpSupply,
        impliedYesProbabilityE6,
      ] = await Promise.all([
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "getConfig" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "outcome" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "settlementPrice" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "settlementRoundId" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "reserveYes" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "reserveNo" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "collateralBalance" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "lpFeesBalance" }),
        client.readContract({ address: mAddr, abi: predictionMarketAbi, functionName: "totalLpSupply" }),
        client.readContract({
          address: mAddr,
          abi: predictionMarketAbi,
          functionName: "impliedYesProbabilityE6",
        }),
      ]);

      const [feedDec, latestRound, mult, userYes, userNo, userLp, userPendingFees, userAllowance] =
        await Promise.all([
          client.readContract({ address: cfg.priceFeed, abi: aggregatorV3Abi, functionName: "decimals" }),
          client.readContract({ address: cfg.priceFeed, abi: aggregatorV3Abi, functionName: "latestRoundData" }),
          cfg.stockToken !== ZERO
            ? client.readContract({
                address: cfg.stockToken,
                abi: stockTokenAbi,
                functionName: "uiMultiplier",
              })
            : Promise.resolve(10n ** 18n),
          account
            ? client.readContract({
                address: mAddr,
                abi: predictionMarketAbi,
                functionName: "balanceOf",
                args: [account, 1n],
              })
            : Promise.resolve(0n),
          account
            ? client.readContract({
                address: mAddr,
                abi: predictionMarketAbi,
                functionName: "balanceOf",
                args: [account, 2n],
              })
            : Promise.resolve(0n),
          account
            ? client.readContract({
                address: mAddr,
                abi: predictionMarketAbi,
                functionName: "lpBalanceOf",
                args: [account],
              })
            : Promise.resolve(0n),
          account
            ? client.readContract({
                address: mAddr,
                abi: predictionMarketAbi,
                functionName: "pendingLpFees",
                args: [account],
              })
            : Promise.resolve(0n),
          account
            ? client.readContract({
                address: cfg.collateral,
                abi: erc20Abi,
                functionName: "allowance",
                args: [account, mAddr],
              })
            : Promise.resolve(0n),
        ]);

      const feedPrice8 = normalizeTo8Decimals(latestRound[1], Number(feedDec));
      const adjustedSpotPrice8 =
        cfg.stripMultiplier && mult > 0n ? (feedPrice8 * 10n ** 18n) / mult : feedPrice8;

      return {
        address: mAddr,
        ticker: cfg.ticker,
        question: cfg.question,
        collateral: cfg.collateral,
        resolver: cfg.resolver,
        priceFeed: cfg.priceFeed,
        stockToken: cfg.stockToken,
        stripMultiplier: cfg.stripMultiplier,
        isGreaterOrEqual: cfg.isGreaterOrEqual,
        strikePrice: cfg.strikePrice,
        bettingCloseTime: cfg.bettingCloseTime,
        resolveTime: cfg.resolveTime,
        maxStaleness: Number(cfg.maxStaleness),
        invalidGracePeriod: Number(cfg.invalidGracePeriod),
        feeBps: Number(cfg.feeBps),
        outcome: Number(outcome),
        settlementPrice,
        settlementRoundId,
        reserveYes,
        reserveNo,
        collateralBalance,
        lpFeesBalance,
        totalLpSupply,
        impliedYesProbabilityE6,
        feedPrice8,
        feedUpdatedAt: latestRound[3],
        uiMultiplier: mult,
        adjustedSpotPrice8,
        userYes,
        userNo,
        userLp,
        userPendingFees,
        userAllowance,
      } satisfies MarketSnapshot;
    })
  );

  return {
    blockTimestamp: Number(block.timestamp),
    usdgBalance,
    markets,
  };
}

export async function fetchMarketActivity(
  network: NetworkKey,
  market: MarketSnapshot
): Promise<MarketActivityData> {
  const client = makePublicClient(network);
  const dep = DEPLOYMENTS[network];
  const latestBlock = await client.getBlockNumber();
  const minLookback = latestBlock > 100_000n ? latestBlock - 100_000n : 0n;
  const fromBlock = dep.deployedBlock > 0n ? dep.deployedBlock : minLookback;

  const logs = await client.getLogs({
    address: market.address,
    events: [...marketEvents],
    fromBlock,
    toBlock: latestBlock,
  });

  // Sort strictly by (blockNumber, logIndex)
  logs.sort((a, b) => {
    if (a.blockNumber !== b.blockNumber) return a.blockNumber < b.blockNumber ? -1 : 1;
    return Number(a.logIndex) - Number(b.logIndex);
  });

  // Replay exact FPMM reserve trajectory from real on-chain events
  let rYes = 0n;
  let rNo = 0n;
  const points: OddsPoint[] = [];
  const activity: TradeActivityItem[] = [];

  const calcPct = (ry: bigint, rn: bigint): number => {
    const sum = ry + rn;
    if (sum === 0n) return 50;
    return Number((rn * 10000n) / sum) / 100;
  };

  for (const log of logs) {
    const ev = log.eventName;
    if (ev === "LiquidityAdded") {
      const { provider, usdgIn, excessYesReturned, excessNoReturned } = log.args as {
        provider: Address;
        usdgIn: bigint;
        excessYesReturned: bigint;
        excessNoReturned: bigint;
      };
      rYes += usdgIn - excessYesReturned;
      rNo += usdgIn - excessNoReturned;
      const pct = calcPct(rYes, rNo);
      points.push({
        blockNumber: log.blockNumber,
        yesPct: pct,
        label: points.length === 0 ? "Seed" : "LP +",
        detail: `${points.length === 0 ? "Pool seeded" : "LP added"} (${(Number(usdgIn) / 1e6).toFixed(0)} USDG)`,
      });
      activity.push({
        txHash: log.transactionHash,
        logIndex: Number(log.logIndex),
        blockNumber: log.blockNumber,
        action: points.length === 1 ? "Seed LP" : "Add LP",
        tone: "neutral",
        actor: provider,
        usdgAmount: usdgIn,
        yesPctAfter: pct,
      });
    } else if (ev === "SharesBought") {
      const { buyer, buyYes, usdgIn, fee, sharesOut } = log.args as {
        buyer: Address;
        buyYes: boolean;
        usdgIn: bigint;
        fee: bigint;
        sharesOut: bigint;
      };
      const netIn = usdgIn - fee;
      if (buyYes) {
        rYes = rYes + netIn - sharesOut;
        rNo = rNo + netIn;
      } else {
        rNo = rNo + netIn - sharesOut;
        rYes = rYes + netIn;
      }
      const pct = calcPct(rYes, rNo);
      points.push({
        blockNumber: log.blockNumber,
        yesPct: pct,
        label: buyYes ? "Buy Yes" : "Buy No",
        detail: `${buyYes ? "Buy Yes" : "Buy No"} ${(Number(usdgIn) / 1e6).toFixed(0)} USDG`,
      });
      activity.push({
        txHash: log.transactionHash,
        logIndex: Number(log.logIndex),
        blockNumber: log.blockNumber,
        action: buyYes ? "Buy Yes" : "Buy No",
        tone: buyYes ? "yes" : "no",
        actor: buyer,
        usdgAmount: usdgIn,
        yesPctAfter: pct,
      });
    } else if (ev === "SharesSold") {
      const { seller, sellYes, sharesIn, fee, usdgOut } = log.args as {
        seller: Address;
        sellYes: boolean;
        sharesIn: bigint;
        fee: bigint;
        usdgOut: bigint;
      };
      const grossOut = usdgOut + fee;
      if (sellYes) {
        rYes = rYes + sharesIn - grossOut;
        rNo = rNo - grossOut;
      } else {
        rNo = rNo + sharesIn - grossOut;
        rYes = rYes - grossOut;
      }
      const pct = calcPct(rYes, rNo);
      points.push({
        blockNumber: log.blockNumber,
        yesPct: pct,
        label: sellYes ? "Sell Yes" : "Sell No",
        detail: `${sellYes ? "Sell Yes" : "Sell No"} ${(Number(usdgOut) / 1e6).toFixed(0)} USDG`,
      });
      activity.push({
        txHash: log.transactionHash,
        logIndex: Number(log.logIndex),
        blockNumber: log.blockNumber,
        action: sellYes ? "Sell Yes" : "Sell No",
        tone: sellYes ? "no" : "yes",
        actor: seller,
        usdgAmount: usdgOut,
        yesPctAfter: pct,
      });
    } else if (ev === "MarketResolved") {
      const { finalOutcome } = log.args as { finalOutcome: number };
      const finalPct = finalOutcome === 1 ? 100 : finalOutcome === 2 ? 0 : 50;
      points.push({
        blockNumber: log.blockNumber,
        yesPct: finalPct,
        label: "Settled",
        detail: finalOutcome === 1 ? "Settled Yes ($1.00)" : finalOutcome === 2 ? "Settled No ($0.00)" : "Settled Invalid ($0.50)",
      });
    }
  }

  return { points, activity: activity.reverse() };
}

export async function ensureAllowance(
  publicClient: PublicClient,
  walletClient: WalletClient,
  usdgAddress: Address,
  spender: Address,
  currentAllowance: bigint,
  needed: bigint
): Promise<void> {
  if (currentAllowance >= needed) return;
  const hash = await walletClient.writeContract({
    account: walletClient.account!,
    chain: walletClient.chain,
    address: usdgAddress,
    abi: erc20Abi,
    functionName: "approve",
    args: [spender, needed * 10n],
  });
  await publicClient.waitForTransactionReceipt({ hash });
}

export async function simulateAnvilClosingBell(
  market: MarketSnapshot,
  finalPriceUsd: number
): Promise<Hex> {
  const rpcUrl = SUPPORTED_NETWORKS.anvil.rpcUrls.default.http[0];
  const publicClient = makePublicClient("anvil");
  const oracleWallet = makeAnvilDemoWallet("oracle");

  // 1) Push a pre-expiry round strictly before resolveTime
  const preTime = market.resolveTime - 60n;
  const preHash = await oracleWallet.writeContract({
    account: oracleWallet.account!,
    chain: SUPPORTED_NETWORKS.anvil,
    address: market.priceFeed,
    abi: aggregatorV3Abi,
    functionName: "pushRound",
    args: [market.feedPrice8, preTime],
  });
  await publicClient.waitForTransactionReceipt({ hash: preHash });

  // 2) Push the exact first closing-bell round at resolveTime + 30s
  const closeTime = market.resolveTime + 30n;
  const rawAnswer = BigInt(Math.round(finalPriceUsd * 1e8));
  const closeHash = await oracleWallet.writeContract({
    account: oracleWallet.account!,
    chain: SUPPORTED_NETWORKS.anvil,
    address: market.priceFeed,
    abi: aggregatorV3Abi,
    functionName: "pushRound",
    args: [rawAnswer, closeTime],
  });
  await publicClient.waitForTransactionReceipt({ hash: closeHash });

  // 3) Advance local Anvil block timestamp to resolveTime + 60s
  const targetTimestamp = Number(market.resolveTime + 60n);
  await fetch(rpcUrl, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "evm_setNextBlockTimestamp",
      params: [targetTimestamp],
    }),
  });
  await fetch(rpcUrl, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 2, method: "evm_mine", params: [] }),
  });

  // 4) Permissionlessly resolve via ChainlinkEquityResolver.resolveLatest
  const resHash = await oracleWallet.writeContract({
    account: oracleWallet.account!,
    chain: SUPPORTED_NETWORKS.anvil,
    address: market.resolver,
    abi: resolverAbi,
    functionName: "resolveLatest",
    args: [market.address],
  });
  await publicClient.waitForTransactionReceipt({ hash: resHash });
  return resHash;
}

export interface OnChainStylusAnalytics {
  fpmmProbE6: bigint;
  stylusFairProbE6: bigint;
  edgeBps: bigint;
  deltaE6: bigint;
  gammaE6: bigint;
  vegaE6: bigint;
  impliedVolBps: bigint;
  ivSolvable: boolean;
  currentFeeBps: number;
  suggestedFeeBps: number;
  stylusEngineVersion: bigint;
}

export async function fetchStylusAnalytics(
  network: NetworkKey,
  marketAddress: Address,
  refVolBps: bigint,
  riskFreeRateBps = 450n
): Promise<OnChainStylusAnalytics | null> {
  const dep = DEPLOYMENTS[network];
  if (!dep.analyticsLens) return null;
  const client = makePublicClient(network);
  const res = await client.readContract({
    address: dep.analyticsLens,
    abi: analyticsLensAbi,
    functionName: "analyzeMarket",
    args: [marketAddress, refVolBps, riskFreeRateBps],
  });
  return {
    fpmmProbE6: res.fpmmProbE6,
    stylusFairProbE6: res.stylusFairProbE6,
    edgeBps: res.edgeBps,
    deltaE6: res.deltaE6,
    gammaE6: res.gammaE6,
    vegaE6: res.vegaE6,
    impliedVolBps: res.impliedVolBps,
    ivSolvable: res.ivSolvable,
    currentFeeBps: Number(res.currentFeeBps),
    suggestedFeeBps: Number(res.suggestedFeeBps),
    stylusEngineVersion: res.stylusEngineVersion,
  };
}
