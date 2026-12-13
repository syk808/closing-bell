# ClosingBell — USDG Equity Event Prediction Markets on Robinhood Chain

ClosingBell is a trustless, USDG-collateralized binary prediction market protocol built for **Robinhood Chain** (Arbitrum Orbit L2, Chain ID `4663` mainnet / `46630` testnet) and **Paxos Global Dollar (USDG)**.

It lets users trade 24/7 on tokenized U.S. equity events (Friday closing prices, earnings-day moves, after-hours/weekend gaps) with automatic liquidity via a Fixed-Product Market Maker (FPMM) and permissionless Chainlink V3 settlement that accounts for Robinhood Stock Token `uiMultiplier()` total-return drift.

## Architecture

- **`MarketFactory.sol`** — EIP-1167 minimal-proxy (`Clones`) factory with curated Chainlink feed + Robinhood stock-token allowlisting, mandatory atomic initial liquidity (`> MINIMUM_LIQUIDITY`), and minimum close-to-resolve & staleness-to-grace buffers.
- **`PredictionMarket.sol`** — ERC-1155 (`YES_ID = 1`, `NO_ID = 2`) binary market backed 1:1 by Paxos USDG (6 decimals):
  - 1:1 complete-set `mintCompleteSet` / `mergeCompleteSet` (atomic `_mintBatch` / `_burnBatch`)
  - Constant-product FPMM `buy` / `sell` with ceil-rounded pool reserves (`k` monotonic), slippage guards, and MasterChef-style LP swap-fee accrual (`claimLpFees` + auto-claim on exit)
  - Slippage-protected `addLiquidity` / `removeLiquidity` (both pre- and post-resolution) with `MINIMUM_LIQUIDITY` locked at `0xdEaD`
  - Full `ReentrancyGuard` (including `resolve()`), CEI event ordering, and zero-dust-destruction `Outcome.Invalid` redemption
- **`ChainlinkEquityResolver.sol`** — Trustless Chainlink V3 settlement engine:
  - Proves on-chain via `prevRoundId` that `roundId` is the **first** non-empty Chainlink update at or after `resolveTime` within `maxStaleness` (handling skipped/reverting intermediate rounds and cross-phase aggregator upgrades)
  - Optional Robinhood `IRobinhoodStockToken.uiMultiplier()` normalization with a strict timely-settlement window (`block.timestamp <= updatedAt + maxStaleness`) to prevent dividend/split flips
  - Proof-backed `resolveInvalidWithProof` (prevents losers from hijacking markets with valid rounds) plus a 7-day `resolveInvalidEmergency` escape hatch if a feed permanently reverts

## Network Parameters

| Network | Chain ID | RPC URL | USDG (6 decimals) |
| --- | --- | --- | --- |
| Robinhood Chain Mainnet | `4663` | `https://rpc.mainnet.chain.robinhood.com` | `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |
| Robinhood Chain Testnet | `46630` | `https://rpc.testnet.chain.robinhood.com` | `TestnetUSDG` (6-decimal faucet) |

## Quickstart (Foundry + Web Desk)

```bash
# 1. Build and run all unit, fuzz, and stateful invariant tests
forge build --sizes
forge test -vv

# 2. Local full-stack demo (Anvil + 3 equity markets + Next.js web desk)
anvil --host 127.0.0.1 --port 8545 --chain-id 31337
forge script script/DeployLocalDemo.s.sol:DeployLocalDemo --rpc-url http://127.0.0.1:8545 --broadcast
cd web && npm install && npm run dev
```

## Security Verification

- **Unit & Fuzz Suite**: `test/PredictionMarket.t.sol` & `test/ChainlinkEquityResolver.t.sol` (512 fuzz runs per property)
- **Stateful Invariant Suite** (`fail_on_revert = true`, 128 runs × 64 steps = 8,192 randomized calls across 4 actors):
  - `invariant_CollateralAndFeeSolvency`
  - `invariant_ShareBackingExact`
  - `invariant_ReservesAndSupplyNonZero`
  - `invariant_SwapKMonotonic`
  - `invariant_LpSupplySumExact`
  - `invariant_PendingLpFeesNeverExceedBalance`
