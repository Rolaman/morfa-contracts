import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { network } from "hardhat";
import {
  encodeFunctionData,
  getAddress,
  parseSignature,
  type Address,
  type Hex,
} from "viem";

const MORPHO_BLUE = getAddress("0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb");
const USDC = getAddress("0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48");
// Sky / MakerDAO LitePSM — holds >2.6B USDC at pinned block #26555650
const USDC_WHALE = getAddress("0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341");

// Verified evergreen Ethereum Mainnet Morpho Blue USDC markets
const MARKET_A: Hex =
  "0x3a85e619751152991742810df6ec69ce473daef99e28a64ab2340d7b7ccfee49"; // WBTC/USDC (86%, ~$121M TVL, ~75% util)
const MARKET_B: Hex =
  "0x64d65c9a2d91c36d56fbc42d69e979335320169b3df63bf92789e2c8883fcc64"; // cbBTC/USDC (86%, ~$202M TVL, ~75% util)
const MARKET_C: Hex =
  "0xb323495f7e4148be5643a4ea4a8221eef163e4bccfdedc2a6f4696baacbc86cc"; // wstETH/USDC (86%, ~$37M TVL, ~75% util, for 48h timelock test)
const MARKET_TINY: Hex =
  "0x00f01e6f516adca8e48311fcbb9e86417ea8b8067d2c584dabb9d10edb220c5d"; // Tiny ~$16.9k TVL (< $100k on-chain floor)
const MARKET_USDC_IDLE: Hex =
  "0x54efdee08e272e929034a8f26f7ca34b1ebe364b275391169b28c6d7db24dbc8"; // Canonical zero-IRM Morpho Blue USDC Idle Market

const ERC20_ABI = [
  {
    type: "function",
    name: "balanceOf",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "approve",
    stateMutability: "nonpayable",
    inputs: [
      { name: "spender", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ name: "", type: "bool" }],
  },
  {
    type: "function",
    name: "transfer",
    stateMutability: "nonpayable",
    inputs: [
      { name: "to", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ name: "", type: "bool" }],
  },
] as const;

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
  {
    type: "function",
    name: "position",
    stateMutability: "view",
    inputs: [
      { name: "id", type: "bytes32" },
      { name: "user", type: "address" },
    ],
    outputs: [
      { name: "supplyShares", type: "uint256" },
      { name: "borrowShares", type: "uint128" },
      { name: "collateral", type: "uint128" },
    ],
  },
  {
    type: "function",
    name: "isAuthorized",
    stateMutability: "view",
    inputs: [
      { name: "authorizer", type: "address" },
      { name: "authorized", type: "address" },
    ],
    outputs: [{ name: "", type: "bool" }],
  },
  {
    type: "function",
    name: "nonce",
    stateMutability: "view",
    inputs: [{ name: "authorizer", type: "address" }],
    outputs: [{ name: "", type: "uint256" }],
  },
  {
    type: "function",
    name: "setAuthorization",
    stateMutability: "nonpayable",
    inputs: [
      { name: "authorized", type: "address" },
      { name: "newIsAuthorized", type: "bool" },
    ],
    outputs: [],
  },
  {
    type: "function",
    name: "supply",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "marketParams",
        type: "tuple",
        components: [
          { name: "loanToken", type: "address" },
          { name: "collateralToken", type: "address" },
          { name: "oracle", type: "address" },
          { name: "irm", type: "address" },
          { name: "lltv", type: "uint256" },
        ],
      },
      { name: "assets", type: "uint256" },
      { name: "shares", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "data", type: "bytes" },
    ],
    outputs: [
      { name: "assetsSupplied", type: "uint256" },
      { name: "sharesSupplied", type: "uint256" },
    ],
  },
  {
    type: "function",
    name: "withdraw",
    stateMutability: "nonpayable",
    inputs: [
      {
        name: "marketParams",
        type: "tuple",
        components: [
          { name: "loanToken", type: "address" },
          { name: "collateralToken", type: "address" },
          { name: "oracle", type: "address" },
          { name: "irm", type: "address" },
          { name: "lltv", type: "uint256" },
        ],
      },
      { name: "assets", type: "uint256" },
      { name: "shares", type: "uint256" },
      { name: "onBehalf", type: "address" },
      { name: "receiver", type: "address" },
    ],
    outputs: [
      { name: "assetsWithdrawn", type: "uint256" },
      { name: "sharesWithdrawn", type: "uint256" },
    ],
  },
] as const;

describe("MorfaRebalancer — Ethereum Mainnet Fork Acceptance Tests", async () => {
  const { viem, networkHelpers } = await network.create({
    network: "mainnetFork",
  });
  const publicClient = await viem.getPublicClient();
  const walletClients = await viem.getWalletClients();
  const [ownerWallet, keeperWallet, feeRecipientWallet, user1Wallet, user2Wallet] =
    walletClients;
  if (
    !ownerWallet ||
    !keeperWallet ||
    !feeRecipientWallet ||
    !user1Wallet ||
    !user2Wallet
  ) {
    throw new Error("Expected at least 5 wallet clients");
  }
  const owner = ownerWallet;
  const keeper = keeperWallet;
  const feeRecipient = feeRecipientWallet;
  const user1 = user1Wallet;
  const user2 = user2Wallet;

  async function fundUsdc(recipient: Address, amount: bigint): Promise<void> {
    await networkHelpers.impersonateAccount(USDC_WHALE);
    await networkHelpers.setBalance(USDC_WHALE, 10n ** 19n);
    const whaleClient = await viem.getWalletClient(USDC_WHALE);
    const txHash = await whaleClient.sendTransaction({
      to: USDC,
      data: encodeFunctionData({
        abi: ERC20_ABI,
        functionName: "transfer",
        args: [recipient, amount],
      }),
    });
    await publicClient.waitForTransactionReceipt({ hash: txHash });
    await networkHelpers.stopImpersonatingAccount(USDC_WHALE);
  }

  async function getMarketParams(marketId: Hex) {
    const [loanToken, collateralToken, oracle, irm, lltv] =
      await publicClient.readContract({
        address: MORPHO_BLUE,
        abi: MORPHO_ABI,
        functionName: "idToMarketParams",
        args: [marketId],
      });
    return { loanToken, collateralToken, oracle, irm, lltv };
  }

  async function deployForkFixture() {
    const rebalancer = await viem.deployContract("MorfaRebalancer", [
      MORPHO_BLUE,
      USDC,
      owner.account.address,
      keeper.account.address,
      keeper.account.address, // hot worker acts as both KEEPER_ROLE and SENTINEL_ROLE
      feeRecipient.account.address,
      5, // 5 bps = 0.05%
      [MARKET_A, MARKET_B, MARKET_TINY],
    ]);

    await fundUsdc(user1.account.address, 150_000_000_000n); // 150,000 USDC
    await fundUsdc(user2.account.address, 5_000_000_000n); // 5,000 USDC

    const paramsA = await getMarketParams(MARKET_A);

    // User1 supplies 10,000 USDC directly into real Morpho Blue Market A
    await user1.writeContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "approve",
      args: [MORPHO_BLUE, 150_000_000_000n],
    });
    await user1.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "supply",
      args: [paramsA, 10_000_000_000n, 0n, user1.account.address, "0x"],
    });

    // User2 supplies 2,000 USDC directly into real Morpho Blue Market A
    await user2.writeContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "approve",
      args: [MORPHO_BLUE, 2_000_000_000n],
    });
    await user2.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "supply",
      args: [paramsA, 2_000_000_000n, 0n, user2.account.address, "0x"],
    });

    return { rebalancer, paramsA };
  }

  it("enables via real EIP-712 Morpho setAuthorizationWithSig, rebalances partial (assets) and full (shares) with 0 dust", async () => {
    const { rebalancer } = await networkHelpers.loadFixture(deployForkFixture);

    const morphoNonce = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "nonce",
      args: [user1.account.address],
    });
    const now = BigInt(await networkHelpers.time.latest());
    const authDeadline = now + 3600n;

    // Sign real Morpho Blue EIP-712 Authorization typed data (chainId = 1, verifyingContract = MORPHO_BLUE)
    const rawSig = await user1.signTypedData({
      domain: {
        chainId: 1,
        verifyingContract: MORPHO_BLUE,
      },
      types: {
        Authorization: [
          { name: "authorizer", type: "address" },
          { name: "authorized", type: "address" },
          { name: "isAuthorized", type: "bool" },
          { name: "nonce", type: "uint256" },
          { name: "deadline", type: "uint256" },
        ],
      },
      primaryType: "Authorization",
      message: {
        authorizer: user1.account.address,
        authorized: rebalancer.address,
        isAuthorized: true,
        nonce: morphoNonce,
        deadline: authDeadline,
      },
    });
    const parsedSig = parseSignature(rawSig);
    assert.ok(parsedSig.v !== undefined);

    // 1-tx onboarding via enableWithSig!
    await rebalancer.write.enableWithSig(
      [
        5, // maxFeeBps
        3600, // 1h cooldown
        50_000_000n, // 50 USDC / 30d fee cap
        {
          authorizer: user1.account.address,
          authorized: rebalancer.address,
          isAuthorized: true,
          nonce: morphoNonce,
          deadline: authDeadline,
        },
        {
          v: Number(parsedSig.v),
          r: parsedSig.r,
          s: parsedSig.s,
        },
      ],
      { account: user1.account },
    );

    const isAuth = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "isAuthorized",
      args: [user1.account.address, rebalancer.address],
    });
    assert.equal(isAuth, true);

    // M-01 Mainnet fork verification: if already authorized and user submits enableWithSig
    // with a fresh live EIP-712 signature, MorfaRebalancer MUST consume the live nonce on Morpho Blue.
    const nonceAfterFirst = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "nonce",
      args: [user1.account.address],
    });
    assert.equal(nonceAfterFirst, morphoNonce + 1n);

    const rawSig2 = await user1.signTypedData({
      domain: { chainId: 1, verifyingContract: MORPHO_BLUE },
      types: {
        Authorization: [
          { name: "authorizer", type: "address" },
          { name: "authorized", type: "address" },
          { name: "isAuthorized", type: "bool" },
          { name: "nonce", type: "uint256" },
          { name: "deadline", type: "uint256" },
        ],
      },
      primaryType: "Authorization",
      message: {
        authorizer: user1.account.address,
        authorized: rebalancer.address,
        isAuthorized: true,
        nonce: nonceAfterFirst,
        deadline: authDeadline,
      },
    });
    const parsedSig2 = parseSignature(rawSig2);
    assert.ok(parsedSig2.v !== undefined);

    await rebalancer.write.enableWithSig(
      [
        5,
        3600,
        50_000_000n,
        {
          authorizer: user1.account.address,
          authorized: rebalancer.address,
          isAuthorized: true,
          nonce: nonceAfterFirst,
          deadline: authDeadline,
        },
        { v: Number(parsedSig2.v), r: parsedSig2.r, s: parsedSig2.s },
      ],
      { account: user1.account },
    );
    const nonceAfterSecond = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "nonce",
      args: [user1.account.address],
    });
    assert.equal(nonceAfterSecond, nonceAfterFirst + 1n, "Live nonce must be consumed even when already authorized");

    // 1) Partial rebalance: 4,000 USDC from Market A -> Market B
    const feeBefore = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [feeRecipient.account.address],
    });
    const latestTs = BigInt(await networkHelpers.time.latest());
    const txHash = await rebalancer.write.rebalance(
      [
        {
          user: user1.account.address,
          fromMarketId: MARKET_A,
          toMarketId: MARKET_B,
          assets: 4_000_000_000n,
          shares: 0n,
          minSharesOut: 1n,
          expectedVersion: 2,
          expectedNonce: 0n,
          deadline: latestTs + 600n,
        },
      ],
      { account: keeper.account },
    );
    const receipt = await publicClient.waitForTransactionReceipt({
      hash: txHash,
    });
    assert.equal(receipt.status, "success");

    // Pull model: 5 bps of 4,000 USDC = 2.000000 USDC retained in contract (zero push transfer)
    const feeRecipientBalAfter1 = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [feeRecipient.account.address],
    });
    assert.equal(feeRecipientBalAfter1, feeBefore);

    // Exact balance conservation: contract holds ONLY the 2.000000 USDC fee (zero user principal residual)
    const rebalancerBal = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [rebalancer.address],
    });
    assert.equal(rebalancerBal, 2_000_000n);

    // 2) Wait cooldown, then move 100% of remaining Market A position by SHARES (0 dust!)
    await networkHelpers.time.increase(3600);
    const [remainingSharesA] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_A, user1.account.address],
    });
    assert.ok(remainingSharesA > 0n);

    const ts2 = BigInt(await networkHelpers.time.latest());
    await rebalancer.write.rebalance(
      [
        {
          user: user1.account.address,
          fromMarketId: MARKET_A,
          toMarketId: MARKET_B,
          assets: 0n,
          shares: remainingSharesA,
          minSharesOut: 1n,
          expectedVersion: 2,
          expectedNonce: 1n,
          deadline: ts2 + 600n,
        },
      ],
      { account: keeper.account },
    );

    const [finalSharesA] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_A, user1.account.address],
    });
    const [finalSharesB] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_B, user1.account.address],
    });
    assert.equal(finalSharesA, 0n, "Full share exit must leave zero dust");
    assert.ok(finalSharesB > 0n, "Target position must hold shares for user1");

    // 3) Pull accumulated protocol fees via claimFees()
    const totalContractUsdc = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [rebalancer.address],
    });
    assert.ok(totalContractUsdc >= 4_999_000n, "Expected ~5 USDC fee balance across 10,000 USDC moved");
    await rebalancer.write.claimFees({ account: feeRecipient.account });

    const feeRecipientBalFinal = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [feeRecipient.account.address],
    });
    const rebalancerBalAfterClaim = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [rebalancer.address],
    });
    assert.equal(feeRecipientBalFinal - feeBefore, totalContractUsdc);
    assert.equal(rebalancerBalAfterClaim, 0n);
  });

  it("enforces pre-supply TVL floor on whale deposit, allows canonical USDC idle market, and evacuates WithdrawOnly bypassing cooldown", async () => {
    const { rebalancer, paramsA } = await networkHelpers.loadFixture(deployForkFixture);

    // Supply additional 110,000 USDC so user1 holds 120,000 USDC in Market A
    await user1.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "supply",
      args: [paramsA, 110_000_000_000n, 0n, user1.account.address, "0x"],
    });

    // Enable user1 via standard 2-step flow with an active 24h cooldown
    await user1.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "setAuthorization",
      args: [rebalancer.address, true],
    });
    await rebalancer.write.setConfig([true, 5, 86_400, 500_000_000n], {
      account: user1.account,
    });

    const ts = BigInt(await networkHelpers.time.latest());
    // Target MARKET_TINY (~$16.9k TVL): even a $100,000 whale deposit (which would push post-supply
    // TVL to ~$116.9k >= $100k) MUST revert with TargetSupplyTooLow under pre-supply guardrails!
    await assert.rejects(
      rebalancer.write.rebalance(
        [
          {
            user: user1.account.address,
            fromMarketId: MARKET_A,
            toMarketId: MARKET_TINY,
            assets: 100_000_000_000n,
            shares: 0n,
            minSharesOut: 1n,
            expectedVersion: 1,
            expectedNonce: 0n,
            deadline: ts + 600n,
          },
        ],
        { account: keeper.account },
      ),
      /TargetSupplyTooLow/,
    );

    // Queue real Market C AND canonical zero-IRM USDC Idle Market -> execute after 48h
    await rebalancer.write.queueAddMarket([MARKET_C], {
      account: owner.account,
    });
    await rebalancer.write.queueAddMarket([MARKET_USDC_IDLE], {
      account: owner.account,
    });
    await assert.rejects(
      rebalancer.write.executeAddMarket([MARKET_C], { account: owner.account }),
      /TimelockNotElapsed/,
    );

    await networkHelpers.time.increase(48 * 3600);
    await rebalancer.write.executeAddMarket([MARKET_C], {
      account: owner.account,
    });
    await rebalancer.write.executeAddMarket([MARKET_USDC_IDLE], {
      account: owner.account,
    });
    assert.equal(await rebalancer.read.isActiveMarket([MARKET_USDC_IDLE]), true);

    const tsAfter = BigInt(await networkHelpers.time.latest());
    await rebalancer.write.rebalance(
      [
        {
          user: user1.account.address,
          fromMarketId: MARKET_A,
          toMarketId: MARKET_C,
          assets: 1_000_000_000n,
          shares: 0n,
          minSharesOut: 1n,
          expectedVersion: 1,
          expectedNonce: 0n,
          deadline: tsAfter + 600n,
        },
      ],
      { account: keeper.account },
    );

    // Instant emergency disable deposits on Market C (callable by SENTINEL_ROLE too!)
    await rebalancer.write.disableMarketDeposits([MARKET_C], {
      account: keeper.account,
    });
    const isActiveC = await rebalancer.read.isActiveMarket([MARKET_C]);
    assert.equal(isActiveC, false);
    const [sharesInC] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_C, user1.account.address],
    });
    assert.ok(sharesInC > 0n);

    // Evacuation OUT of WithdrawOnly Market C to Market B succeeds immediately
    // (fee-free AND bypassing user1's active 24h cooldown!)
    const balBeforeEvac = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [rebalancer.address],
    });
    const tsEvac = BigInt(await networkHelpers.time.latest());
    await rebalancer.write.rebalance(
      [
        {
          user: user1.account.address,
          fromMarketId: MARKET_C,
          toMarketId: MARKET_B,
          assets: 0n,
          shares: sharesInC,
          minSharesOut: 1n,
          expectedVersion: 1,
          expectedNonce: 1n,
          deadline: tsEvac + 600n,
        },
      ],
      { account: keeper.account },
    );
    const balAfterEvac = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [rebalancer.address],
    });
    assert.equal(balAfterEvac, balBeforeEvac, "WithdrawOnly evacuation must be fee-free");
    const [sharesAfterEvac] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_C, user1.account.address],
    });
    assert.equal(sharesAfterEvac, 0n);
  });

  it("isolates batch failures, allows direct Morpho exit when paused, and blocks rebalance after revoke", async () => {
    const { rebalancer } = await networkHelpers.loadFixture(deployForkFixture);

    // Both users enable config, but ONLY user1 authorizes rebalancer on Morpho (user2 revokes / lacks auth)
    await user1.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "setAuthorization",
      args: [rebalancer.address, true],
    });
    await rebalancer.write.setConfig([true, 5, 0, 50_000_000n], {
      account: user1.account,
    });
    await rebalancer.write.setConfig([true, 5, 0, 50_000_000n], {
      account: user2.account,
    });

    const [s1] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_A, user1.account.address],
    });
    const [s2] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_A, user2.account.address],
    });

    const ts = BigInt(await networkHelpers.time.latest());
    await rebalancer.write.rebalanceBatch(
      [
        [
          {
            user: user1.account.address,
            fromMarketId: MARKET_A,
            toMarketId: MARKET_B,
            assets: 0n,
            shares: s1,
            minSharesOut: 1n,
            expectedVersion: 1,
            expectedNonce: 0n,
            deadline: ts + 600n,
          },
          {
            user: user2.account.address,
            fromMarketId: MARKET_A,
            toMarketId: MARKET_B,
            assets: 0n,
            shares: s2,
            minSharesOut: 1n,
            expectedVersion: 1,
            expectedNonce: 0n,
            deadline: ts + 600n,
          },
        ],
      ],
      { account: keeper.account },
    );

    const [u1SharesB] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_B, user1.account.address],
    });
    const [u2SharesA] = await publicClient.readContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "position",
      args: [MARKET_A, user2.account.address],
    });
    assert.ok(u1SharesB > 0n, "User1 must succeed in batch");
    assert.equal(u2SharesA, s2, "User2 must remain untouched in batch");

    // Pause Morfa entirely (service offline): User1 exits directly via Morpho Blue!
    await rebalancer.write.pause({ account: owner.account });
    const paramsB = await getMarketParams(MARKET_B);
    const walletUsdcBefore = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [user1.account.address],
    });

    await user1.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "withdraw",
      args: [
        paramsB,
        0n,
        u1SharesB,
        user1.account.address,
        user1.account.address,
      ],
    });

    const walletUsdcAfter = await publicClient.readContract({
      address: USDC,
      abi: ERC20_ABI,
      functionName: "balanceOf",
      args: [user1.account.address],
    });
    // 10,000 USDC minus 5 bps fee (5 USDC) = ~9,995 USDC returned directly to user1
    assert.ok(walletUsdcAfter - walletUsdcBefore >= 9_994_999_000n);

    // Unpause, user1 revokes authorization directly on Morpho -> next keeper attempt fails
    await rebalancer.write.unpause({ account: owner.account });
    await user1.writeContract({
      address: MORPHO_BLUE,
      abi: MORPHO_ABI,
      functionName: "setAuthorization",
      args: [rebalancer.address, false],
    });

    const tsRevoked = BigInt(await networkHelpers.time.latest());
    await assert.rejects(
      rebalancer.write.rebalance(
        [
          {
            user: user1.account.address,
            fromMarketId: MARKET_B,
            toMarketId: MARKET_A,
            assets: 100_000_000n,
            shares: 0n,
            minSharesOut: 1n,
            expectedVersion: 1,
            expectedNonce: 1n,
            deadline: tsRevoked + 600n,
          },
        ],
        { account: keeper.account },
      ),
      /MorphoNotAuthorized/,
    );
  });
});
