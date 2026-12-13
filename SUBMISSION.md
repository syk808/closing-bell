# ClosingBell — Hackathon Submission Guide

**Event**: Arbitrum Open House São Paulo Online Buildathon (`2027-02-08` – `2027-02-28` São Paulo / `2027-03-01 02:59 UTC`)
**Live Demo (Robinhood Chain Testnet `46630`)**: https://syk808.github.io/closing-bell/
**Repository**: https://github.com/syk808/closing-bell

## One-Liner

24/7 USDG-collateralized U.S. equity event prediction markets on Robinhood Chain with Chainlink V3 `uiMultiplier()` settlement and an on-chain deterministic Black-Scholes / IV quant engine built for Arbitrum Stylus + EVM parity.

## Why ClosingBell on Robinhood Chain?

1. **Native Paxos USDG Integration (6 decimals) + Live Mainnet Fork Proof**: 100% 1:1 complete-set backing (`1 USDG ⇄ 1 YES + 1 NO`) using ERC-1155 outcome shares. Verified end-to-end via Foundry fork test against live Robinhood Chain Mainnet (`4663`) Paxos USDG (`0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168`) and production ERC-8056 NVDA/AAPL/TSLA stock tokens.
2. **Solving Robinhood's `uiMultiplier()` Oracle Edge Case**: Chainlink equity feeds on Robinhood Chain report Total Return Value (`Spot Price × uiMultiplier()`). `ChainlinkEquityResolver` reads `IRobinhoodStockToken.uiMultiplier()` on-chain, normalizes back to pure spot price before comparing against the strike, and enforces a strict timely-settlement window (`block.timestamp <= updatedAt + maxStaleness`) to prevent dividend/split flips.
3. **Arbitrum Stylus Rust/WASM Quant Engine + Live EVM Parity**: Built a zero-float, deterministic fixed-point (`1e12`) Black-Scholes digital option pricer, binary Greeks calculator, pin-risk dynamic LP fee advisor, and two-branch 40-step bisection IV solver in `stylus-sdk 0.10.10` (`13.2 KB` / `13,218 B` Brotli+EOF runtime, single-chunk Stylus v3 compliant). Because Arbitrum Security Council temporarily paused new Stylus activations via `ArbWasm.activationGas() == uint64::MAX`, ClosingBell ships a bit-identical Solidity EVM parity contract (`BlackScholesQuantPricer`) live on `46630` behind the exact same `IClosingBellStylusPricer` ABI—allowing instant zero-downtime hot-swap to Stylus WASM the moment activations reopen.
4. **Zero-Backend Live Desk 3.0**: Reads Testnet (`46630`) markets, FPMM probability history, live on-chain Black-Scholes fair-value overlay, interactive IV slider, Blockscout trade tape, AND live read-only Robinhood Chain Mainnet (`4663`) `uiMultiplier()` parity checks directly from RPC.

## Verified Contracts (Robinhood Chain Testnet `46630`)

| Component | Address | Explorer |
| --- | --- | --- |
| `MarketFactory` (EIP-1167 Clones) | `0x84655dbd62532dB1cd6907eBa88Eec802863c970` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x84655dbd62532dB1cd6907eBa88Eec802863c970) |
| `ChainlinkEquityResolver` | `0x138d1efF19dD36496c00531291b1D111449ADA3d` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x138d1efF19dD36496c00531291b1D111449ADA3d) |
| `PredictionMarket` (Impl) | `0x5B008DDbd06992D2c33D567837168D3753cd2eA1` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x5B008DDbd06992D2c33D567837168D3753cd2eA1) |
| `TestnetUSDG` (6-dec + faucet) | `0xf60c1725c854cb5C7a113BB63801631a715e42bA` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xf60c1725c854cb5C7a113BB63801631a715e42bA) |
| `BlackScholesQuantPricer` (Stylus ABI) | `0xd5cfAF849F1d647f822694F9218d37Af24d7e182` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xd5cfAF849F1d647f822694F9218d37Af24d7e182) |
| `ClosingBellAnalyticsLens` | `0x0783957dd21472e4d2D058AA960e5cc020F59000` | [Verified on Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x0783957dd21472e4d2D058AA960e5cc020F59000) |
| `NVDA >= $145.00` Market | `0xf79Cbd209B71d0BE18074Dc332124BD81022320c` | [Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xf79Cbd209B71d0BE18074Dc332124BD81022320c) |
| `AAPL >= $235.00` (`1.0120x` multiplier) | `0x41190D643cd594cB068ef5374e666d37982290EB` | [Blockscout](https://explorer.testnet.chain.robinhood.com/address/0x41190D643cd594cB068ef5374e666d37982290EB) |
| `TSLA < $380.00` Market | `0xCc1Fabb0935E2e3F1A8BE5e1e360B4f28b4e6215` | [Blockscout](https://explorer.testnet.chain.robinhood.com/address/0xCc1Fabb0935E2e3F1A8BE5e1e360B4f28b4e6215) |

## Judge 2-Minute Walkthrough

1. **0:00 – 0:20** — Open https://syk808.github.io/closing-bell/ and inspect the live Robinhood Testnet (`46630`) equity markets (`NVDA >= $145`, `AAPL >= $235`, `TSLA < $380`).
2. **0:20 – 0:50** — Inspect `TSLA < $380`: show the on-chain probability curve with the blue dashed **Black-Scholes Fair Value** overlay, live **40-step on-chain Implied Volatility (`27.1%`)**, binary Greeks, and interactive IV slider executing real on-chain `eth_call`s.
3. **0:50 – 1:15** — Switch to `AAPL >= $235` to highlight the `1.0120x uiMultiplier()` normalization badge, then scroll to the **Robinhood Chain Mainnet (`4663`) Live Parity Check** showing real production `uiMultiplier()` dividend drift (`NVDA 1.0019x`, `AAPL 1.0011x`, `SPY 1.0017x`) and 6-decimal Paxos USDG read directly from Mainnet.
4. **1:15 – 1:42** — Click **Connect Wallet** (auto-switches/adds Chain `46630`), click **Get 1,000 test USDG**, buy YES/NO shares with 1% slippage guard, and see the curve, mispricing edge, and Blockscout trade tape update live.
5. **1:42 – 2:00** — Show `6/6` Blockscout-verified contracts, `44` Foundry checks (`36` unit/fuzz + `6` invariants across `8,192` randomized calls w/ `0` reverts + `2` opt-in live Mainnet fork tests), and `7/7` zero-float Arbitrum Stylus Rust/WASM unit tests + `13.2 KB` compiled WASM artifact in green GitHub Actions CI.

## Buildathon Window Compliance Note (`2027-02-08` – `2027-02-28`)

ClosingBell discloses this pre-buildathon protocol baseline transparently and reserves dedicated buildathon-window commits (Feb 8 – Feb 28, 2027) for live Stylus WASM activation (once `ArbWasm` unpauses), dynamic pin-risk LP fee hooks, and multi-strike Friday closing-bell batches.
