import fs from "node:fs";
import path from "node:path";
import { encodeAbiParameters, getAddress, isAddress, isHex, type Address, type Hex } from "viem";

// Auto-load local .env without overriding already-set shell environment variables
const envPath = path.resolve(process.cwd(), ".env");
if (fs.existsSync(envPath) && typeof process.loadEnvFile === "function") {
  process.loadEnvFile(envPath);
}

const MORPHO_BLUE: Address = getAddress("0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb");
const USDC: Address = getAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48");

interface BuildInfo {
  solcVersion: string;
  solcLongVersion: string;
  input: {
    language: string;
    sources: Record<string, { content: string }>;
    settings: Record<string, unknown>;
  };
}

function requireAddress(envName: string): Address {
  const val = process.env[envName]?.trim();
  if (!val || !isAddress(val)) {
    throw new Error(`Missing or invalid Ethereum address in env ${envName}`);
  }
  return getAddress(val);
}

function parseMarketIds(raw: string | undefined): Hex[] {
  if (!raw || !raw.trim()) return [];
  const items = raw
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  for (const id of items) {
    if (!isHex(id) || id.length !== 66) {
      throw new Error(`Invalid bytes32 marketId: ${id}`);
    }
  }
  return items as Hex[];
}

function findRebalancerBuildInfo(): { file: string; buildInfo: BuildInfo; contractKey: string } {
  const buildInfoDir = path.resolve(process.cwd(), "artifacts/build-info");
  if (!fs.existsSync(buildInfoDir)) {
    throw new Error(
      "Missing artifacts/build-info. Run `npm run build` (or `npx hardhat build --build-profile production`) first.",
    );
  }
  const files = fs
    .readdirSync(buildInfoDir)
    .filter((f) => f.endsWith(".json") && !f.endsWith(".output.json"))
    .map((f) => ({
      file: path.join(buildInfoDir, f),
      mtime: fs.statSync(path.join(buildInfoDir, f)).mtimeMs,
    }))
    .sort((a, b) => b.mtime - a.mtime);

  for (const entry of files) {
    const parsed = JSON.parse(fs.readFileSync(entry.file, "utf8")) as BuildInfo;
    const contractKey = Object.keys(parsed.input?.sources ?? {}).find((k) =>
      k.endsWith("contracts/MorfaRebalancer.sol"),
    );
    if (contractKey) {
      return { file: entry.file, buildInfo: parsed, contractKey };
    }
  }
  throw new Error("Could not find MorfaRebalancer.sol in artifacts/build-info/*.json");
}

function encodeConstructorArguments(params: {
  adminAddress: Address;
  keeperAddress: Address;
  sentinelAddress: Address;
  feeRecipientAddress: Address;
  initialFeeBps: number;
  initialMarkets: Hex[];
}): string {
  const encoded = encodeAbiParameters(
    [
      { name: "morpho_", type: "address" },
      { name: "usdc_", type: "address" },
      { name: "admin_", type: "address" },
      { name: "keeper_", type: "address" },
      { name: "sentinel_", type: "address" },
      { name: "feeRecipient_", type: "address" },
      { name: "initialFeeBps_", type: "uint16" },
      { name: "initialMarkets_", type: "bytes32[]" },
    ],
    [
      MORPHO_BLUE,
      USDC,
      params.adminAddress,
      params.keeperAddress,
      params.sentinelAddress,
      params.feeRecipientAddress,
      params.initialFeeBps,
      params.initialMarkets,
    ],
  );
  // Etherscan expects constructorArguements WITHOUT leading 0x
  return encoded.slice(2);
}

async function main(): Promise<void> {
  const exportOnly = process.argv.includes("--export-only");
  const chainId = Number(process.env.CHAIN_ID ?? "1");

  const adminAddress = requireAddress("ADMIN_ADDRESS");
  const keeperAddress = requireAddress("KEEPER_ADDRESS");
  const sentinelAddress = requireAddress("SENTINEL_ADDRESS");
  const feeRecipientAddress = requireAddress("FEE_RECIPIENT_ADDRESS");
  const initialFeeBps = Number(process.env.INITIAL_FEE_BPS ?? "5");
  if (!Number.isInteger(initialFeeBps) || initialFeeBps < 0 || initialFeeBps > 100) {
    throw new Error(`Invalid INITIAL_FEE_BPS: ${initialFeeBps}`);
  }
  const initialMarkets = parseMarketIds(process.env.INITIAL_MARKET_IDS);

  const { file, buildInfo, contractKey } = findRebalancerBuildInfo();
  const compilerVersion = buildInfo.solcLongVersion.startsWith("v")
    ? buildInfo.solcLongVersion
    : `v${buildInfo.solcLongVersion}`;
  const contractName = `${contractKey}:MorfaRebalancer`;
  const constructorArgsNoPrefix = encodeConstructorArguments({
    adminAddress,
    keeperAddress,
    sentinelAddress,
    feeRecipientAddress,
    initialFeeBps,
    initialMarkets,
  });

  const optimizer = (buildInfo.input.settings as { optimizer?: { enabled?: boolean; runs?: number } })?.optimizer;
  console.log("=== MorfaRebalancer Verification Payload ===");
  console.log(`Build info:       ${path.basename(file)}`);
  console.log(`Compiler version: ${compilerVersion}`);
  console.log(`Optimizer:        enabled=${optimizer?.enabled ?? false}, runs=${optimizer?.runs ?? 0}`);
  console.log(`Contract name:    ${contractName}`);
  console.log(`Chain ID:         ${chainId}`);
  console.log(`Starter markets:  ${initialMarkets.length}`);
  console.log(`Constructor args: ${constructorArgsNoPrefix.slice(0, 64)}... (${constructorArgsNoPrefix.length / 2} bytes)`);

  if (exportOnly) {
    const outPath = path.resolve(process.cwd(), "artifacts/MorfaRebalancer.standard-json-input.json");
    fs.writeFileSync(outPath, JSON.stringify(buildInfo.input, null, 2));
    const argsOutPath = path.resolve(process.cwd(), "artifacts/MorfaRebalancer.constructor-args.txt");
    fs.writeFileSync(argsOutPath, constructorArgsNoPrefix + "\n");
    console.log(`\nExported Standard JSON Input -> ${outPath}`);
    console.log(`Exported ABI-encoded constructor args -> ${argsOutPath}`);
    return;
  }

  let contractAddress: Address;
  if (process.env.REBALANCER_ADDRESS?.trim()) {
    contractAddress = requireAddress("REBALANCER_ADDRESS");
  } else {
    const manifestPath = path.resolve(process.cwd(), "deployments/mainnet.json");
    if (!fs.existsSync(manifestPath)) {
      throw new Error("Missing REBALANCER_ADDRESS in env and no deployments/mainnet.json found");
    }
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8")) as { address?: string };
    if (!manifest.address || !isAddress(manifest.address)) {
      throw new Error(`Invalid address in ${manifestPath}`);
    }
    contractAddress = getAddress(manifest.address);
  }
  const apiKey = process.env.ETHERSCAN_API_KEY?.trim();
  if (!apiKey) {
    throw new Error(
      "ETHERSCAN_API_KEY is required for live Etherscan V2 submission (or pass --export-only to write Standard JSON Input).",
    );
  }

  const submitUrl = `https://api.etherscan.io/v2/api?chainid=${chainId}`;
  const form = new URLSearchParams({
    apikey: apiKey,
    module: "contract",
    action: "verifysourcecode",
    contractaddress: contractAddress,
    sourceCode: JSON.stringify(buildInfo.input),
    codeformat: "solidity-standard-json-input",
    contractname: contractName,
    compilerversion: compilerVersion,
    constructorArguements: constructorArgsNoPrefix,
  });

  console.log(`\nSubmitting verification for ${contractAddress} to Etherscan V2...`);
  const submitRes = await fetch(submitUrl, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: form.toString(),
  });
  const submitJson = (await submitRes.json()) as {
    status: string;
    message: string;
    result: string;
  };
  if (submitJson.status !== "1") {
    throw new Error(`Etherscan verification submit failed: ${submitJson.message} — ${submitJson.result}`);
  }

  const guid = submitJson.result;
  console.log(`Submitted! GUID = ${guid}. Polling verification status...`);

  for (let attempt = 1; attempt <= 12; attempt++) {
    await new Promise((r) => setTimeout(r, 5000));
    const checkUrl = `https://api.etherscan.io/v2/api?chainid=${chainId}&module=contract&action=checkverifystatus&guid=${encodeURIComponent(guid)}&apikey=${encodeURIComponent(apiKey)}`;
    const checkJson = (await (await fetch(checkUrl)).json()) as {
      status: string;
      message: string;
      result: string;
    };
    console.log(`  [${attempt}/12] ${checkJson.result}`);
    if (checkJson.status === "1" || checkJson.result.toLowerCase().includes("already verified")) {
      console.log(`\nVerified successfully: https://etherscan.io/address/${contractAddress}#code`);
      return;
    }
    if (!checkJson.result.toLowerCase().includes("pending")) {
      throw new Error(`Etherscan verification failed: ${checkJson.result}`);
    }
  }

  throw new Error(`Verification still pending after polling (GUID: ${guid}). Check Etherscan manually.`);
}

main().catch((err) => {
  console.error("Verification failed:", err instanceof Error ? err.message : err);
  process.exit(1);
});
