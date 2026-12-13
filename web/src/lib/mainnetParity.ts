import { createPublicClient, http, parseAbi, type Address } from "viem";
import { robinhoodMainnet, ROBINHOOD_MAINNET_USDG } from "./chains";
import { erc20Abi, stockTokenAbi } from "./abis";

export interface MainnetTokenParity {
  ticker: string;
  name: string;
  address: Address;
  uiMultiplier: bigint;
  hasDividendDrift: boolean;
}

export interface MainnetParitySnapshot {
  chainId: number;
  blockNumber: bigint;
  stylusVersion: number;
  usdgAddress: Address;
  usdgDecimals: number;
  tokens: MainnetTokenParity[];
}

export const ROBINHOOD_MAINNET_STOCK_TOKENS: Array<{
  ticker: string;
  name: string;
  address: Address;
}> = [
  {
    ticker: "NVDA",
    name: "NVIDIA",
    address: "0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC",
  },
  {
    ticker: "AAPL",
    name: "Apple",
    address: "0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9",
  },
  {
    ticker: "TSLA",
    name: "Tesla",
    address: "0x322F0929c4625eD5bAd873c95208D54E1c003b2d",
  },
  {
    ticker: "SPY",
    name: "SPDR S&P 500",
    address: "0x117cc2133c37B721F49dE2A7a74833232B3B4C0C",
  },
  {
    ticker: "MSFT",
    name: "Microsoft",
    address: "0xe93237C50D904957Cf27E7B1133b510C669c2e74",
  },
];

const ARB_WASM_ADDRESS = "0x0000000000000000000000000000000000000071" as Address;
const arbWasmVersionAbi = parseAbi(["function stylusVersion() view returns (uint16)"]);

export async function fetchMainnetParitySnapshot(): Promise<MainnetParitySnapshot> {
  const client = createPublicClient({
    chain: robinhoodMainnet,
    transport: http(robinhoodMainnet.rpcUrls.default.http[0]),
  });

  const [blockNumber, stylusVersion, usdgDecimals, multipliers] = await Promise.all([
    client.getBlockNumber(),
    client.readContract({
      address: ARB_WASM_ADDRESS,
      abi: arbWasmVersionAbi,
      functionName: "stylusVersion",
    }),
    client.readContract({
      address: ROBINHOOD_MAINNET_USDG,
      abi: erc20Abi,
      functionName: "decimals",
    }),
    Promise.all(
      ROBINHOOD_MAINNET_STOCK_TOKENS.map((t) =>
        client.readContract({
          address: t.address,
          abi: stockTokenAbi,
          functionName: "uiMultiplier",
        })
      )
    ),
  ]);

  const ONE = 10n ** 18n;
  return {
    chainId: robinhoodMainnet.id,
    blockNumber,
    stylusVersion: Number(stylusVersion),
    usdgAddress: ROBINHOOD_MAINNET_USDG,
    usdgDecimals: Number(usdgDecimals),
    tokens: ROBINHOOD_MAINNET_STOCK_TOKENS.map((t, idx) => ({
      ticker: t.ticker,
      name: t.name,
      address: t.address,
      uiMultiplier: multipliers[idx],
      hasDividendDrift: multipliers[idx] > ONE,
    })),
  };
}
