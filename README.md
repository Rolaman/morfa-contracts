# morfa-contracts

Hardhat 3 + `viem` smart contracts project for Morfa (Ethereum Mainnet).

## Contract Scope

- [`contracts/MorfaRebalancer.sol`](./contracts/MorfaRebalancer.sol) — immutable, non-custodial Morpho Blue USDC rebalancer for Mode A (Direct Wallet), built on `@openzeppelin/contracts` (`AccessControlDefaultAdminRules`, `Pausable`, `ReentrancyGuardTransient`, `SafeERC20`, `Math`, `SafeCast`, `Time`, `EnumerableSet`):
  - Single-admin `AccessControlDefaultAdminRules` (`48h` 2-step admin transfer) + `KEEPER_ROLE` + `SENTINEL_ROLE`; immutable `48h` timelock for adding/re-enabling markets, increasing `feeBps` (hard-capped at `100 bps`), and changing `feeRecipient`.
  - Instant emergency controls: `disableMarketDeposits` (`WithdrawOnly`, fee-free evacuation bypassing user cooldown), `pause` (`DEFAULT_ADMIN_ROLE` or `SENTINEL_ROLE`), `unpause` and `reduceFeeBps` (`DEFAULT_ADMIN_ROLE` only).
  - Per-user protections packed in 2 storage slots: `enabled`, `configVersion`, `maxFeeBps`, `cooldown`, `nonce`, and a resetting 30-day `periodFeeCap` whose spent balance is never reset by `setConfig`.
  - `enableWithSig` combining EIP-712 `Morpho.setAuthorizationWithSig` + `setConfig` in 1 transaction (with front-run resilience).
  - Partial (`assets`) and dust-free full (`shares`) rebalances + `rebalanceBatch` with per-user rollback isolation.
  - Immutable on-chain target market guardrails: pre-supply `totalSupplyAssets >= 100,000 USDC`, pre-supply `utilization <= 95%`, virtual-share rounding check (`<= 2 wei`), pull-based protocol fees (`claimFees()` sweeping contract USDC balance to `feeRecipient`), and exact USDC balance conservation (`balance == usdcBefore + fee`).
  - Mode B (Morfa Vault V2) uses official Morpho contracts deployed via `https://curator.morpho.org/vaults/create` rather than custom vault Solidity code.

## Commands

```bash
npm install
npm run build           # Compile contracts (solc 0.8.28, cancun)
npm run typecheck       # Compile + TypeScript check
npm run test:solidity   # Fast Solidity unit + fuzz tests
npm run test:fork       # Ethereum Mainnet fork acceptance tests (block #26555650)
npm test                # Run all Solidity + Mainnet fork tests
npm run sync-abi        # Export typed MorfaRebalancer ABI into ../morfa-shared
```

## Deploying & Verifying (Hardhat 3 Production Profile)

Configure `.env` (see `.env.example`; automatically loaded by `hardhat.config.ts` and verification scripts without overriding shell env vars), run a clean `production` build (`optimizer.runs = 1000`), and validate every starter market + gas estimate with `deploy:dry-run` before broadcasting:

```bash
npm run build:prod
npm run deploy:dry-run
npm run deploy:mainnet
```

`deploy:mainnet` uses `viem.sendDeploymentTransaction` (printing `txHash` immediately before waiting for 2 Mainnet confirmations), asserts every on-chain role/parameter post-deploy, and writes the public deployment manifest to `deployments/mainnet.json`.

Verify deployed bytecode on Etherscan V2 (reads `REBALANCER_ADDRESS` from `.env` or `deployments/mainnet.json`, or export Standard JSON Input for manual upload / Sourcify):

```bash
npm run verify:etherscan
npm run verify:export
```
