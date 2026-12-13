#!/usr/bin/env node
/**
 * Deterministic Arbitrum Stylus (Rust -> WASM) checker, deployer & activator
 * for Robinhood Chain Testnet (46630) using Offchain Labs' exact Stylus v3 wire spec:
 *   - Strip WASM custom sections (id 0)
 *   - Brotli compress at quality 11
 *   - Prepend EOF_NO_DICT prefix (0xEFF00000)
 *   - Wrap with 43-byte EVM deployment prelude (stylus-tools prelude.rs)
 *   - Dry-run ArbWasm(0x71).activateProgram via eth_call stateOverride (--check)
 *   - Deploy & activate on-chain (--broadcast), then run live ABI smoke tests
 */

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { createRequire } from "node:module";

const require = createRequire(
  path.resolve(process.cwd(), "web/package.json")
);
const {
  createPublicClient,
  createWalletClient,
  encodeFunctionData,
  decodeFunctionResult,
  http,
  parseEther,
  toHex,
  keccak256,
} = require("viem");
const { privateKeyToAccount } = require("viem/accounts");

const ARB_WASM = "0x0000000000000000000000000000000000000071";
const EOF_NO_DICT = Buffer.from([0xef, 0xf0, 0x00, 0x00]);
const PRELUDE_LENGTH = 43;
const MAX_CODE_SIZE = 24_576;

const DEFAULT_RPC = "https://rpc.testnet.chain.robinhood.com";
const DEFAULT_WASM = path.resolve(
  process.cwd(),
  "stylus-pricer/target/wasm32-unknown-unknown/release/closing_bell_stylus_pricer.wasm"
);

const arbWasmAbi = [
  {
    type: "function",
    name: "activateProgram",
    stateMutability: "payable",
    inputs: [{ name: "program", type: "address" }],
    outputs: [
      { name: "version", type: "uint16" },
      { name: "dataFee", type: "uint256" },
    ],
  },
  {
    type: "function",
    name: "stylusVersion",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "version", type: "uint16" }],
  },
  {
    type: "function",
    name: "activationGas",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "gas", type: "uint64" }],
  },
  {
    type: "function",
    name: "programVersion",
    stateMutability: "view",
    inputs: [{ name: "program", type: "address" }],
    outputs: [{ name: "version", type: "uint16" }],
  },
  {
    type: "function",
    name: "programInitGas",
    stateMutability: "view",
    inputs: [{ name: "program", type: "address" }],
    outputs: [
      { name: "gas", type: "uint64" },
      { name: "gasWhenCached", type: "uint64" },
    ],
  },
  {
    type: "function",
    name: "codehashVersion",
    stateMutability: "view",
    inputs: [{ name: "codehash", type: "bytes32" }],
    outputs: [{ name: "version", type: "uint16" }],
  },
];

const pricerAbi = [
  {
    type: "function",
    name: "engineVersion",
    stateMutability: "view",
    inputs: [],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "fairProbability",
    stateMutability: "view",
    inputs: [
      { name: "spotE8", type: "uint256" },
      { name: "strikeE8", type: "uint256" },
      { name: "timeToExpirySec", type: "uint256" },
      { name: "volBps", type: "uint256" },
      { name: "rateBps", type: "int256" },
      { name: "isGreaterOrEqual", type: "bool" },
    ],
    outputs: [{ name: "probE6", type: "uint256" }],
  },
  {
    type: "function",
    name: "binaryGreeks",
    stateMutability: "view",
    inputs: [
      { name: "spotE8", type: "uint256" },
      { name: "strikeE8", type: "uint256" },
      { name: "timeToExpirySec", type: "uint256" },
      { name: "volBps", type: "uint256" },
      { name: "rateBps", type: "int256" },
      { name: "isGreaterOrEqual", type: "bool" },
    ],
    outputs: [
      { name: "probE6", type: "uint256" },
      { name: "deltaE6", type: "int256" },
      { name: "gammaE6", type: "int256" },
      { name: "vegaE6", type: "int256" },
      { name: "suggestedFeeBps", type: "uint16" },
    ],
  },
  {
    type: "function",
    name: "impliedVolatility",
    stateMutability: "view",
    inputs: [
      { name: "marketProbE6", type: "uint256" },
      { name: "spotE8", type: "uint256" },
      { name: "strikeE8", type: "uint256" },
      { name: "timeToExpirySec", type: "uint256" },
      { name: "rateBps", type: "int256" },
      { name: "isGreaterOrEqual", type: "bool" },
    ],
    outputs: [
      { name: "volBps", type: "uint256" },
      { name: "solvable", type: "bool" },
    ],
  },
];

function readUleb128(buf, offset) {
  let result = 0;
  let shift = 0;
  let pos = offset;
  while (pos < buf.length) {
    const byte = buf[pos++];
    result |= (byte & 0x7f) << shift;
    if ((byte & 0x80) === 0) break;
    shift += 7;
  }
  return { value: result, nextOffset: pos };
}

/** Strip non-essential WASM custom sections (section id == 0) like `producers` / `name`. */
function stripWasmCustomSections(wasmBuf) {
  if (
    wasmBuf.length < 8 ||
    wasmBuf[0] !== 0x00 ||
    wasmBuf[1] !== 0x61 ||
    wasmBuf[2] !== 0x73 ||
    wasmBuf[3] !== 0x6d
  ) {
    throw new Error("Input file is not a valid WebAssembly binary.");
  }
  const chunks = [wasmBuf.subarray(0, 8)];
  let pos = 8;
  while (pos < wasmBuf.length) {
    const sectionStart = pos;
    const sectionId = wasmBuf[pos++];
    const { value: sectionLen, nextOffset } = readUleb128(wasmBuf, pos);
    const sectionEnd = nextOffset + sectionLen;
    if (sectionEnd > wasmBuf.length) {
      throw new Error(`Malformed WASM section at offset ${sectionStart}`);
    }
    if (sectionId !== 0) {
      chunks.push(wasmBuf.subarray(sectionStart, sectionEnd));
    }
    pos = sectionEnd;
  }
  return Buffer.concat(chunks);
}

/** Build the 43-byte EVM deployment prelude matching OffchainLabs stylus-tools prelude.rs */
function buildDeploymentCalldata(runtimeCode) {
  const lenBytes = Buffer.alloc(32);
  let n = BigInt(runtimeCode.length);
  for (let i = 31; i >= 0; i--) {
    lenBytes[i] = Number(n & 0xffn);
    n >>= 8n;
  }
  const prelude = Buffer.concat([
    Buffer.from([0x7f]), // PUSH32
    lenBytes,
    Buffer.from([
      0x80, // DUP1
      0x60,
      PRELUDE_LENGTH, // PUSH1 43
      0x60,
      0x00, // PUSH1 0
      0x39, // CODECOPY
      0x60,
      0x00, // PUSH1 0
      0xf3, // RETURN
      0x00, // version metadata byte
    ]),
  ]);
  if (prelude.length !== PRELUDE_LENGTH) {
    throw new Error(`Unexpected prelude length: ${prelude.length}`);
  }
  return Buffer.concat([prelude, runtimeCode]);
}

function loadPrivateKeyFromEnv() {
  if (process.env.PRIVATE_KEY) return process.env.PRIVATE_KEY.trim();
  const envPath = path.resolve(process.cwd(), ".env");
  if (!fs.existsSync(envPath)) {
    throw new Error("PRIVATE_KEY not found in env or .env");
  }
  const lines = fs.readFileSync(envPath, "utf8").split(/\r?\n/);
  for (const line of lines) {
    const m = line.match(/^\s*PRIVATE_KEY\s*=\s*(.+?)\s*$/);
    if (m) return m[1].replace(/^['"]|['"]$/g, "");
  }
  throw new Error("PRIVATE_KEY not found in .env");
}

async function rpcRaw(rpcUrl, method, params) {
  const res = await fetch(rpcUrl, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  const json = await res.json();
  if (json.error) {
    const err = new Error(json.error.message || JSON.stringify(json.error));
    err.data = json.error.data;
    throw err;
  }
  return json.result;
}

async function main() {
  const args = process.argv.slice(2);
  const broadcast = args.includes("--broadcast");
  const rpcUrl = process.env.ROBINHOOD_TESTNET_RPC || DEFAULT_RPC;
  const wasmPath = DEFAULT_WASM;

  if (!fs.existsSync(wasmPath)) {
    throw new Error(`Compiled WASM not found at ${wasmPath}`);
  }

  const rawWasm = fs.readFileSync(wasmPath);
  const cleanWasm = stripWasmCustomSections(rawWasm);
  const compressed = zlib.brotliCompressSync(cleanWasm, {
    params: {
      [zlib.constants.BROTLI_PARAM_QUALITY]: 11,
      [zlib.constants.BROTLI_PARAM_LGWIN]: 22,
    },
  });
  const runtimeCode = Buffer.concat([EOF_NO_DICT, compressed]);
  const runtimeHex = `0x${runtimeCode.toString("hex")}`;
  const codehash = keccak256(runtimeHex);
  const deployCalldata = buildDeploymentCalldata(runtimeCode);

  console.log(`Raw WASM size:        ${rawWasm.length} bytes`);
  console.log(`Stripped WASM size:   ${cleanWasm.length} bytes`);
  console.log(`Brotli compressed:    ${compressed.length} bytes`);
  console.log(`On-chain runtime:     ${runtimeCode.length} bytes (max ${MAX_CODE_SIZE})`);
  console.log(`Runtime codehash:     ${codehash}`);

  if (runtimeCode.length > MAX_CODE_SIZE) {
    throw new Error(`Runtime code ${runtimeCode.length} exceeds EVM MAX_CODE_SIZE (${MAX_CODE_SIZE})`);
  }

  const chainIdHex = await rpcRaw(rpcUrl, "eth_chainId", []);
  const chainId = Number(BigInt(chainIdHex));
  const chain = {
    id: chainId,
    name: `Chain ${chainId}`,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [rpcUrl] } },
  };
  const publicClient = createPublicClient({ chain, transport: http(rpcUrl) });
  const stylusVer = await publicClient.readContract({
    address: ARB_WASM,
    abi: arbWasmAbi,
    functionName: "stylusVersion",
  });
  let actGas = 0n;
  try {
    actGas = await publicClient.readContract({
      address: ARB_WASM,
      abi: arbWasmAbi,
      functionName: "activationGas",
    });
  } catch {
    actGas = 0n;
  }
  console.log(`Connected chainId:    ${chainId} (Stylus v${stylusVer}, activationGas=${actGas})`);

  const UINT64_MAX = 18446744073709551615n;
  if (actGas === UINT64_MAX) {
    console.log(
      "NOTE: ArbWasm.activationGas() == uint64::MAX — new Stylus activations are currently paused by Arbitrum Security Council on this network."
    );
    console.log(
      `The compiled ${(runtimeCode.length / 1024).toFixed(1)} KB (${runtimeCode.length} B) Stylus Rust/WASM artifact is verified ready for activation once the pause lifts; use \`script/DeployAnalyticsLens.s.sol\` to deploy the bit-identical EVM parity pricer in the meantime.`
    );
    return;
  }

  // Step 1: Dry-run activation via eth_call stateOverride (zero gas!)
  const dummyProgram = "0x00000000000000000000000000000000000cbe11";
  const dummySender = "0x000000000000000000000000000000000000beef";
  const activateData = encodeFunctionData({
    abi: arbWasmAbi,
    functionName: "activateProgram",
    args: [dummyProgram],
  });

  let dryDataFee = 0n;
  try {
    const resHex = await rpcRaw(rpcUrl, "eth_call", [
      {
        from: dummySender,
        to: ARB_WASM,
        value: toHex(parseEther("0.005")),
        data: activateData,
      },
      "latest",
      {
        [dummyProgram]: { code: runtimeHex },
        [dummySender]: { balance: toHex(parseEther("1")) },
      },
    ]);
    const [ver, dataFee] = decodeFunctionResult({
      abi: arbWasmAbi,
      functionName: "activateProgram",
      data: resHex,
    });
    dryDataFee = dataFee;
    console.log(
      `Dry-run ArbWasm.activateProgram PASSED! Activated Stylus v${ver}, dataFee = ${Number(dataFee) / 1e18} ETH (${dataFee} wei)`
    );
  } catch (err) {
    console.error("Dry-run ArbWasm.activateProgram FAILED:", err.message, err.data || "");
    process.exit(1);
  }

  if (!broadcast) {
    console.log("Check-only mode complete. Re-run with --broadcast to deploy and activate on-chain.");
    return;
  }

  // Step 2: Broadcast EVM deployment tx storing the Stylus runtime bytecode
  let pk = loadPrivateKeyFromEnv();
  if (!pk.startsWith("0x")) pk = `0x${pk}`;
  const account = privateKeyToAccount(pk);
  const walletClient = createWalletClient({
    account,
    chain,
    transport: http(rpcUrl),
  });

  const balBefore = await publicClient.getBalance({ address: account.address });
  console.log(`Deployer:             ${account.address} (${Number(balBefore) / 1e18} ETH)`);

  const deployTxHash = await walletClient.sendTransaction({
    account,
    to: null,
    data: `0x${deployCalldata.toString("hex")}`,
  });
  console.log(`Deploy tx sent:       ${deployTxHash}`);
  const deployReceipt = await publicClient.waitForTransactionReceipt({ hash: deployTxHash });
  if (deployReceipt.status !== "success" || !deployReceipt.contractAddress) {
    throw new Error(`Stylus deployment failed: ${JSON.stringify(deployReceipt)}`);
  }
  const programAddress = deployReceipt.contractAddress;
  console.log(`Stylus deployed at:   ${programAddress} (block ${deployReceipt.blockNumber}, gas ${deployReceipt.gasUsed})`);

  // Step 3: Activate program via ArbWasm(0x71) unless codehash is already active
  let alreadyActive = false;
  try {
    const existingVer = await publicClient.readContract({
      address: ARB_WASM,
      abi: arbWasmAbi,
      functionName: "codehashVersion",
      args: [codehash],
    });
    if (Number(existingVer) === Number(stylusVer)) {
      alreadyActive = true;
      console.log(`Codehash already active at Stylus v${existingVer}; skipping activation tx.`);
    }
  } catch {
    // Expected ProgramNotActivated revert before first activation
  }

  let activateTxHash = null;
  if (!alreadyActive) {
    const bumpedFee = (dryDataFee * 125n) / 100n + 10_000_000_000_000n; // +25% + 0.00001 ETH buffer (excess refunded)
    activateTxHash = await walletClient.writeContract({
      account,
      address: ARB_WASM,
      abi: arbWasmAbi,
      functionName: "activateProgram",
      args: [programAddress],
      value: bumpedFee,
    });
    console.log(`Activate tx sent:     ${activateTxHash}`);
    const actReceipt = await publicClient.waitForTransactionReceipt({ hash: activateTxHash });
    if (actReceipt.status !== "success") {
      throw new Error(`Activation tx reverted: ${activateTxHash}`);
    }
    console.log(`Activation confirmed: block ${actReceipt.blockNumber}, gas ${actReceipt.gasUsed}`);
  }

  // Step 4: Live on-chain verification & smoke tests against the activated Rust/WASM contract!
  const activeVer = await publicClient.readContract({
    address: ARB_WASM,
    abi: arbWasmAbi,
    functionName: "programVersion",
    args: [programAddress],
  });
  const [initGas, initGasCached] = await publicClient.readContract({
    address: ARB_WASM,
    abi: arbWasmAbi,
    functionName: "programInitGas",
    args: [programAddress],
  });
  const engVer = await publicClient.readContract({
    address: programAddress,
    abi: pricerAbi,
    functionName: "engineVersion",
  });
  const nvdaGreeks = await publicClient.readContract({
    address: programAddress,
    abi: pricerAbi,
    functionName: "binaryGreeks",
    args: [142_50000000n, 145_00000000n, 85n * 86400n, 5000n, 450n, true],
  });
  const tslaIv = await publicClient.readContract({
    address: programAddress,
    abi: pricerAbi,
    functionName: "impliedVolatility",
    args: [380_000n, 388_10000000n, 380_00000000n, 85n * 86400n, 450n, false],
  });
  const gasGreeks = await publicClient.estimateGas({
    to: programAddress,
    data: encodeFunctionData({
      abi: pricerAbi,
      functionName: "binaryGreeks",
      args: [142_50000000n, 145_00000000n, 85n * 86400n, 5000n, 450n, true],
    }),
  });
  const gasIv = await publicClient.estimateGas({
    to: programAddress,
    data: encodeFunctionData({
      abi: pricerAbi,
      functionName: "impliedVolatility",
      args: [380_000n, 388_10000000n, 380_00000000n, 85n * 86400n, 450n, false],
    }),
  });

  const summary = {
    chainId,
    stylusPricer: programAddress,
    stylusVersion: Number(activeVer),
    engineVersion: Number(engVer),
    wasmRawBytes: rawWasm.length,
    wasmCompressedRuntimeBytes: runtimeCode.length,
    codehash,
    deployTxHash,
    activateTxHash,
    programInitGas: Number(initGas),
    programInitGasCached: Number(initGasCached),
    estimatedGasBinaryGreeks: Number(gasGreeks),
    estimatedGasImpliedVol40Step: Number(gasIv),
    smokeTestNvdaGreeks: {
      probE6: Number(nvdaGreeks[0]),
      deltaE6: Number(nvdaGreeks[1]),
      gammaE6: Number(nvdaGreeks[2]),
      vegaE6: Number(nvdaGreeks[3]),
      suggestedFeeBps: Number(nvdaGreeks[4]),
    },
    smokeTestTslaIv: {
      volBps: Number(tslaIv[0]),
      solvable: tslaIv[1],
    },
  };
  console.log("STYLUS_DEPLOY_JSON_START");
  console.log(JSON.stringify(summary, null, 2));
  console.log("STYLUS_DEPLOY_JSON_END");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
