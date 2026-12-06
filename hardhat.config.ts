import hardhatToolboxViemPlugin from "@nomicfoundation/hardhat-toolbox-viem";
import { defineConfig } from "hardhat/config";

const ETH_RPC_URL =
  process.env.ETH_RPC_URL || "https://ethereum-rpc.publicnode.com";
const FORK_BLOCK_NUMBER = process.env.FORK_BLOCK_NUMBER
  ? Number(process.env.FORK_BLOCK_NUMBER)
  : undefined;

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
    ...(process.env.DEPLOYER_PRIVATE_KEY
      ? {
          mainnet: {
            type: "http",
            chainType: "l1",
            url: ETH_RPC_URL,
            accounts: [process.env.DEPLOYER_PRIVATE_KEY],
          },
        }
      : {}),
  },
});
