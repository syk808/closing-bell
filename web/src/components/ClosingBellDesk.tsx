"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { formatUnits, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  Activity,
  CheckCircle2,
  Coins,
  RefreshCw,
  ShieldCheck,
  Wallet,
} from "lucide-react";
import {
  erc20Abi,
  predictionMarketAbi,
  resolverAbi,
} from "@/lib/abis";
import { SUPPORTED_NETWORKS, type NetworkKey } from "@/lib/chains";
import { DEPLOYMENTS } from "@/lib/deployments";
import {
  formatCountdown,
  formatMultiplier,
  formatPrice8,
  formatProbability,
  formatUsdg,
  outcomeLabel,
  parseUsdgInput,
  shortAddress,
} from "@/lib/format";
import {
  ANVIL_DEMO_TRADER_KEY,
  ensureAllowance,
  fetchMarketActivity,
  fetchProtocolSnapshot,
  fetchStylusAnalytics,
  makeAnvilDemoWallet,
  makeBrowserWallet,
  makePublicClient,
  simulateAnvilClosingBell,
  type MarketActivityData,
  type MarketSnapshot,
  type OnChainStylusAnalytics,
  type ProtocolSnapshot,
} from "@/lib/protocol";
import MainnetParityStrip from "./MainnetParityStrip";
import OddsChart from "./OddsChart";
import StylusQuantPanel from "./StylusQuantPanel";

type TicketTab = "trade" | "liquidity" | "settle";
type TradeAction = "buy" | "sell";
type LpAction = "add" | "remove";

const DEMO_TRADER_ADDRESS = privateKeyToAccount(ANVIL_DEMO_TRADER_KEY).address;

interface ToastState {
  text: string;
  isError?: boolean;
}

export default function ClosingBellDesk() {
  const [network, setNetwork] = useState<NetworkKey>("robinhoodTestnet");
  const [walletMode, setWalletMode] = useState<"demo" | "browser">("browser");
  const [browserAccount, setBrowserAccount] = useState<Address | null>(null);

  const [snapshot, setSnapshot] = useState<ProtocolSnapshot | null>(null);
  const [selectedAddress, setSelectedAddress] = useState<Address | null>(null);
  const [loading, setLoading] = useState(true);
  const [busyAction, setBusyAction] = useState<string | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);

  // Order ticket state
  const [ticketTab, setTicketTab] = useState<TicketTab>("trade");
  const [tradeAction, setTradeAction] = useState<TradeAction>("buy");
  const [lpAction, setLpAction] = useState<LpAction>("add");
  const [buyYes, setBuyYes] = useState(true);
  const [amountInput, setAmountInput] = useState("250");
  const [simPriceInput, setSimPriceInput] = useState("150.00");

  // Live on-chain quote preview
  const [quotePrimary, setQuotePrimary] = useState<bigint>(0n);
  const [quoteFee, setQuoteFee] = useState<bigint>(0n);
  const [quoteExcessYes, setQuoteExcessYes] = useState<bigint>(0n);
  const [quoteExcessNo, setQuoteExcessNo] = useState<bigint>(0n);
  const [activityData, setActivityData] = useState<MarketActivityData>({ points: [], activity: [] });
  const [refVolPct, setRefVolPct] = useState<number>(55);
  const [stylusAnalytics, setStylusAnalytics] = useState<OnChainStylusAnalytics | null>(null);
  const [stylusLoading, setStylusLoading] = useState<boolean>(false);
  const [stylusError, setStylusError] = useState<string | null>(null);
  const refreshSeqRef = useRef(0);

  const [toast, setToast] = useState<ToastState | null>(null);

  const activeAccount: Address | null = useMemo(() => {
    if (network === "anvil" && walletMode === "demo") return DEMO_TRADER_ADDRESS;
    return browserAccount;
  }, [network, walletMode, browserAccount]);

  const showToast = useCallback((text: string, isError = false) => {
    setToast({ text, isError });
  }, []);

  useEffect(() => {
    if (!toast) return;
    const t = setTimeout(() => setToast(null), 4500);
    return () => clearTimeout(t);
  }, [toast]);

  const refresh = useCallback(async () => {
    const seq = ++refreshSeqRef.current;
    try {
      setLoadError(null);
      const next = await fetchProtocolSnapshot(network, activeAccount);
      if (seq !== refreshSeqRef.current) return;
      setSnapshot(next);
      if (next.markets.length > 0) {
        setSelectedAddress((prev) =>
          prev && next.markets.some((m) => m.address === prev)
            ? prev
            : next.markets[0].address
        );
      } else {
        setSelectedAddress(null);
      }
    } catch (err) {
      if (seq !== refreshSeqRef.current) return;
      const msg = err instanceof Error ? err.message : "Failed to load chain state";
      setLoadError(msg);
      setSnapshot(null);
    } finally {
      if (seq === refreshSeqRef.current) {
        setLoading(false);
      }
    }
  }, [network, activeAccount]);

  useEffect(() => {
    setLoading(true);
    void refresh();
  }, [refresh]);

  const activeMarket: MarketSnapshot | null = useMemo(() => {
    if (!snapshot || snapshot.markets.length === 0) return null;
    return (
      snapshot.markets.find((m) => m.address === selectedAddress) ??
      snapshot.markets[0]
    );
  }, [snapshot, selectedAddress]);

  // Keep simulated settlement price & default reference IV calibrated to selected ticker
  useEffect(() => {
    setStylusAnalytics(null);
    setStylusError(null);
    if (!activeMarket) return;
    const strikeUsd = Number(formatUnits(activeMarket.strikePrice, 8));
    setSimPriceInput((strikeUsd + 5).toFixed(2));
    const defaultVolByTicker: Record<string, number> = {
      NVDA: 55,
      AAPL: 28,
      TSLA: 65,
    };
    setRefVolPct(defaultVolByTicker[activeMarket.ticker] ?? 45);
  }, [activeMarket?.address, activeMarket?.strikePrice, activeMarket?.ticker]);

  // Query live on-chain Black-Scholes / IV analytics via ClosingBellAnalyticsLens
  useEffect(() => {
    let cancelled = false;
    if (!activeMarket || !DEPLOYMENTS[network].analyticsLens) {
      setStylusAnalytics(null);
      setStylusError(null);
      setStylusLoading(false);
      return;
    }
    setStylusLoading(true);
    setStylusError(null);
    const timer = setTimeout(() => {
      void (async () => {
        try {
          const res = await fetchStylusAnalytics(
            network,
            activeMarket.address,
            BigInt(refVolPct * 100)
          );
          if (!cancelled) {
            setStylusAnalytics(res);
            setStylusError(null);
          }
        } catch (err) {
          if (!cancelled) {
            setStylusAnalytics(null);
            setStylusError(err instanceof Error ? err.message : "RPC call reverted");
          }
        } finally {
          if (!cancelled) setStylusLoading(false);
        }
      })();
    }, 120);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [activeMarket, network, refVolPct]);

  // Fetch real on-chain probability trajectory & recent trade tape for active market
  useEffect(() => {
    let cancelled = false;
    if (!activeMarket) {
      setActivityData({ points: [], activity: [] });
      return;
    }
    const run = async () => {
      try {
        const res = await fetchMarketActivity(network, activeMarket);
        if (!cancelled) setActivityData(res);
      } catch {
        if (!cancelled) setActivityData({ points: [], activity: [] });
      }
    };
    void run();
    return () => {
      cancelled = true;
    };
  }, [activeMarket, network]);

  // Fetch live on-chain quote whenever input, side, or selected market changes
  useEffect(() => {
    let cancelled = false;
    const rawAmount = parseUsdgInput(amountInput);

    if (!activeMarket || rawAmount === 0n || activeMarket.outcome !== 0) {
      setQuotePrimary(0n);
      setQuoteFee(0n);
      setQuoteExcessYes(0n);
      setQuoteExcessNo(0n);
      return;
    }

    const run = async () => {
      try {
        const client = makePublicClient(network);
        if (ticketTab === "trade") {
          if (tradeAction === "buy") {
            const [sharesOut, fee] = await client.readContract({
              address: activeMarket.address,
              abi: predictionMarketAbi,
              functionName: "quoteBuy",
              args: [buyYes, rawAmount],
            });
            if (!cancelled) {
              setQuotePrimary(sharesOut);
              setQuoteFee(fee);
            }
          } else {
            const [usdgOut, fee] = await client.readContract({
              address: activeMarket.address,
              abi: predictionMarketAbi,
              functionName: "quoteSell",
              args: [buyYes, rawAmount],
            });
            if (!cancelled) {
              setQuotePrimary(usdgOut);
              setQuoteFee(fee);
            }
          }
        } else if (ticketTab === "liquidity" && lpAction === "add") {
          const [lpMinted, exYes, exNo] = await client.readContract({
            address: activeMarket.address,
            abi: predictionMarketAbi,
            functionName: "quoteAddLiquidity",
            args: [rawAmount],
          });
          if (!cancelled) {
            setQuotePrimary(lpMinted);
            setQuoteFee(0n);
            setQuoteExcessYes(exYes);
            setQuoteExcessNo(exNo);
          }
        } else {
          if (!cancelled) {
            setQuotePrimary(0n);
            setQuoteFee(0n);
            setQuoteExcessYes(0n);
            setQuoteExcessNo(0n);
          }
        }
      } catch {
        if (!cancelled) {
          setQuotePrimary(0n);
          setQuoteFee(0n);
        }
      }
    };

    void run();
    return () => {
      cancelled = true;
    };
  }, [activeMarket, amountInput, buyYes, lpAction, network, ticketTab, tradeAction]);

  const getWalletClient = async () => {
    if (network === "anvil" && walletMode === "demo") {
      return makeAnvilDemoWallet("trader");
    }
    const { walletClient, address } = await makeBrowserWallet(network);
    setBrowserAccount(address);
    return walletClient;
  };

  const handleConnectBrowserWallet = async () => {
    try {
      setBusyAction("Connecting wallet...");
      const { address } = await makeBrowserWallet(network);
      setBrowserAccount(address);
      setWalletMode("browser");
      showToast(`Connected ${shortAddress(address)}`);
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Wallet connection failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleFaucet = async () => {
    const dep = DEPLOYMENTS[network];
    try {
      setBusyAction("Requesting test USDG...");
      const publicClient = makePublicClient(network);
      const walletClient = await getWalletClient();
      const hash = await walletClient.writeContract({
        account: walletClient.account!,
        chain: walletClient.chain,
        address: dep.usdg,
        abi: erc20Abi,
        functionName: "faucet",
      });
      await publicClient.waitForTransactionReceipt({ hash });
      await refresh();
      showToast("Minted 1,000.00 test USDG");
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Faucet call failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleTradeSubmit = async () => {
    if (!activeMarket) return;
    const rawAmount = parseUsdgInput(amountInput);
    if (rawAmount === 0n) {
      showToast("Enter a positive amount first", true);
      return;
    }

    try {
      setBusyAction(tradeAction === "buy" ? "Buying shares..." : "Selling shares...");
      const publicClient = makePublicClient(network);
      const walletClient = await getWalletClient();

      if (tradeAction === "buy") {
        await ensureAllowance(
          publicClient,
          walletClient,
          activeMarket.collateral,
          activeMarket.address,
          activeMarket.userAllowance,
          rawAmount
        );
        const minOut = (quotePrimary * 99n) / 100n;
        const hash = await walletClient.writeContract({
          account: walletClient.account!,
          chain: walletClient.chain,
          address: activeMarket.address,
          abi: predictionMarketAbi,
          functionName: "buy",
          args: [buyYes, rawAmount, minOut],
        });
        await publicClient.waitForTransactionReceipt({ hash });
        await refresh();
        showToast(
          `Bought ${formatUsdg(quotePrimary)} ${buyYes ? "Yes" : "No"} shares for ${formatUsdg(rawAmount)} USDG`
        );
      } else {
        const minOut = (quotePrimary * 99n) / 100n;
        const hash = await walletClient.writeContract({
          account: walletClient.account!,
          chain: walletClient.chain,
          address: activeMarket.address,
          abi: predictionMarketAbi,
          functionName: "sell",
          args: [buyYes, rawAmount, minOut],
        });
        await publicClient.waitForTransactionReceipt({ hash });
        await refresh();
        showToast(`Sold ${formatUsdg(rawAmount)} ${buyYes ? "Yes" : "No"} shares`);
      }
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Trade transaction reverted", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleLiquiditySubmit = async () => {
    if (!activeMarket) return;
    const rawAmount = parseUsdgInput(amountInput);
    if (rawAmount === 0n) {
      showToast("Enter a positive amount first", true);
      return;
    }

    try {
      setBusyAction(lpAction === "add" ? "Adding liquidity..." : "Removing liquidity...");
      const publicClient = makePublicClient(network);
      const walletClient = await getWalletClient();

      if (lpAction === "add") {
        await ensureAllowance(
          publicClient,
          walletClient,
          activeMarket.collateral,
          activeMarket.address,
          activeMarket.userAllowance,
          rawAmount
        );
        const minLp = (quotePrimary * 99n) / 100n;
        const hash = await walletClient.writeContract({
          account: walletClient.account!,
          chain: walletClient.chain,
          address: activeMarket.address,
          abi: predictionMarketAbi,
          functionName: "addLiquidity",
          args: [rawAmount, minLp],
        });
        await publicClient.waitForTransactionReceipt({ hash });
        await refresh();
        showToast(`Added ${formatUsdg(rawAmount)} USDG liquidity`);
      } else {
        const hash = await walletClient.writeContract({
          account: walletClient.account!,
          chain: walletClient.chain,
          address: activeMarket.address,
          abi: predictionMarketAbi,
          functionName: "removeLiquidity",
          args: [rawAmount, 0n, 0n, 0n],
        });
        await publicClient.waitForTransactionReceipt({ hash });
        await refresh();
        showToast(`Removed ${formatUsdg(rawAmount)} LP shares`);
      }
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Liquidity transaction failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleClaimFees = async () => {
    if (!activeMarket) return;
    try {
      setBusyAction("Claiming LP fees...");
      const publicClient = makePublicClient(network);
      const walletClient = await getWalletClient();
      const hash = await walletClient.writeContract({
        account: walletClient.account!,
        chain: walletClient.chain,
        address: activeMarket.address,
        abi: predictionMarketAbi,
        functionName: "claimLpFees",
      });
      await publicClient.waitForTransactionReceipt({ hash });
      await refresh();
      showToast("Claimed accrued USDG LP fees");
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Fee claim failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleSimulateCloseAndResolve = async () => {
    if (!activeMarket || network !== "anvil") return;
    const priceNum = Number(simPriceInput);
    if (!Number.isFinite(priceNum) || priceNum <= 0) {
      showToast("Enter a valid positive settlement price", true);
      return;
    }

    try {
      setBusyAction("Settling via Chainlink resolver...");
      await simulateAnvilClosingBell(activeMarket, priceNum);
      await refresh();
      showToast(`Settled ${activeMarket.ticker} at $${priceNum.toFixed(2)} via Chainlink round proof`);
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Settlement simulation failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleResolveLatest = async () => {
    if (!activeMarket) return;
    try {
      setBusyAction("Resolving via Chainlink...");
      const publicClient = makePublicClient(network);
      const walletClient = await getWalletClient();
      const hash = await walletClient.writeContract({
        account: walletClient.account!,
        chain: walletClient.chain,
        address: activeMarket.resolver,
        abi: resolverAbi,
        functionName: "resolveLatest",
        args: [activeMarket.address],
      });
      await publicClient.waitForTransactionReceipt({ hash });
      await refresh();
      showToast("Market settled on-chain via Chainlink");
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Chainlink resolve failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleRedeem = async () => {
    if (!activeMarket) return;
    try {
      setBusyAction("Redeeming USDG...");
      const publicClient = makePublicClient(network);
      const walletClient = await getWalletClient();
      const hash = await walletClient.writeContract({
        account: walletClient.account!,
        chain: walletClient.chain,
        address: activeMarket.address,
        abi: predictionMarketAbi,
        functionName: "redeem",
      });
      await publicClient.waitForTransactionReceipt({ hash });
      await refresh();
      showToast("Redeemed winning shares for USDG");
    } catch (err) {
      showToast(err instanceof Error ? err.message : "Redeem failed", true);
    } finally {
      setBusyAction(null);
    }
  };

  const handleQuickMax = () => {
    if (!activeMarket || !snapshot) return;
    if (ticketTab === "trade") {
      if (tradeAction === "buy") {
        setAmountInput(formatUnits(snapshot.usdgBalance, 6));
      } else {
        const held = buyYes ? activeMarket.userYes : activeMarket.userNo;
        setAmountInput(formatUnits(held, 6));
      }
    } else if (ticketTab === "liquidity") {
      if (lpAction === "add") {
        setAmountInput(formatUnits(snapshot.usdgBalance, 6));
      } else {
        setAmountInput(formatUnits(activeMarket.userLp, 6));
      }
    }
  };

  const odds = useMemo(() => {
    if (!activeMarket) {
      return { yesPct: 50, noPct: 50, yesCents: "50.0¢", noCents: "50.0¢", isFinal: false };
    }
    if (activeMarket.outcome === 1) {
      return { yesPct: 100, noPct: 0, yesCents: "$1.00", noCents: "$0.00", isFinal: true };
    }
    if (activeMarket.outcome === 2) {
      return { yesPct: 0, noPct: 100, yesCents: "$0.00", noCents: "$1.00", isFinal: true };
    }
    if (activeMarket.outcome === 3) {
      return { yesPct: 50, noPct: 50, yesCents: "$0.50", noCents: "$0.50", isFinal: true };
    }
    return { ...formatProbability(activeMarket.impliedYesProbabilityE6), isFinal: false };
  }, [activeMarket]);

  const statusText = activeMarket ? outcomeLabel(activeMarket.outcome) : "Open";
  const isMarketOpen =
    !!activeMarket &&
    !!snapshot &&
    activeMarket.outcome === 0 &&
    BigInt(snapshot.blockTimestamp) < activeMarket.bettingCloseTime;

  const redeemableUsdg = useMemo(() => {
    if (!activeMarket || activeMarket.outcome === 0) return 0n;
    if (activeMarket.outcome === 1) return activeMarket.userYes;
    if (activeMarket.outcome === 2) return activeMarket.userNo;
    return (activeMarket.userYes + activeMarket.userNo) / 2n;
  }, [activeMarket]);

  return (
    <>
      <header className="topbar">
        <div className="topbar-inner">
          <div className="brand-group">
            <span className="wordmark">ClosingBell</span>
            <span className="brand-subtitle">
              USDG equity markets on Robinhood Chain
            </span>
          </div>

          <div className="header-controls">
            <select
              aria-label="Select network"
              className="select"
              value={network}
              onChange={(e) => {
                const nextNet = e.target.value as NetworkKey;
                setSnapshot(null);
                setSelectedAddress(null);
                setStylusAnalytics(null);
                setStylusError(null);
                setNetwork(nextNet);
                setWalletMode(nextNet === "anvil" ? "demo" : "browser");
              }}
            >
              <option value="anvil">Local Anvil (31337)</option>
              <option value="robinhoodTestnet">Robinhood Testnet (46630)</option>
              <option value="robinhoodMainnet">Robinhood Chain (4663)</option>
            </select>

            {snapshot && (
              <div className="balance-pill tabular" title="Paxos USDG collateral balance">
                <Coins size={14} />
                <span>{formatUsdg(snapshot.usdgBalance)} USDG</span>
              </div>
            )}

            {network !== "robinhoodMainnet" && (
              <button
                type="button"
                className="btn"
                disabled={!!busyAction || !activeMarket}
                onClick={handleFaucet}
              >
                Get 1,000 test USDG
              </button>
            )}

            {network === "anvil" && walletMode === "demo" ? (
              <button
                type="button"
                className="btn btn-primary"
                disabled={!!busyAction}
                onClick={handleConnectBrowserWallet}
                title="Currently using local Anvil demo signer; click to connect MetaMask/Rabby"
              >
                <Wallet size={14} />
                <span>Demo {shortAddress(DEMO_TRADER_ADDRESS)}</span>
              </button>
            ) : (
              <button
                type="button"
                className="btn btn-primary"
                disabled={!!busyAction}
                onClick={handleConnectBrowserWallet}
              >
                <Wallet size={14} />
                <span>
                  {browserAccount ? shortAddress(browserAccount) : "Connect wallet"}
                </span>
              </button>
            )}

            <button
              type="button"
              className="btn"
              aria-label="Refresh on-chain data"
              disabled={!!busyAction}
              onClick={() => void refresh()}
            >
              <RefreshCw size={14} />
            </button>
          </div>
        </div>
      </header>

      <main className="workspace">
        <section>
          {loading ? (
            <div className="panel">
              <p className="market-subline" style={{ marginBottom: 0 }}>
                Reading deployed markets from {SUPPORTED_NETWORKS[network].name}...
              </p>
            </div>
          ) : loadError ? (
            <div className="panel">
              <h1 className="market-headline">Unable to reach {SUPPORTED_NETWORKS[network].name}</h1>
              <p className="market-subline">{loadError}</p>
              <button type="button" className="btn btn-primary" onClick={() => void refresh()}>
                Retry connection
              </button>
            </div>
          ) : !activeMarket ? (
            <div className="panel">
              <h1 className="market-headline">No markets deployed on {SUPPORTED_NETWORKS[network].name}</h1>
              <p className="market-subline" style={{ marginBottom: 0 }}>
                Deploy MarketFactory via script/DeployClosingBell.s.sol and configure the factory address in web/src/lib/deployments.ts, or switch to Local Anvil (31337) to test live contracts.
              </p>
            </div>
          ) : (
            <>
              <div className="market-strip" role="tablist" aria-label="Equity prediction markets">
                {snapshot?.markets.map((m) => {
                  const mOdds = formatProbability(m.impliedYesProbabilityE6);
                  const mStatus = outcomeLabel(m.outcome);
                  const active = m.address === activeMarket.address;
                  return (
                    <button
                      key={m.address}
                      type="button"
                      role="tab"
                      aria-selected={active}
                      className={`market-tab ${active ? "market-tab-active" : ""}`}
                      onClick={() => setSelectedAddress(m.address)}
                    >
                      <div className="market-tab-head">
                        <span className="ticker-code">{m.ticker}</span>
                        <span
                          className={`status-chip status-${mStatus.toLowerCase()}`}
                        >
                          {mStatus}
                        </span>
                      </div>
                      <div className="market-tab-strike tabular">
                        {m.isGreaterOrEqual ? "Close ≥ " : "Close < "}
                        {formatPrice8(m.strikePrice)}
                      </div>
                      <div className="market-tab-odds tabular">
                        <span className="text-yes">Yes {mOdds.yesCents}</span>
                        <span className="text-no">No {mOdds.noCents}</span>
                      </div>
                    </button>
                  );
                })}
              </div>

              <div className="panel">
                <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12, marginBottom: 8 }}>
                  <span className={`status-chip status-${statusText.toLowerCase()}`}>
                    {statusText === "Open" && snapshot
                      ? `Closes in ${formatCountdown(activeMarket.bettingCloseTime, snapshot.blockTimestamp)}`
                      : `Settled: ${statusText}`}
                  </span>
                  <span className="fact-note tabular">
                    Pool collateral {formatUsdg(activeMarket.collateralBalance)} USDG
                  </span>
                </div>

                <h1 className="market-headline">{activeMarket.question}</h1>
                <p className="market-subline">
                  Collateralized 1:1 in Paxos USDG (6 decimals). Settled permissionlessly by Chainlink{" "}
                  {activeMarket.ticker}/USD with Robinhood{" "}
                  <span className="code-inline">uiMultiplier()</span>{" "}
                  {activeMarket.stripMultiplier ? "normalization enabled." : "in total-return mode."}
                </p>

                <div className="odds-block">
                  <div className="odds-readout tabular">
                    <div className="odds-side">
                      <span className="odds-big text-yes">{odds.yesPct.toFixed(1)}%</span>
                      <span className="odds-caption">
                        {odds.isFinal ? `Final Yes (${odds.yesCents})` : `Yes (${odds.yesCents})`}
                      </span>
                    </div>
                    <div className="odds-side">
                      <span className="odds-caption">
                        {odds.isFinal ? `Final No (${odds.noCents})` : `No (${odds.noCents})`}
                      </span>
                      <span className="odds-big text-no">{odds.noPct.toFixed(1)}%</span>
                    </div>
                  </div>
                  <div className="odds-track" aria-label={`Implied Yes probability ${odds.yesPct.toFixed(1)} percent`}>
                    <div className="odds-fill" style={{ width: `${odds.yesPct}%` }} />
                  </div>
                </div>

                <div className="facts-grid tabular">
                  <div>
                    <div className="fact-label">Strike price</div>
                    <div className="fact-value">
                      {activeMarket.isGreaterOrEqual ? "≥ " : "< "}
                      {formatPrice8(activeMarket.strikePrice)}
                    </div>
                    <div className="fact-note">
                      {activeMarket.isGreaterOrEqual ? "At or above" : "Strictly below"}
                    </div>
                  </div>

                  <div>
                    <div className="fact-label">Adjusted spot</div>
                    <div className="fact-value">{formatPrice8(activeMarket.adjustedSpotPrice8)}</div>
                    <div className="fact-note">
                      {(() => {
                        const spot = Number(formatUnits(activeMarket.adjustedSpotPrice8, 8));
                        const strike = Number(formatUnits(activeMarket.strikePrice, 8));
                        const diff = spot - strike;
                        const pct = strike > 0 ? (diff / strike) * 100 : 0;
                        const sign = diff >= 0 ? "+" : "";
                        return `Feed ${formatPrice8(activeMarket.feedPrice8)} / ${formatMultiplier(activeMarket.uiMultiplier)} (${sign}${pct.toFixed(1)}% vs strike)`;
                      })()}
                    </div>
                  </div>

                  <div>
                    <div className="fact-label">AMM reserves</div>
                    <div className="fact-value">
                      {formatUsdg(activeMarket.reserveYes, 0)} / {formatUsdg(activeMarket.reserveNo, 0)}
                    </div>
                    <div className="fact-note">Yes / No shares in pool</div>
                  </div>

                  <div>
                    <div className="fact-label">LP swap fee</div>
                    <div className="fact-value">{(activeMarket.feeBps / 100).toFixed(2)}%</div>
                    <div className="fact-note">
                      Accrued {formatUsdg(activeMarket.lpFeesBalance)} USDG
                    </div>
                  </div>
                </div>

                <OddsChart
                  points={activityData.points}
                  activity={activityData.activity}
                  fairProbPct={
                    stylusAnalytics ? Number(stylusAnalytics.stylusFairProbE6) / 10_000 : null
                  }
                  fairLabel={
                    stylusAnalytics?.stylusEngineVersion === 1n
                      ? "Stylus BS Fair"
                      : "On-Chain BS Fair"
                  }
                  explorerBaseUrl={
                    "blockExplorers" in SUPPORTED_NETWORKS[network]
                      ? SUPPORTED_NETWORKS[network].blockExplorers?.default?.url
                      : undefined
                  }
                />
              </div>

              <StylusQuantPanel
                ticker={activeMarket.ticker}
                analytics={stylusAnalytics}
                loading={stylusLoading}
                error={stylusError}
                isSupportedNetwork={!!DEPLOYMENTS[network].analyticsLens}
                refVolPct={refVolPct}
                onRefVolChange={setRefVolPct}
                stylusPricerAddress={DEPLOYMENTS[network].stylusPricer}
                analyticsLensAddress={DEPLOYMENTS[network].analyticsLens}
                explorerBaseUrl={
                  "blockExplorers" in SUPPORTED_NETWORKS[network]
                    ? SUPPORTED_NETWORKS[network].blockExplorers?.default?.url
                    : undefined
                }
              />

              <div className="panel">
                <h2 className="section-heading">
                  <span>Your position in {activeMarket.ticker}</span>
                  {activeMarket.userPendingFees > 0n && (
                    <button
                      type="button"
                      className="btn"
                      disabled={!!busyAction}
                      onClick={handleClaimFees}
                    >
                      Claim {formatUsdg(activeMarket.userPendingFees)} USDG fees
                    </button>
                  )}
                </h2>

                <div className="position-grid tabular">
                  <div className="position-cell">
                    <div className="fact-label">Yes shares</div>
                    <div className="fact-value text-yes">{formatUsdg(activeMarket.userYes)}</div>
                    <div className="fact-note">Pays 1.00 USDG if Yes</div>
                  </div>
                  <div className="position-cell">
                    <div className="fact-label">No shares</div>
                    <div className="fact-value text-no">{formatUsdg(activeMarket.userNo)}</div>
                    <div className="fact-note">Pays 1.00 USDG if No</div>
                  </div>
                  <div className="position-cell">
                    <div className="fact-label">LP shares</div>
                    <div className="fact-value">{formatUsdg(activeMarket.userLp)}</div>
                    <div className="fact-note">
                      {activeMarket.totalLpSupply > 0n
                        ? `${((Number(activeMarket.userLp) / Number(activeMarket.totalLpSupply)) * 100).toFixed(2)}% of pool`
                        : "0% of pool"}
                    </div>
                  </div>
                  <div className="position-cell">
                    <div className="fact-label">Claimable fees</div>
                    <div className="fact-value">{formatUsdg(activeMarket.userPendingFees)} USDG</div>
                    <div className="fact-note">Auto-paid on exit</div>
                  </div>
                </div>
              </div>

              <div className="panel">
                <h2 className="section-heading">
                  <span>On-chain settlement & contract verification</span>
                  <ShieldCheck size={16} color="var(--yes)" />
                </h2>
                <div className="contract-list">
                  <div className="contract-row">
                    <span className="quote-key">Market proxy (EIP-1167)</span>
                    <span className="code-inline">{activeMarket.address}</span>
                  </div>
                  <div className="contract-row">
                    <span className="quote-key">Collateral (USDG, 6 dec)</span>
                    <span className="code-inline">{activeMarket.collateral}</span>
                  </div>
                  <div className="contract-row">
                    <span className="quote-key">ChainlinkEquityResolver</span>
                    <span className="code-inline">{activeMarket.resolver}</span>
                  </div>
                  <div className="contract-row">
                    <span className="quote-key">Chainlink price feed</span>
                    <span className="code-inline">{activeMarket.priceFeed}</span>
                  </div>
                  {DEPLOYMENTS[network].stylusPricer && (
                    <div className="contract-row">
                      <span className="quote-key">Quant Pricer (Stylus ABI)</span>
                      <span className="code-inline">{DEPLOYMENTS[network].stylusPricer}</span>
                    </div>
                  )}
                  {DEPLOYMENTS[network].analyticsLens && (
                    <div className="contract-row">
                      <span className="quote-key">ClosingBellAnalyticsLens</span>
                      <span className="code-inline">{DEPLOYMENTS[network].analyticsLens}</span>
                    </div>
                  )}
                  {activeMarket.outcome !== 0 && (
                    <div className="contract-row">
                      <span className="quote-key">Final settlement price & round</span>
                      <span className="code-inline tabular">
                        {formatPrice8(activeMarket.settlementPrice)} (round #{activeMarket.settlementRoundId.toString()})
                      </span>
                    </div>
                  )}
                </div>
              </div>
            </>
          )}

          <MainnetParityStrip />
        </section>

        <aside className="ticket" aria-label="Order and settlement ticket">
          <div className="segmented" role="tablist">
            {(["trade", "liquidity", "settle"] as TicketTab[]).map((tab) => (
              <button
                key={tab}
                type="button"
                role="tab"
                aria-selected={ticketTab === tab}
                className={`seg-btn ${ticketTab === tab ? "seg-btn-active" : ""}`}
                onClick={() => setTicketTab(tab)}
              >
                {tab === "trade" ? "Trade" : tab === "liquidity" ? "Liquidity" : "Settle"}
              </button>
            ))}
          </div>

          {!activeMarket ? (
            <p className="helper-note" style={{ marginTop: 0 }}>
              Select a deployed network to load order pricing.
            </p>
          ) : ticketTab === "trade" ? (
            <div>
              <div className="mode-row">
                <button
                  type="button"
                  className={`mode-pill ${tradeAction === "buy" ? "mode-pill-active" : ""}`}
                  onClick={() => setTradeAction("buy")}
                >
                  Buy shares
                </button>
                <button
                  type="button"
                  className={`mode-pill ${tradeAction === "sell" ? "mode-pill-active" : ""}`}
                  onClick={() => setTradeAction("sell")}
                >
                  Sell shares
                </button>
              </div>

              <div className="side-toggle">
                <button
                  type="button"
                  className={`side-btn tabular ${buyYes ? "side-btn-yes-active" : ""}`}
                  onClick={() => setBuyYes(true)}
                >
                  <span>Yes</span>
                  <span>{odds.yesCents}</span>
                </button>
                <button
                  type="button"
                  className={`side-btn tabular ${!buyYes ? "side-btn-no-active" : ""}`}
                  onClick={() => setBuyYes(false)}
                >
                  <span>No</span>
                  <span>{odds.noCents}</span>
                </button>
              </div>

              <div className="field-label">
                <span>
                  {tradeAction === "buy"
                    ? "Amount (USDG)"
                    : `${buyYes ? "Yes" : "No"} shares to sell`}
                </span>
                <button type="button" className="link-btn" onClick={handleQuickMax}>
                  Max
                </button>
              </div>
              <div className="input-wrap">
                <input
                  className="input tabular"
                  type="number"
                  min="0"
                  step="any"
                  value={amountInput}
                  onChange={(e) => setAmountInput(e.target.value)}
                  placeholder="0.00"
                />
                <span className="input-unit">
                  {tradeAction === "buy" ? "USDG" : buyYes ? "YES" : "NO"}
                </span>
              </div>

              <div className="quote-box tabular">
                <div className="quote-row">
                  <span className="quote-key">
                    {tradeAction === "buy" ? "Estimated shares" : "Estimated payout"}
                  </span>
                  <span className="quote-val">
                    {formatUsdg(quotePrimary)}{" "}
                    {tradeAction === "buy" ? (buyYes ? "YES" : "NO") : "USDG"}
                  </span>
                </div>
                <div className="quote-row">
                  <span className="quote-key">Swap fee ({(activeMarket.feeBps / 100).toFixed(2)}%)</span>
                  <span className="quote-val">{formatUsdg(quoteFee)} USDG</span>
                </div>
                <div className="quote-row">
                  <span className="quote-key">Minimum received (1% guard)</span>
                  <span className="quote-val">
                    {formatUsdg((quotePrimary * 99n) / 100n)}{" "}
                    {tradeAction === "buy" ? (buyYes ? "YES" : "NO") : "USDG"}
                  </span>
                </div>
              </div>

              <button
                type="button"
                className={`btn btn-full ${buyYes ? "btn-yes" : "btn-no"}`}
                disabled={!isMarketOpen || !!busyAction || quotePrimary === 0n}
                onClick={handleTradeSubmit}
              >
                {busyAction
                  ? busyAction
                  : !isMarketOpen
                    ? `Market ${statusText.toLowerCase()}`
                    : `${tradeAction === "buy" ? "Buy" : "Sell"} ${buyYes ? "Yes" : "No"}`}
              </button>

              <p className="helper-note">
                Every trade enforces on-chain slippage protection and preserves 100% USDG collateral solvency.
              </p>
            </div>
          ) : ticketTab === "liquidity" ? (
            <div>
              <div className="mode-row">
                <button
                  type="button"
                  className={`mode-pill ${lpAction === "add" ? "mode-pill-active" : ""}`}
                  onClick={() => setLpAction("add")}
                >
                  Add liquidity
                </button>
                <button
                  type="button"
                  className={`mode-pill ${lpAction === "remove" ? "mode-pill-active" : ""}`}
                  onClick={() => setLpAction("remove")}
                >
                  Remove liquidity
                </button>
              </div>

              <div className="field-label">
                <span>{lpAction === "add" ? "Deposit (USDG)" : "LP shares to burn"}</span>
                <button type="button" className="link-btn" onClick={handleQuickMax}>
                  Max
                </button>
              </div>
              <div className="input-wrap">
                <input
                  className="input tabular"
                  type="number"
                  min="0"
                  step="any"
                  value={amountInput}
                  onChange={(e) => setAmountInput(e.target.value)}
                  placeholder="0.00"
                />
                <span className="input-unit">{lpAction === "add" ? "USDG" : "LP"}</span>
              </div>

              {lpAction === "add" && (
                <div className="quote-box tabular">
                  <div className="quote-row">
                    <span className="quote-key">Estimated LP shares</span>
                    <span className="quote-val">{formatUsdg(quotePrimary)} LP</span>
                  </div>
                  <div className="quote-row">
                    <span className="quote-key">Min LP shares (1% guard)</span>
                    <span className="quote-val">{formatUsdg((quotePrimary * 99n) / 100n)} LP</span>
                  </div>
                  {(quoteExcessYes > 0n || quoteExcessNo > 0n) && (
                    <div className="quote-row">
                      <span className="quote-key">Imbalance surplus returned</span>
                      <span className="quote-val">
                        {quoteExcessYes > 0n
                          ? `${formatUsdg(quoteExcessYes)} YES`
                          : `${formatUsdg(quoteExcessNo)} NO`}
                      </span>
                    </div>
                  )}
                </div>
              )}

              <button
                type="button"
                className="btn btn-primary btn-full"
                disabled={
                  !!busyAction ||
                  (lpAction === "add" && (!isMarketOpen || quotePrimary === 0n)) ||
                  (lpAction === "remove" && activeMarket.userLp === 0n)
                }
                onClick={handleLiquiditySubmit}
              >
                {busyAction
                  ? busyAction
                  : lpAction === "add"
                    ? "Add USDG liquidity"
                    : "Remove liquidity & collect fees"}
              </button>

              <p className="helper-note">
                Adding liquidity never shifts market odds. Removing liquidity works both before and after settlement and automatically pays accrued LP fees.
              </p>
            </div>
          ) : (
            <div>
              {activeMarket.outcome === 0 ? (
                <>
                  <div className="quote-box tabular">
                    <div className="quote-row">
                      <span className="quote-key">Status</span>
                      <span className="quote-val">Awaiting Chainlink closing round</span>
                    </div>
                    <div className="quote-row">
                      <span className="quote-key">Rule</span>
                      <span className="quote-val">
                        {activeMarket.ticker} {activeMarket.isGreaterOrEqual ? "≥" : "<"}{" "}
                        {formatPrice8(activeMarket.strikePrice)}
                      </span>
                    </div>
                    <div className="quote-row">
                      <span className="quote-key">Robinhood uiMultiplier()</span>
                      <span className="quote-val">{formatMultiplier(activeMarket.uiMultiplier)}</span>
                    </div>
                  </div>

                  {network === "anvil" ? (
                    <>
                      <div className="field-label">
                        <span>Simulated Chainlink closing price (USD)</span>
                        <Activity size={13} />
                      </div>
                      <div className="input-wrap">
                        <input
                          className="input tabular"
                          type="number"
                          min="0"
                          step="0.01"
                          value={simPriceInput}
                          onChange={(e) => setSimPriceInput(e.target.value)}
                        />
                        <span className="input-unit">USD</span>
                      </div>

                      <button
                        type="button"
                        className="btn btn-primary btn-full"
                        disabled={!!busyAction}
                        onClick={handleSimulateCloseAndResolve}
                      >
                        {busyAction ?? "Simulate closing bell & settle"}
                      </button>

                      <p className="helper-note">
                        Local Anvil demo only: writes a pre-close and closing-bell round to MockEquityFeed, advances block time, and runs ChainlinkEquityResolver.resolveLatest().
                      </p>
                    </>
                  ) : (
                    <button
                      type="button"
                      className="btn btn-primary btn-full"
                      disabled={!!busyAction}
                      onClick={handleResolveLatest}
                    >
                      {busyAction ?? "Resolve via Chainlink"}
                    </button>
                  )}
                </>
              ) : (
                <>
                  <div className="quote-box tabular">
                    <div className="quote-row">
                      <span className="quote-key">Final outcome</span>
                      <span className="quote-val">{statusText}</span>
                    </div>
                    <div className="quote-row">
                      <span className="quote-key">Settled spot price</span>
                      <span className="quote-val">{formatPrice8(activeMarket.settlementPrice)}</span>
                    </div>
                    <div className="quote-row">
                      <span className="quote-key">Your redeemable payout</span>
                      <span className="quote-val">{formatUsdg(redeemableUsdg)} USDG</span>
                    </div>
                  </div>

                  <button
                    type="button"
                    className="btn btn-yes btn-full"
                    disabled={!!busyAction || redeemableUsdg === 0n}
                    onClick={handleRedeem}
                  >
                    <CheckCircle2 size={15} />
                    <span>
                      {busyAction
                        ? busyAction
                        : redeemableUsdg > 0n
                          ? `Redeem ${formatUsdg(redeemableUsdg)} USDG`
                          : "No winning shares to redeem"}
                    </span>
                  </button>

                  {activeMarket.userLp > 0n && (
                    <button
                      type="button"
                      className="btn btn-full"
                      style={{ marginTop: 10 }}
                      disabled={!!busyAction}
                      onClick={() => {
                        setTicketTab("liquidity");
                        setLpAction("remove");
                        setAmountInput(formatUnits(activeMarket.userLp, 6));
                      }}
                    >
                      Exit {formatUsdg(activeMarket.userLp)} LP shares
                    </button>
                  )}
                </>
              )}
            </div>
          )}
        </aside>
      </main>

      {toast && (
        <div
          role="status"
          aria-live="polite"
          className={`toast ${toast.isError ? "toast-error" : ""}`}
        >
          {toast.text}
        </div>
      )}
    </>
  );
}
