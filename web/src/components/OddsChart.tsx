"use client";

import { useState } from "react";
import { formatUsdg, shortAddress } from "@/lib/format";
import type { OddsPoint, TradeActivityItem } from "@/lib/protocol";

interface OddsChartProps {
  points: OddsPoint[];
  activity: TradeActivityItem[];
  explorerBaseUrl?: string;
  fairProbPct?: number | null;
  fairLabel?: string;
}

export default function OddsChart({
  points,
  activity,
  explorerBaseUrl,
  fairProbPct,
  fairLabel = "On-Chain BS Fair",
}: OddsChartProps) {
  const [hoveredIdx, setHoveredIdx] = useState<number | null>(null);

  const width = 620;
  const height = 160;
  const padL = 36;
  const padR = 14;
  const padT = 14;
  const padB = 22;
  const innerW = width - padL - padR;
  const innerH = height - padT - padB;

  const safePoints: OddsPoint[] =
    points.length >= 2
      ? points
      : points.length === 1
        ? [
            { ...points[0], label: "Open" },
            { ...points[0], label: "Latest" },
          ]
        : [
            { blockNumber: 0n, yesPct: 50, label: "Open", detail: "Initial 50/50 pool" },
            { blockNumber: 0n, yesPct: 50, label: "Latest", detail: "Current pool" },
          ];

  const coords = safePoints.map((p, idx) => {
    const x =
      safePoints.length === 1
        ? padL + innerW / 2
        : padL + (idx / (safePoints.length - 1)) * innerW;
    const clamped = Math.max(0, Math.min(100, p.yesPct));
    const y = padT + ((100 - clamped) / 100) * innerH;
    return { x, y, point: p };
  });

  const linePath = coords
    .map((c, idx) => `${idx === 0 ? "M" : "L"} ${c.x.toFixed(1)} ${c.y.toFixed(1)}`)
    .join(" ");

  const areaPath = `${linePath} L ${coords[coords.length - 1].x.toFixed(1)} ${(padT + innerH).toFixed(1)} L ${coords[0].x.toFixed(1)} ${(padT + innerH).toFixed(1)} Z`;

  const activePoint =
    hoveredIdx !== null && coords[hoveredIdx]
      ? coords[hoveredIdx]
      : coords[coords.length - 1];

  return (
    <div className="chart-shell">
      <div className="chart-header">
        <div>
          <span className="chart-title">On-chain implied Yes history</span>
          <span className="chart-detail tabular">
            {activePoint.point.yesPct.toFixed(1)}% ({activePoint.point.detail})
          </span>
        </div>
        <span className="fact-note tabular">
          {points.length > 0 ? `${points.length} on-chain states` : "Live pool"}
        </span>
      </div>

      <svg
        viewBox={`0 0 ${width} ${height}`}
        className="chart-svg"
        role="img"
        aria-label="On-chain implied Yes probability chart"
        onMouseLeave={() => setHoveredIdx(null)}
      >
        <defs>
          <linearGradient id="yesAreaGrad" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" stopColor="#0e7c56" stopOpacity="0.18" />
            <stop offset="100%" stopColor="#0e7c56" stopOpacity="0.01" />
          </linearGradient>
        </defs>

        {[25, 50, 75].map((pct) => {
          const y = padT + ((100 - pct) / 100) * innerH;
          return (
            <g key={pct}>
              <line
                x1={padL}
                y1={y}
                x2={width - padR}
                y2={y}
                stroke={pct === 50 ? "#cdd4e0" : "#ebeff5"}
                strokeDasharray={pct === 50 ? "3 3" : undefined}
                strokeWidth="1"
              />
              <text
                x={padL - 6}
                y={y + 3.5}
                textAnchor="end"
                fill="#768295"
                fontSize="10"
              >
                {pct}%
              </text>
            </g>
          );
        })}

        <path d={areaPath} fill="url(#yesAreaGrad)" />
        {fairProbPct !== null && fairProbPct !== undefined && Number.isFinite(fairProbPct) && (() => {
          const clampedFair = Math.max(0, Math.min(100, fairProbPct));
          const fy = padT + ((100 - clampedFair) / 100) * innerH;
          return (
            <g>
              <line
                x1={padL}
                y1={fy}
                x2={width - padR}
                y2={fy}
                stroke="#1c56d6"
                strokeDasharray="4 3"
                strokeWidth="1.5"
              />
              <text
                x={width - padR - 4}
                y={fy > padT + 14 ? fy - 4 : fy + 11}
                textAnchor="end"
                fill="#1c56d6"
                fontSize="10"
                fontWeight="600"
              >
                {fairLabel} {clampedFair.toFixed(1)}%
              </text>
            </g>
          );
        })()}
        <path
          d={linePath}
          fill="none"
          stroke="#0e7c56"
          strokeWidth="2"
          strokeLinejoin="round"
          strokeLinecap="round"
        />

        {coords.map((c, idx) => {
          const isCurrent = hoveredIdx === idx || (hoveredIdx === null && idx === coords.length - 1);
          return (
            <g
              key={`${c.point.blockNumber.toString()}-${idx}`}
              onMouseEnter={() => setHoveredIdx(idx)}
              style={{ cursor: "pointer" }}
            >
              <circle cx={c.x} cy={c.y} r="10" fill="transparent" />
              <circle
                cx={c.x}
                cy={c.y}
                r={isCurrent ? 4 : 2.5}
                fill={isCurrent ? "#0e7c56" : "#ffffff"}
                stroke="#0e7c56"
                strokeWidth="2"
              />
            </g>
          );
        })}
      </svg>

      {activity.length > 0 && (
        <div className="tape-wrap">
          <div className="tape-title">Recent on-chain activity</div>
          <div className="tape-list tabular">
            {activity.slice(0, 6).map((item) => (
              <div key={`${item.txHash}-${item.logIndex}`} className="tape-row">
                <span className={`tape-badge tape-${item.tone}`}>{item.action}</span>
                <span className="tape-amount">{formatUsdg(item.usdgAmount)} USDG</span>
                <span className="tape-prob">Yes {item.yesPctAfter.toFixed(1)}%</span>
                <span className="tape-actor">{shortAddress(item.actor)}</span>
                {explorerBaseUrl ? (
                  <a
                    href={`${explorerBaseUrl}/tx/${item.txHash}`}
                    target="_blank"
                    rel="noreferrer"
                    className="tape-link"
                  >
                    Block #{item.blockNumber.toString()}
                  </a>
                ) : (
                  <span className="tape-actor">#{item.blockNumber.toString()}</span>
                )}
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
