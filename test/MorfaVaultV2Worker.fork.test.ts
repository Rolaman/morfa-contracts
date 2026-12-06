import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { network } from "hardhat";
import {
  encodeAbiParameters,
  encodeFunctionData,
  getAddress,
  parseAbi,
  type Address,
  type Hex,
} from "viem";

/**
 * End-to-end Ethereum Mainnet fork integration test for morfa-worker Mode B (Vault V2 Allocator)
 * executing against the LIVE deployed Morfa USDC Vault V2 (`0xfde07Bd3A0e514e7216239Ecd31c51a2400B99c9`)
 * and its MorphoMarketV1AdapterV2 (`0xA6dD0391C30212Df19E7D3231bB165783172eD41`).
 */

const MORFA_VAULT_V2: Address = getAddress(
  "0xfde07Bd3A0e514e7216239Ecd31c51a2400B99c9",
);
const MORFA_ADAPTER: Address = getAddress(
  "0xA6dD0391C30212Df19E7D3231bB165783172eD41",
);
const LIVE_ALLOCATOR: Address = getAddress(
  "0xf4B7d4721216CABA403083074aD4556ae1f520d7",
);
const MORPHO_BLUE: Address = getAddress(
  "0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb",
);
const USDC: Address = getAddress(
  "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
);
const USDC_WHALE: Address = getAddress(
  "0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341",
);

const MARKET_DCOMP: Hex =
  "0x24852d8d7464402ddcd717415e009d42bf7427d6a8893487f83c75ee0f4a0ea6"; // 100% cap
const MARKET_STUSDS: Hex =
  "0xd570c19c0dc0fbe4ab7faf4a37c4150e1c141c8aada8ca3e1b4b6c1b712af93d"; // 50% cap
const MARKET_CBBTC: Hex =
  "0x64d65c9a2d91c36d56fbc42d69e979335320169b3df63bf92789e2c8883fcc64"; // 100% cap

const VAULT_V2_ABI = parseAbi([
  "function totalAssets() view returns (uint256)",
  "function isAllocator(address) view returns (bool)",
  "function liquidityAdapter() view returns (address)",
  "function liquidityData() view returns (bytes)",
  "function deposit(uint256 assets, address onBehalf) returns (uint256)",
  "function withdraw(uint256 assets, address receiver, address onBehalf) returns (uint256)",
  "function allocate(address adapter, bytes data, uint256 assets)",
  "function deallocate(address adapter, bytes data, uint256 assets)",
  "function setLiquidityAdapterAndData(address newLiquidityAdapter, bytes newLiquidityData)",
  "function multicall(bytes[] data)",
]);

const ADAPTER_ABI = parseAbi([
  "function expectedSupplyAssets(bytes32 marketId) view returns (uint256)",
]);

const MORPHO_ABI = [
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
] as const;

const ERC20_ABI = parseAbi([
  "function approve(address spender, uint256 amount) returns (bool)",
  "function transfer(address to, uint256 amount) returns (bool)",
  "function balanceOf(address account) view returns (uint256)",
]);

const MARKET_PARAMS_TUPLE = [
  {
    type: "tuple",
    components: [
      { name: "loanToken", type: "address" },
      { name: "collateralToken", type: "address" },
      { name: "oracle", type: "address" },
      { name: "irm", type: "address" },
      { name: "lltv", type: "uint256" },
    ],
  },
] as const;

describe("morfa-worker Mode B — Live Morfa USDC Vault V2 Multicall Integration Fork Test", async () => {
  const { viem, networkHelpers } = await network.create({
    network: "mainnetFork",
  });
  const publicClient = await viem.getPublicClient();
  const [depositor] = await viem.getWalletClients();
  if (!depositor) throw new Error("Missing test wallet");

  async function encodeMarketData(marketId: Hex): Promise<Hex> {
    const [loanToken, collateralToken, oracle, irm, lltv] =
      await publicClient.readContract({
        address: MORPHO_BLUE,
        abi: MORPHO_ABI,
        functionName: "idToMarketParams",
        args: [marketId],
      });
    return encodeAbiParameters(MARKET_PARAMS_TUPLE, [
      { loanToken, collateralToken, oracle, irm, lltv },
    ]);
  }

  it("atomically deallocates dCOMP, allocates stUSDS (<=50% cap), switches Liquidity Adapter to cbBTC, and preserves instant deposit/withdraw", async () => {
    // 1. Verify LIVE_ALLOCATOR is authorized on live Morfa USDC Vault V2
    const isAlloc = await publicClient.readContract({
      address: MORFA_VAULT_V2,
      abi: VAULT_V2_ABI,
      functionName: "isAllocator",
      args: [LIVE_ALLOCATOR],
    });
    assert.equal(isAlloc, true);

    // 2. Friend deposits 10,000 USDC into live Morfa USDC (auto-routed to dCOMP/USDC)
    await networkHelpers.impersonateAccount(USDC_WHALE);
    await networkHelpers.setBalance(USDC_WHALE, 10n ** 19n);
    const whale = await viem.getWalletClient(USDC_WHALE);
    await publicClient.waitForTransactionReceipt({
      hash: await whale.sendTransaction({
        to: USDC,
        data: encodeFunctionData({
          abi: ERC20_ABI,
          functionName: "transfer",
          args: [depositor.account.address, 11_000_000_000n],
        }),
      }),
    });
    await networkHelpers.stopImpersonatingAccount(USDC_WHALE);

    await depositor.writeContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "approve",
      args: [MORFA_VAULT_V2, 11_000_000_000n],
    });
    await depositor.writeContract({
      address: MORFA_VAULT_V2,
      abi: VAULT_V2_ABI,
      functionName: "deposit",
      args: [10_000_000_000n, depositor.account.address],
    });

    const dCompBefore = await publicClient.readContract({
      address: MORFA_ADAPTER,
      abi: ADAPTER_ABI,
      functionName: "expectedSupplyAssets",
      args: [MARKET_DCOMP],
    });
    assert.ok(
      dCompBefore >= 9_999_000_000n,
      "Deposit should route into dCOMP via Liquidity Adapter",
    );

    // 3. Worker (LIVE_ALLOCATOR) runs atomic VaultV2.multicall:
    //    - deallocate 6,000 USDC from dCOMP
    //    - allocate 4,000 USDC into stUSDS (respecting 50% cap!)
    //    - allocate 2,000 USDC into cbBTC (100% cap)
    //    - switch Liquidity Adapter atomically to cbBTC/USDC
    const [dCompData, stUsdsData, cbBtcData] = await Promise.all([
      encodeMarketData(MARKET_DCOMP),
      encodeMarketData(MARKET_STUSDS),
      encodeMarketData(MARKET_CBBTC),
    ]);

    const multicallPayload: Hex[] = [
      encodeFunctionData({
        abi: VAULT_V2_ABI,
        functionName: "deallocate",
        args: [MORFA_ADAPTER, dCompData, 6_000_000_000n],
      }),
      encodeFunctionData({
        abi: VAULT_V2_ABI,
        functionName: "allocate",
        args: [MORFA_ADAPTER, stUsdsData, 4_000_000_000n],
      }),
      encodeFunctionData({
        abi: VAULT_V2_ABI,
        functionName: "allocate",
        args: [MORFA_ADAPTER, cbBtcData, 2_000_000_000n],
      }),
      encodeFunctionData({
        abi: VAULT_V2_ABI,
        functionName: "setLiquidityAdapterAndData",
        args: [MORFA_ADAPTER, cbBtcData],
      }),
    ];

    await networkHelpers.impersonateAccount(LIVE_ALLOCATOR);
    await networkHelpers.setBalance(LIVE_ALLOCATOR, 10n ** 19n);
    const allocatorClient = await viem.getWalletClient(LIVE_ALLOCATOR);
    const mcHash = await allocatorClient.sendTransaction({
      to: MORFA_VAULT_V2,
      data: encodeFunctionData({
        abi: VAULT_V2_ABI,
        functionName: "multicall",
        args: [multicallPayload],
      }),
    });
    const mcReceipt = await publicClient.waitForTransactionReceipt({
      hash: mcHash,
    });
    await networkHelpers.stopImpersonatingAccount(LIVE_ALLOCATOR);

    assert.equal(mcReceipt.status, "success");

    const [dCompAfter, stUsdsAfter, cbBtcAfter, newLiqData] = await Promise.all(
      [
        publicClient.readContract({
          address: MORFA_ADAPTER,
          abi: ADAPTER_ABI,
          functionName: "expectedSupplyAssets",
          args: [MARKET_DCOMP],
        }),
        publicClient.readContract({
          address: MORFA_ADAPTER,
          abi: ADAPTER_ABI,
          functionName: "expectedSupplyAssets",
          args: [MARKET_STUSDS],
        }),
        publicClient.readContract({
          address: MORFA_ADAPTER,
          abi: ADAPTER_ABI,
          functionName: "expectedSupplyAssets",
          args: [MARKET_CBBTC],
        }),
        publicClient.readContract({
          address: MORFA_VAULT_V2,
          abi: VAULT_V2_ABI,
          functionName: "liquidityData",
        }),
      ],
    );

    assert.ok(dCompAfter >= 3_999_000_000n && dCompAfter <= 4_010_000_000n);
    assert.ok(stUsdsAfter >= 3_999_000_000n);
    assert.ok(cbBtcAfter >= 1_999_000_000n);
    assert.equal(newLiqData.toLowerCase(), cbBtcData.toLowerCase());

    // 4. Subsequent 1,000 USDC deposit routes into cbBTC/USDC and 1,500 USDC withdraw succeeds immediately!
    await depositor.writeContract({
      address: MORFA_VAULT_V2,
      abi: VAULT_V2_ABI,
      functionName: "deposit",
      args: [1_000_000_000n, depositor.account.address],
    });
    const cbBtcAfterDeposit = await publicClient.readContract({
      address: MORFA_ADAPTER,
      abi: ADAPTER_ABI,
      functionName: "expectedSupplyAssets",
      args: [MARKET_CBBTC],
    });
    assert.ok(cbBtcAfterDeposit >= 2_999_000_000n);

    const wHash = await depositor.writeContract({
      address: MORFA_VAULT_V2,
      abi: VAULT_V2_ABI,
      functionName: "withdraw",
      args: [
        1_500_000_000n,
        depositor.account.address,
        depositor.account.address,
      ],
    });
    const wReceipt = await publicClient.waitForTransactionReceipt({
      hash: wHash,
    });
    assert.equal(wReceipt.status, "success");
  });
});
