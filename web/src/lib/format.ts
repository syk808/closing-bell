import { formatUnits, parseUnits } from "viem";

export function formatUsdg(raw: bigint, maxFraction = 2): string {
  const num = Number(formatUnits(raw, 6));
  if (!Number.isFinite(num)) return "0.00";
  const clampedMax = Math.max(0, Math.min(6, Math.floor(maxFraction)));
  return num.toLocaleString("en-US", {
    minimumFractionDigits: Math.min(2, clampedMax),
    maximumFractionDigits: clampedMax,
  });
}

export function formatPrice8(raw: bigint): string {
  const num = Number(formatUnits(raw, 8));
  if (!Number.isFinite(num)) return "$0.00";
  return (
    "$" +
    num.toLocaleString("en-US", {
      minimumFractionDigits: 2,
      maximumFractionDigits: 2,
    })
  );
}

export function formatMultiplier(raw: bigint): string {
  const num = Number(formatUnits(raw, 18));
  if (!Number.isFinite(num)) return "1.000x";
  return `${num.toFixed(4)}x`;
}

export function formatProbability(probE6: bigint): { yesPct: number; noPct: number; yesCents: string; noCents: string } {
  const yesPct = Number(probE6) / 10_000;
  const clampedYes = Math.max(0, Math.min(100, yesPct));
  const noPct = 100 - clampedYes;
  return {
    yesPct: clampedYes,
    noPct,
    yesCents: `${clampedYes.toFixed(1)}¢`,
    noCents: `${noPct.toFixed(1)}¢`,
  };
}

export function parseUsdgInput(value: string): bigint {
  const trimmed = value.trim();
  if (!trimmed || Number(trimmed) <= 0 || Number.isNaN(Number(trimmed))) return 0n;
  try {
    return parseUnits(trimmed, 6);
  } catch {
    return 0n;
  }
}

export function formatCountdown(targetSec: bigint, nowSec: number): string {
  const diff = Number(targetSec) - nowSec;
  if (diff <= 0) return "Closed";
  const days = Math.floor(diff / 86400);
  const hours = Math.floor((diff % 86400) / 3600);
  const mins = Math.floor((diff % 3600) / 60);
  if (days > 0) return `${days}d ${hours}h`;
  if (hours > 0) return `${hours}h ${mins}m`;
  return `${mins}m`;
}

export function shortAddress(addr: string): string {
  if (!addr || addr.length < 10) return addr;
  return `${addr.slice(0, 6)}...${addr.slice(-4)}`;
}

export function outcomeLabel(code: number): "Open" | "Yes" | "No" | "Invalid" {
  if (code === 1) return "Yes";
  if (code === 2) return "No";
  if (code === 3) return "Invalid";
  return "Open";
}
