import type { Address } from "viem";
import type { NetworkKey } from "./chains";
import localManifest from "./deployments.local.json";
import testnetManifest from "./deployments.testnet.json";

export interface DeploymentConfig {
  chainId: number;
  deployedBlock: bigint;
  usdg: Address;
  resolver: Address;
  factory: Address;
  stylusPricer?: Address;
  analyticsLens?: Address;
  markets: Address[];
}

const ZERO = "0x0000000000000000000000000000000000000000" as Address;

const testnetExtra = testnetManifest as typeof testnetManifest & {
  stylusPricer?: string;
  analyticsLens?: string;
};

export const DEPLOYMENTS: Record<NetworkKey, DeploymentConfig> = {
  anvil: {
    chainId: localManifest.chainId,
    deployedBlock: 0n,
    usdg: localManifest.usdg as Address,
    resolver: localManifest.resolver as Address,
    factory: localManifest.factory as Address,
    markets: localManifest.markets as Address[],
  },
  robinhoodTestnet: {
    chainId: testnetManifest.chainId,
    deployedBlock: BigInt(testnetManifest.deployedBlock ?? 0),
    usdg: (process.env.NEXT_PUBLIC_RH_TESTNET_USDG as Address) || (testnetManifest.usdg as Address),
    resolver:
      (process.env.NEXT_PUBLIC_RH_TESTNET_RESOLVER as Address) ||
      (testnetManifest.resolver as Address),
    factory:
      (process.env.NEXT_PUBLIC_RH_TESTNET_FACTORY as Address) ||
      (testnetManifest.factory as Address),
    stylusPricer:
      (process.env.NEXT_PUBLIC_RH_TESTNET_STYLUS_PRICER as Address) ||
      (testnetExtra.stylusPricer as Address | undefined),
    analyticsLens:
      (process.env.NEXT_PUBLIC_RH_TESTNET_ANALYTICS_LENS as Address) ||
      (testnetExtra.analyticsLens as Address | undefined),
    markets: testnetManifest.markets as Address[],
  },
  robinhoodMainnet: {
    chainId: 4663,
    deployedBlock: 0n,
    usdg: "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168",
    resolver: (process.env.NEXT_PUBLIC_RH_MAINNET_RESOLVER as Address) || ZERO,
    factory: (process.env.NEXT_PUBLIC_RH_MAINNET_FACTORY as Address) || ZERO,
    markets: [],
  },
};
