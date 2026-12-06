# Security Reviews & Automated Scan Reports

## AuditAgent Automated Scan #3 (December 6, 2026)

- **Report:** [`auditagent-scan-3-2026-12-06.pdf`](./auditagent-scan-3-2026-12-06.pdf)
- **Scope:** `contracts/MorfaRebalancer.sol` (`solc v0.8.28`, `evmVersion: cancun`, `optimizer.runs: 1000`)
- **Deployed Mainnet Contract:** [`0x2135195643CCC32513Da3baDC6394FbaB8Fb9cfA`](https://etherscan.io/address/0x2135195643CCC32513Da3baDC6394FbaB8Fb9cfA#code) (verified on Etherscan V2 and Sourcify `exact_match`)
- **Findings Summary:** `0 High`, `1 Medium (Acknowledged)`, `0 Low`

> **Important Disclosure:** This report was generated automatically by [AuditAgent](https://auditagent.nethermind.io/), an AI-powered automated code scanning tool, and was **not** manually reviewed by Nethermind's security team. It does not constitute a formal manual security audit by Nethermind.

### Finding Disposition

| ID | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| **M-01** | Medium | Target-market guardrails (`MIN_MARKET_SUPPLY`, `MAX_TARGET_UTILIZATION_WAD`) are evaluated on spot Morpho Blue state and can be satisfied with just-in-time liquidity | **Acknowledged (Accepted Design Trade-Off).** Morpho Blue exposes only instantaneous spot market state (no historical TWAP for TVL or utilization). On-chain workarounds such as `lastUpdate < block.timestamp` break multi-user `rebalanceBatch` into the same target market and open trivial permissionless DoS via `Morpho.accrueInterest()`, while `tx.origin` checks are bypassed by EIP-7702 and multi-tx bundles. Even with a compromised keeper key, 100% of user principal remains in the user's own Morpho Blue position inside an admin-allowlisted `Active` market within user-configured limits (`maxFeeBps`, `cooldown`, `periodFeeCap`, `nonce`, `configVersion`). Honest keeper txs are pre-simulated off-chain and submitted via private RPC. |

### Prior Scan Fixes Included in Deployed Bytecode

Issues identified in earlier automated scans (#1 and #2) and Slither `0.11.5` checks were resolved prior to Mainnet deployment and covered by Hardhat 3 unit, fuzz, and Mainnet fork tests:

- Consuming live EIP-712 nonces and rejecting future nonces in `enableWithSig` (`MORPHO.nonce(sender) <= auth.nonce`) while preserving mempool front-run resilience.
- Evaluating `MIN_MARKET_SUPPLY` and `MAX_TARGET_UTILIZATION_WAD` on pre-supply assets (`mB.totalSupplyAssets - netAssets`) rather than post-supply assets.
- Pull-based protocol fees (`claimFees()`) decoupled from rebalance liveness, rejecting `feeRecipient == address(this)`, and adding monotone `reduceFeeBps()`.
- Making `WithdrawOnly` emergency evacuations fee-free (`0 bps`) and cooldown-exempt while refreshing `lastRebalanceAt`.
- Validating initialized Morpho Blue markets via `MORPHO.market(marketId).lastUpdate != 0` (supporting canonical zero-IRM USDC idle markets).
- Lazily anchoring `periodStart` on the first non-zero fee rebalance (zero-wei dust fees do not anchor the 30-day resetting fee period).
