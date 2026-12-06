import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import hre, { network } from "hardhat";
import {
  encodeDeployData,
  formatEther,
  formatGwei,
  getAddress,
  isAddress,
  isHex,
  type Address,
  type Hex,
} from "viem";

const MORPHO_BLUE: Address = getAddress(
  "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb",
);
const USDC: Address = getAddress(
  "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
);

const MORPHO_PARAMS_ABI = [
  {
    type: "function",
    name: "idToMarketParams",
    stateMutability: "view",
    inputs: [{ name: "id", type: "bytes32" }],
    outputs: [
      { name: "loanToken", type: "address" },
      { name: "collateralToken", type: "address" },
      { name: "oracle", type: "address" },
      { name: "irm", type: "address" },
      { name: "lltv", type: "uint256" },
    ],
  },
  {
    type: "function",
    name: "market",
    stateMutability: "view",
    inputs: [{ name: "id", type: "bytes32" }],
    outputs: [
      { name: "totalSupplyAssets", type: "uint128" },
      { name: "totalSupplyShares", type: "uint128" },
      { name: "totalBorrowAssets", type: "uint128" },
      { name: "totalBorrowShares", type: "uint128" },
      { name: "lastUpdate", type: "uint128" },
      { name: "fee", type: "uint128" },
    ],
  },
] as const;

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
  const seen = new Set<string>();
  for (const id of items) {
    if (!isHex(id) || id.length !== 66) {
      throw new Error(`Invalid bytes32 marketId: ${id}`);
    }
    const lower = id.toLowerCase();
    if (seen.has(lower)) {
      throw new Error(`Duplicate marketId in INITIAL_MARKET_IDS: ${id}`);
    }
    seen.add(lower);
  }
  return items as Hex[];
}

async function main(): Promise<void> {
  const dryRun = process.env.DRY_RUN === "true";
  const adminAddress = requireAddress("ADMIN_ADDRESS");
  const keeperAddress = requireAddress("KEEPER_ADDRESS");
  const sentinelAddress = requireAddress("SENTINEL_ADDRESS");
  const feeRecipientAddress = requireAddress("FEE_RECIPIENT_ADDRESS");
  const initialFeeBps = Number(process.env.INITIAL_FEE_BPS ?? "5");

  if (!Number.isInteger(initialFeeBps) || initialFeeBps < 0 || initialFeeBps > 100) {
    throw new Error(`INITIAL_FEE_BPS must be an integer in [0, 100], got: ${initialFeeBps}`);
  }

  const initialMarkets = parseMarketIds(process.env.INITIAL_MARKET_IDS);

  const connection = await network.create();
  const { viem, networkName } = connection;
  const publicClient = await viem.getPublicClient();
  const [deployer] = await viem.getWalletClients();
  if (!deployer) throw new Error("No deployer wallet configured");

  const chainId = await publicClient.getChainId();
  const artifact = await hre.artifacts.readArtifact("MorfaRebalancer");
  const runtimeBytes = (artifact.deployedBytecode.length - 2) / 2;

  const constructorArgs = [
    MORPHO_BLUE,
    USDC,
    adminAddress,
    keeperAddress,
    sentinelAddress,
    feeRecipientAddress,
    initialFeeBps,
    initialMarkets,
  ] as const;

  console.log("=== MorfaRebalancer Deployment ===");
  console.log(`Network:        ${networkName} (chainId=${chainId})`);
  console.log(`Deployer:       ${deployer.account.address}`);
  console.log(`Runtime Size:   ${runtimeBytes} / 24576 bytes`);
  console.log(`Morpho Blue:    ${MORPHO_BLUE}`);
  console.log(`USDC:           ${USDC}`);
  console.log(`Admin (Owner):  ${adminAddress}`);
  console.log(`Keeper:         ${keeperAddress}`);
  console.log(`Sentinel:       ${sentinelAddress}`);
  console.log(`Fee Recipient:  ${feeRecipientAddress}`);
  console.log(`Initial Fee:    ${initialFeeBps} bps (${(initialFeeBps / 100).toFixed(2)}%)`);
  console.log(`Starter Markets (${initialMarkets.length}):`);

  // Pre-flight verify every starter market on-chain BEFORE sending deploy tx
  for (const id of initialMarkets) {
    const [params, state] = await Promise.all([
      publicClient.readContract({
        address: MORPHO_BLUE,
        abi: MORPHO_PARAMS_ABI,
        functionName: "idToMarketParams",
        args: [id],
      }),
      publicClient.readContract({
        address: MORPHO_BLUE,
        abi: MORPHO_PARAMS_ABI,
        functionName: "market",
        args: [id],
      }),
    ]);
    const [loanToken, collateralToken, , , lltv] = params;
    const [, , , , lastUpdate] = state;
    if (lastUpdate === 0n) {
      throw new Error(`Market ${id} is not initialized in Morpho Blue`);
    }
    if (loanToken.toLowerCase() !== USDC.toLowerCase()) {
      throw new Error(`Market ${id} loanToken (${loanToken}) is not USDC (${USDC})`);
    }
    console.log(
      `  ✓ ${id} (collateral=${collateralToken}, lltv=${(Number(lltv) / 1e16).toFixed(1)}%)`,
    );
  }

  // Pre-flight gas & ETH balance check
  const deployData = encodeDeployData({
    abi: artifact.abi,
    bytecode: artifact.bytecode as Hex,
    args: [...constructorArgs],
  });
  const [balance, fees, gasEstimate] = await Promise.all([
    publicClient.getBalance({ address: deployer.account.address }),
    publicClient.estimateFeesPerGas(),
    publicClient.estimateGas({ account: deployer.account.address, data: deployData }),
  ]);
  const maxFeePerGas = fees.maxFeePerGas ?? 0n;
  const maxUpfrontCost = gasEstimate * maxFeePerGas;

  console.log("\nPre-flight Gas & Balance:");
  console.log(`  Estimated Gas:    ${gasEstimate.toString()}`);
  console.log(`  Max Fee Per Gas:  ${formatGwei(maxFeePerGas)} gwei`);
  console.log(`  Max Upfront Cost: ${formatEther(maxUpfrontCost)} ETH`);
  console.log(`  Deployer Balance: ${formatEther(balance)} ETH`);

  if (dryRun) {
    console.log("\nDRY_RUN=true — pre-flight validation succeeded; skipping deployment transaction.");
    return;
  }

  if (balance < maxUpfrontCost) {
    throw new Error(
      `Insufficient deployer ETH: balance=${formatEther(balance)} ETH < upfrontRequired=${formatEther(maxUpfrontCost)} ETH`,
    );
  }

  // Hardhat 3 / viem best practice: log txHash immediately, then wait for confirmations
  const { contract: rebalancer, deploymentTransaction } =
    await viem.sendDeploymentTransaction("MorfaRebalancer", [...constructorArgs]);

  const txHash = deploymentTransaction.hash;
  const confirmations = networkName === "mainnet" ? 2 : 1;
  console.log(`\nBroadcasted deployment tx: ${txHash}`);
  console.log(`Waiting for ${confirmations} confirmation(s)...`);

  const receipt = await publicClient.waitForTransactionReceipt({
    hash: txHash,
    confirmations,
  });
  if (receipt.status !== "success") {
    throw new Error(`Deployment transaction reverted: ${txHash}`);
  }

  const effectiveGasPrice = receipt.effectiveGasPrice ?? maxFeePerGas;
  const actualCostWei = receipt.gasUsed * effectiveGasPrice;

  console.log(`\nDeployed MorfaRebalancer at: ${rebalancer.address}`);
  console.log(`  Tx Hash:          ${txHash}`);
  console.log(`  Block Number:     ${receipt.blockNumber.toString()}`);
  console.log(`  Gas Used:         ${receipt.gasUsed.toString()}`);
  console.log(`  Effective Price:  ${formatGwei(effectiveGasPrice)} gwei`);
  console.log(`  Actual Cost:      ${formatEther(actualCostWei)} ETH`);

  // Post-deploy on-chain assertions
  const [keeperRole, sentinelRole] = await Promise.all([
    rebalancer.read.KEEPER_ROLE(),
    rebalancer.read.SENTINEL_ROLE(),
  ]);
  const [
    onChainOwner,
    onChainAdminDelay,
    isKeeper,
    isSentinel,
    onChainFeeRecipient,
    onChainFeeBps,
    activeCount,
  ] = await Promise.all([
    rebalancer.read.owner(),
    rebalancer.read.defaultAdminDelay(),
    rebalancer.read.hasRole([keeperRole, keeperAddress]),
    rebalancer.read.hasRole([sentinelRole, sentinelAddress]),
    rebalancer.read.feeRecipient(),
    rebalancer.read.feeBps(),
    rebalancer.read.activeMarketCount(),
  ]);

  assert.equal(getAddress(onChainOwner), adminAddress, "owner mismatch");
  assert.equal(Number(onChainAdminDelay), 172_800, "defaultAdminDelay must be 48h (172800s)");
  assert.equal(isKeeper, true, "KEEPER_ROLE missing");
  assert.equal(isSentinel, true, "SENTINEL_ROLE missing");
  assert.equal(getAddress(onChainFeeRecipient), feeRecipientAddress, "feeRecipient mismatch");
  assert.equal(Number(onChainFeeBps), initialFeeBps, "feeBps mismatch");
  assert.equal(BigInt(activeCount), BigInt(initialMarkets.length), "activeMarketCount mismatch");

  console.log("\nVerified on-chain state (all assertions passed):");
  console.log(`  owner (defaultAdmin): ${onChainOwner}`);
  console.log(`  defaultAdminDelay:    ${onChainAdminDelay}s`);
  console.log(`  has KEEPER_ROLE:      ${isKeeper} (${keeperAddress})`);
  console.log(`  has SENTINEL_ROLE:    ${isSentinel} (${sentinelAddress})`);
  console.log(`  feeRecipient:         ${onChainFeeRecipient}`);
  console.log(`  feeBps:               ${onChainFeeBps}`);
  console.log(`  activeMarketCount:    ${activeCount}`);

  // Persist public deployment manifest for live networks (never contains secrets)
  if (networkName !== "mainnetFork" && networkName !== "default") {
    const outDir = path.resolve(process.cwd(), "deployments");
    fs.mkdirSync(outDir, { recursive: true });
    const outPath = path.join(outDir, `${networkName}.json`);
    const manifest = {
      network: networkName,
      chainId,
      contract: "MorfaRebalancer",
      address: getAddress(rebalancer.address),
      txHash,
      blockNumber: Number(receipt.blockNumber),
      gasUsed: receipt.gasUsed.toString(),
      deployer: getAddress(deployer.account.address),
      deployedAt: new Date().toISOString(),
      constructorArgs: {
        morpho: MORPHO_BLUE,
        usdc: USDC,
        admin: adminAddress,
        keeper: keeperAddress,
        sentinel: sentinelAddress,
        feeRecipient: feeRecipientAddress,
        initialFeeBps,
        initialMarkets,
      },
    };
    fs.writeFileSync(outPath, JSON.stringify(manifest, null, 2) + "\n", "utf8");
    console.log(`\nSaved deployment manifest -> ${outPath}`);
  }
}

main().catch((err) => {
  console.error("Deployment failed:", err);
  process.exit(1);
});
