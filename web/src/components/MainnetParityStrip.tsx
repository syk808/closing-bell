"use client";

import { useEffect, useState } from "react";
import { CheckCircle2, ExternalLink } from "lucide-react";
import {
  fetchMainnetParitySnapshot,
  type MainnetParitySnapshot,
} from "@/lib/mainnetParity";
import { formatMultiplier, shortAddress } from "@/lib/format";

export default function MainnetParityStrip() {
  const [data, setData] = useState<MainnetParitySnapshot | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    const run = async () => {
      try {
        const snap = await fetchMainnetParitySnapshot();
        if (!cancelled) {
          setData(snap);
          setError(null);
        }
      } catch (err) {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : "Mainnet RPC unreachable");
        }
      }
    };
    void run();
    return () => {
      cancelled = true;
    };
  }, []);

  return (
    <div className="panel">
      <h2 className="section-heading">
        <span>Robinhood Chain Mainnet (4663) live parity check</span>
        <span className="parity-live-badge tabular">
          <CheckCircle2 size={13} />
          <span>
            {data
              ? `Block #${data.blockNumber.toLocaleString()} · Stylus v${data.stylusVersion}`
              : error
                ? "Offline"
                : "Reading 4663..."}
          </span>
        </span>
      </h2>

      <p className="market-subline" style={{ marginBottom: 14 }}>
        Read-only <span className="code-inline">eth_call</span> directly against production
        Robinhood Chain Mainnet (<span className="code-inline">4663</span>) proving live ERC-8056{" "}
        <span className="code-inline">uiMultiplier()</span> dividend drift and 6-decimal Paxos USDG
        compatibility.
      </p>

      {error ? (
        <p className="helper-note" style={{ marginTop: 0 }}>
          Unable to read Robinhood Mainnet RPC: {error}
        </p>
      ) : !data ? (
        <p className="helper-note" style={{ marginTop: 0 }}>
          Querying live production stock tokens on Chain 4663...
        </p>
      ) : (
        <>
          <div className="parity-grid tabular">
            {data.tokens.map((t) => (
              <a
                key={t.ticker}
                href={`https://robinhoodchain.blockscout.com/address/${t.address}`}
                target="_blank"
                rel="noreferrer"
                className="parity-cell"
              >
                <div className="parity-cell-head">
                  <span className="ticker-code">{t.ticker}</span>
                  <span className={`parity-tag ${t.hasDividendDrift ? "parity-tag-drift" : ""}`}>
                    {t.hasDividendDrift ? "Dividend drift" : "1.0000x"}
                  </span>
                </div>
                <div className="parity-mult">{formatMultiplier(t.uiMultiplier)}</div>
                <div className="parity-addr">
                  <span>{shortAddress(t.address)}</span>
                  <ExternalLink size={11} />
                </div>
              </a>
            ))}
          </div>

          <div className="parity-footer tabular">
            <span>
              Mainnet Paxos USDG ({data.usdgDecimals} dec):{" "}
              <a
                href={`https://robinhoodchain.blockscout.com/address/${data.usdgAddress}`}
                target="_blank"
                rel="noreferrer"
                className="tape-link"
              >
                {shortAddress(data.usdgAddress)}
              </a>
            </span>
            <span>Fork-verified via Forge (--evm-version cancun)</span>
          </div>
        </>
      )}
    </div>
  );
}
