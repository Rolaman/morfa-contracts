import fs from "node:fs";
import path from "node:path";
import hardhatToolboxViemPlugin from "@nomicfoundation/hardhat-toolbox-viem";
import { defineConfig } from "hardhat/config";

// Auto-load local .env without overriding already-set shell environment variables
const envPath = path.resolve(process.cwd(), ".env");
if (fs.existsSync(envPath) && typeof process.loadEnvFile === "function") {
  process.loadEnvFile(envPath);
}

const ETH_RPC_URL =
  process.env.ETH_RPC_URL || "https://ethereum-rpc.publicnode.com";
const FORK_BLOCK_NUMBER = process.env.FORK_BLOCK_NUMBER
  ? Number(process.env.FORK_BLOCK_NUMBER)
  : undefined;

function normalizePrivateKey(raw: string | undefined): string | undefined {
  const trimmed = raw?.trim();
  if (!trimmed) return undefined;
  return trimmed.startsWith("0x") ? trimmed : `0x${trimmed}`;
}

const DEPLOYER_PRIVATE_KEY = normalizePrivateKey(process.env.DEPLOYER_PRIVATE_KEY);
const ETHERSCAN_API_KEY = process.env.ETHERSCAN_API_KEY?.trim();

export default defineConfig({
  plugins: [hardhatToolboxViemPlugin],
  solidity: {
    profiles: {
      default: {
        version: "0.8.28",
        settings: {
          optimizer: {
            enabled: true,
            runs: 200,
          },
          evmVersion: "cancun",
        },
      },
      production: {
        version: "0.8.28",
        settings: {
          optimizer: {
            enabled: true,
            runs: 1000,
          },
          evmVersion: "cancun",
        },
      },
    },
  },
  networks: {
    mainnetFork: {
      type: "edr-simulated",
      chainType: "l1",
      chainId: 1,
      forking: {
        enabled: true,
        url: ETH_RPC_URL,
        ...(FORK_BLOCK_NUMBER !== undefined
          ? { blockNumber: FORK_BLOCK_NUMBER }
          : {}),
      },
    },
    ...(DEPLOYER_PRIVATE_KEY
      ? {
          mainnet: {
            type: "http",
            chainType: "l1",
            url: ETH_RPC_URL,
            accounts: [DEPLOYER_PRIVATE_KEY],
          },
        }
      : {}),
  },
  verify: {
    etherscan: ETHERSCAN_API_KEY
      ? { apiKey: ETHERSCAN_API_KEY, enabled: true }
      : { enabled: false },
    sourcify: { enabled: true },
  },
});
