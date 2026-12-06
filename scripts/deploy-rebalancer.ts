import { network } from "hardhat";
import { getAddress, isAddress, isHex, type Address, type Hex } from "viem";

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
  const val = process.env[envName];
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

  const { viem } = await network.create();
  const publicClient = await viem.getPublicClient();
  const [deployer] = await viem.getWalletClients();
  if (!deployer) throw new Error("No deployer wallet configured");

  const chainId = await publicClient.getChainId();
  console.log("=== MorfaRebalancer Deployment ===");
  console.log(`Chain ID:       ${chainId}`);
  console.log(`Deployer:       ${deployer.account.address}`);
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

  if (dryRun) {
    console.log("\nDRY_RUN=true — pre-flight validation succeeded; skipping deployment transaction.");
    return;
  }

  const rebalancer = await viem.deployContract("MorfaRebalancer", [
    MORPHO_BLUE,
    USDC,
    adminAddress,
    keeperAddress,
    sentinelAddress,
    feeRecipientAddress,
    initialFeeBps,
    initialMarkets,
  ]);

  console.log(`\nDeployed MorfaRebalancer at: ${rebalancer.address}`);

  // Post-deploy verification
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

  console.log("Verified on-chain state:");
  console.log(`  owner (defaultAdmin): ${onChainOwner}`);
  console.log(`  defaultAdminDelay:    ${onChainAdminDelay}s`);
  console.log(`  has KEEPER_ROLE:      ${isKeeper} (${keeperAddress})`);
  console.log(`  has SENTINEL_ROLE:    ${isSentinel} (${sentinelAddress})`);
  console.log(`  feeRecipient:         ${onChainFeeRecipient}`);
  console.log(`  feeBps:               ${onChainFeeBps}`);
  console.log(`  activeMarketCount:    ${activeCount}`);
}

main().catch((err) => {
  console.error("Deployment failed:", err);
  process.exit(1);
});
