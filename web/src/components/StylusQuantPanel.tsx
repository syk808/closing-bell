"use client";

import { Cpu, ExternalLink } from "lucide-react";
import type { Address } from "viem";
import { shortAddress } from "@/lib/format";

export interface StylusAnalyticsData {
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

interface StylusQuantPanelProps {
  ticker: string;
  analytics: StylusAnalyticsData | null;
  loading: boolean;
  error?: string | null;
  isSupportedNetwork: boolean;
  refVolPct: number;
  onRefVolChange: (volPct: number) => void;
  stylusPricerAddress?: Address;
  analyticsLensAddress?: Address;
  explorerBaseUrl?: string;
}

export default function StylusQuantPanel({
  ticker,
  analytics,
  loading,
  error,
  isSupportedNetwork,
  refVolPct,
  onRefVolChange,
  stylusPricerAddress,
  analyticsLensAddress,
  explorerBaseUrl,
}: StylusQuantPanelProps) {
  const fairPct = analytics ? Number(analytics.stylusFairProbE6) / 10_000 : null;
  const fpmmPct = analytics ? Number(analytics.fpmmProbE6) / 10_000 : null;
  const edgeBpsNum = analytics ? Number(analytics.edgeBps) : 0;
  const deltaPerDollar = analytics ? Number(analytics.deltaE6) / 10_000 : 0; // percentage points per $1 move
  const gammaPerDollar2 = analytics ? Number(analytics.gammaE6) / 10_000 : 0;
  const vegaPerVolPct = analytics ? Number(analytics.vegaE6) / 10_000 : 0;
  const pinRiskElevated = analytics ? analytics.suggestedFeeBps > analytics.currentFeeBps : false;

  const isStylusWasmLive = analytics ? analytics.stylusEngineVersion === 1n : false;

  return (
    <div className="panel">
      <h2 className="section-heading">
        <span style={{ display: "inline-flex", alignItems: "center", gap: 8 }}>
          <Cpu size={16} color="var(--accent)" />
          <span>On-Chain Black-Scholes &amp; IV Quant Engine</span>
        </span>
        <span className="stylus-badge tabular">
          {analytics
            ? isStylusWasmLive
              ? "Stylus Rust/WASM · Live"
              : "EVM Parity Live · Stylus WASM Ready"
            : loading
              ? "Querying on-chain engine..."
              : "Testnet 46630"}
        </span>
      </h2>

      <p className="market-subline" style={{ marginBottom: 14 }}>
        Live on-chain call via <span className="code-inline">ClosingBellAnalyticsLens</span>{" "}
        running deterministic fixed-point Black-Scholes fair value, binary Greeks, and 40-step IV
        bisection — bit-identical to our compiled{" "}
        <span className="code-inline">13.2 KB</span> Arbitrum Stylus Rust/WASM module (hot-swappable
        via <span className="code-inline">IClosingBellStylusPricer</span> once Arbitrum Security
        Council lifts the <span className="code-inline">ArbWasm</span> activation pause).
      </p>

      <div className="vol-control-row tabular">
        <label htmlFor="stylus-vol-slider" className="field-label" style={{ marginBottom: 0 }}>
          <span>Reference annualized volatility for {ticker}</span>
          <span className="vol-readout">{refVolPct}% IV</span>
        </label>
        <input
          id="stylus-vol-slider"
          type="range"
          min={15}
          max={110}
          step={1}
          value={refVolPct}
          disabled={!isSupportedNetwork}
          onChange={(e) => onRefVolChange(Number(e.target.value))}
          className="vol-slider"
        />
      </div>

      {!analytics ? (
        <p className="helper-note" style={{ marginTop: 10 }}>
          {loading
            ? "Querying on-chain Black-Scholes fair value, Greeks, and 40-step IV bisection..."
            : error
              ? `On-chain quant query failed: ${error}`
              : isSupportedNetwork
                ? "Awaiting live market telemetry from ClosingBellAnalyticsLens..."
                : "Switch to Robinhood Testnet (46630) to query the live on-chain Black-Scholes quant engine."}
        </p>
      ) : (
        <>
          <div className="quant-grid tabular">
            <div className="quant-cell">
              <div className="fact-label">BS fair probability</div>
              <div className="fact-value">{fairPct?.toFixed(1)}%</div>
              <div className="fact-note">
                vs FPMM {fpmmPct?.toFixed(1)}%
              </div>
            </div>

            <div className="quant-cell">
              <div className="fact-label">Market vs fair edge</div>
              <div
                className={`fact-value ${
                  edgeBpsNum > 50 ? "text-yes" : edgeBpsNum < -50 ? "text-no" : ""
                }`}
              >
                {edgeBpsNum >= 0 ? `+${edgeBpsNum}` : edgeBpsNum} bps
              </div>
              <div className="fact-note">
                {edgeBpsNum > 50
                  ? "FPMM richer than BS"
                  : edgeBpsNum < -50
                    ? "FPMM cheaper than BS"
                    : "Aligned with fair value"}
              </div>
            </div>

            <div className="quant-cell">
              <div className="fact-label">On-chain implied vol</div>
              <div className="fact-value">
                {analytics.ivSolvable
                  ? `${(Number(analytics.impliedVolBps) / 100).toFixed(1)}%`
                  : "Drift cap"}
              </div>
              <div className="fact-note">
                {analytics.ivSolvable
                  ? "40-step on-chain bisection"
                  : "Above risk-neutral BS bound"}
              </div>
            </div>

            <div className="quant-cell">
              <div className="fact-label">Pin-risk LP fee advice</div>
              <div
                className="fact-value"
                style={{ color: pinRiskElevated ? "var(--warn)" : "var(--ink)" }}
              >
                {(analytics.suggestedFeeBps / 100).toFixed(2)}%
              </div>
              <div className="fact-note">
                Pool {(analytics.currentFeeBps / 100).toFixed(2)}% ·{" "}
                {pinRiskElevated ? "Pin-risk surcharge" : "Calm regime"}
              </div>
            </div>
          </div>

          <div className="greeks-bar tabular">
            <span>
              <strong>Delta</strong>{" "}
              {deltaPerDollar >= 0 ? "+" : ""}
              {deltaPerDollar.toFixed(3)} pp/$1
            </span>
            <span>
              <strong>Gamma</strong>{" "}
              {gammaPerDollar2 >= 0 ? "+" : ""}
              {gammaPerDollar2.toFixed(4)}
            </span>
            <span>
              <strong>Vega</strong>{" "}
              {vegaPerVolPct >= 0 ? "+" : ""}
              {vegaPerVolPct.toFixed(3)} pp/+1% IV
            </span>
          </div>

          {(stylusPricerAddress || analyticsLensAddress) && (
            <div className="parity-footer tabular">
              {stylusPricerAddress && (
                <span>
                  {isStylusWasmLive ? "Stylus WASM Pricer:" : "Quant Pricer (EVM):"} {" "}
                  {explorerBaseUrl ? (
                    <a
                      href={`${explorerBaseUrl}/address/${stylusPricerAddress}`}
                      target="_blank"
                      rel="noreferrer"
                      className="tape-link"
                    >
                      {shortAddress(stylusPricerAddress)}{" "}
                      <ExternalLink size={11} style={{ verticalAlign: "middle" }} />
                    </a>
                  ) : (
                    <span className="code-inline">{shortAddress(stylusPricerAddress)}</span>
                  )}
                </span>
              )}
              {analyticsLensAddress && (
                <span>
                  Analytics Lens:{" "}
                  {explorerBaseUrl ? (
                    <a
                      href={`${explorerBaseUrl}/address/${analyticsLensAddress}`}
                      target="_blank"
                      rel="noreferrer"
                      className="tape-link"
                    >
                      {shortAddress(analyticsLensAddress)}{" "}
                      <ExternalLink size={11} style={{ verticalAlign: "middle" }} />
                    </a>
                  ) : (
                    <span className="code-inline">{shortAddress(analyticsLensAddress)}</span>
                  )}
                </span>
              )}
            </div>
          )}
        </>
      )}
    </div>
  );
}
