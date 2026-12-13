# ClosingBell — Hackathon Submission Guide

**Event**: Arbitrum Open House São Paulo Online Buildathon (`2027-02-08` – `2027-03-01`)
**Live Demo (Robinhood Chain Testnet `46630`)**: https://syk808.github.io/closing-bell/
**Repository**: https://github.com/syk808/closing-bell

## One-Liner

24/7 USDG-collateralized U.S. equity event prediction markets on Robinhood Chain with Chainlink V3 `uiMultiplier()` settlement.

## Why ClosingBell on Robinhood Chain?

1. **Native Paxos USDG Integration (6 decimals)**: 100% 1:1 complete-set backing (`1 USDG ⇄ 1 YES + 1 NO`) using ERC-1155 outcome shares. Mainnet deployment requires only switching the factory collateral address to live Paxos USDG (`0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168`) on Chain ID `4663`.
2. **Solving Robinhood's `uiMultiplier()` Oracle Edge Case**: Chainlink equity feeds on Robinhood Chain report Total Return Value (`Spot Price × uiMultiplier()`). `ChainlinkEquityResolver` reads `IRobinhoodStockToken.uiMultiplier()` on-chain, normalizes back to pure spot price before comparing against the strike, and enforces a strict timely-settlement window (`block.timestamp <= updatedAt + maxStaleness`) to prevent dividend/split flips.
3. **Permissionless First-Round Proof Settlement**: Anyone can resolve an expired market by passing the first valid Chainlink `roundId` at or after `resolveTime` together with `prevRoundId` proving no earlier non-empty round existed—handling skipped rounds, cross-phase aggregator upgrades, proof-backed `Invalid` refunds, and a 7-day emergency escape hatch.
4. **Zero-Backend Live Desk**: The Next.js frontend reads markets, swaps, probability curves, oracle-to-strike spreads, and Blockscout trade links directly from Robinhood Chain Testnet RPC with automatic `wallet_switchEthereumChain` / `wallet_addEthereumChain` onboarding.

## Verified Contracts (Robinhood Chain Testnet `46630`)

| Component | Address | Explorer |
| --- | --- | --- |
| `MarketFactory` (EIP-1167 Clones) | `0x84655dbd62532dB1cd6907eBa88Eec802863c970` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x84655dbd62532dB1cd6907eBa88Eec802863c970) |
| `ChainlinkEquityResolver` | `0x138d1efF19dD36496c00531291b1D111449ADA3d` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x138d1efF19dD36496c00531291b1D111449ADA3d) |
| `PredictionMarket` (Impl) | `0x5B008DDbd06992D2c33D567837168D3753cd2eA1` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x5B008DDbd06992D2c33D567837168D3753cd2eA1) |
| `TestnetUSDG` (6-dec + faucet) | `0xf60c1725c854cb5C7a113BB63801631a715e42bA` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xf60c1725c854cb5C7a113BB63801631a715e42bA) |
| `NVDA >= $145.00` Market | `0xf79Cbd209B71d0BE18074Dc332124BD81022320c` | [Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xf79Cbd209B71d0BE18074Dc332124BD81022320c) |
| `AAPL >= $235.00` (`1.0120x` multiplier) | `0x41190D643cd594cB068ef5374e666d37982290EB` | [Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x41190D643cd594cB068ef5374e666d37982290EB) |
| `TSLA < $380.00` Market | `0xCc1Fabb0935E2e3F1A8BE5e1e360B4f28b4e6215` | [Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xCc1Fabb0935E2e3F1A8BE5e1e360B4f28b4e6215) |

## Judge 2-Minute Walkthrough

1. **0:00 – 0:20** — Open https://syk808.github.io/closing-bell/ and inspect the live Robinhood Testnet (`46630`) equity markets (`NVDA >= $145`, `AAPL >= $235`, `TSLA < $380`).
2. **0:20 – 0:50** — Click `NVDA >= $145` to view the on-chain probability curve reconstructed from swap logs, live oracle-vs-strike spread, and clickable Blockscout trade tape.
3. **0:50 – 1:15** — Switch to `AAPL >= $235` to highlight the `1.0120x uiMultiplier()` badge showing Total Return Value normalization back to pure spot price.
4. **1:15 – 1:42** — Click **Connect Wallet** (auto-switches/adds Chain `46630`), click **Claim 1,000 TestnetUSDG**, buy YES/NO shares with slippage guard, and see the curve & trade tape update live.
5. **1:42 – 2:00** — Review verified Blockscout contracts, 25/25 Foundry unit/fuzz/invariant tests (`8,192` randomized calls, `0` reverts), and green GitHub Actions CI.
