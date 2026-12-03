# Ballast roadmap: from buildathon entry to a DeFi app for users and institutions

Written Dec 3, 2026. Starting point: v1 live on Reactive mainnet and Base; v2 (shared brain per asset, vaults
for anyone) live on Lasna and Base Sepolia, internally reviewed, not externally audited. Gaps: vaults do not
refill themselves, nothing sells yet, one asset on one chain, no external audit, no legal entity.

## Phase 0: judging (to Dec 5, 2026)

- Verify v1's second weekly buy; add it to the README and the DoraHacks update.
- Keep the v1 brain and the v2 testnet brain funded.
- If Ballast wins: the planned reveal, a legal entity, this roadmap announced.

## Phase 1: v2 safe enough for real money (about 6 to 10 weeks)

0. **No custody (built Dec 3, 2026, `PlanHub`):** Ballast holds no user funds. Each buy is pulled from the owner's
   wallet at buy time and the asset is paid straight back, in one atomic batch; the hub ends every batch empty.
   This replaces vault deposits and makes the automatic top-ups below the only funding path.
1. Automatic top-ups: a vault pulls USDC from its owner's wallet each period, within the owner's allowance and the
   vault's monthly cap. A failed pull skips the period instead of reverting the batch.
   **Built Dec 3, 2026** (`setTopUp`, 6 tests in `test/v2/TopUp.t.sol`): pulls exactly the shortfall at buy time,
   requires a monthly cap, a revoked allowance skips only that vault, about 500 gas per vault when unused.
2. Due-time index, so rounds only touch due vaults (removes the remaining spam and gas cost).
3. Oracle-derived price limit on every swap, with partial-fill accounting.
4. Exits: trend exit (v1's Shield, pooled) and an optional take-profit (the dial in reverse).
5. An ETH brain next to BTC.
6. Code freeze, external audit (quotes from two or three firms), internal review rerun after every change,
   bug bounty after the audit.
7. Admin: AdminTimelock with a 2-of-3 Safe as proposer and a separate hardware-wallet guardian.
8. Capped mainnet beta (for example $1,000 per vault, $50,000 per asset at first), raised as weeks pass without
   incidents; alerts on breaker trips, low reserves, failed batches and payout-address changes.

## Phase 2: a consumer app people keep (parallel, about 2 to 3 months)

1. One-tap start: Coinbase Smart Wallet or passkeys, a paymaster for the first vault, Coinbase Onramp.
2. One screen per plan: what it bought and why, next buy, average cost against plain DCA, runway.
3. Notifications: each buy, low balance, breaker, payout-address change.
4. Portfolio vaults (for example 60% BTC, 40% ETH), each slice sized by its own brain.
5. Cost-basis CSV per lot.
6. Keep the plan builder honest: cheaper per coin, more cash in crashes.

## Phase 3: institutions (about 3 to 6 months after the beta)

1. Roles per vault: owner (withdraws to its payout address only), operator (edits plans, cannot withdraw),
   viewer (read-only). All work with a Safe.
2. Separate permissioned hubs with an allowlist for an institution; the public hub stays permissionless; both use
   the same brains.
3. Execution for size: TWAP slicing on the brain's cron (each slice checked against Chainlink), routing across
   pools and aggregators, fills reported against Chainlink and TWAP.
4. Reporting: NAV per vault, every lot with fees and slippage, monthly statements, an export API.
5. Lead use cases: DAO and company treasuries accumulating BTC or ETH by rule; gradual selling of unlocked or
   treasury tokens over weeks; funds with a published, auditable, on-chain mandate.
6. Custody through custodians' smart-contract wallets (Safe-based or MPC); Ballast never takes custody.
7. Contracts stay non-custodial; the institutional front end adds identity checks and terms through the
   operating entity, after legal advice.

## Phase 4: protocol and REACT

1. Fee module: protocol fees buy REACT on the market and fund the brains' reserves. First verify where REACT
   trades and how deep it is. Publish "REACT bought"; do not overstate the burn.
2. Market signals as a public good: a working MarketMood v2 (distance, trend, dial per asset) other protocols can
   read or subscribe to through Reactive.
3. More chains: the same hub on Arbitrum, Unichain or other chains Reactive serves; about 0.38 REACT a day per
   brain.
4. Governance later; until then parameters stay under the timelock and the Safe.

## Business and operations

- Revenue: 0.1% of each buy; an institutional tier (annual fee per permissioned hub, or basis points on assets).
  Illustration only: $10M bought a month at 0.1% is $10,000 a month.
- Funding: Reactive ecosystem grants, Base builder grants and Optimism retro funding, the prize if won, later a
  small seed round once there is usage.
- Team: founder (product, operations), a part-time Solidity engineer or second auditor, a front-end developer
  for Phase 2, legal counsel for the entity and terms.
- Identity: anonymous until a win, then the planned reveal and the entity; from then on the founder's Reactive
  articles disclose the Ballast involvement.
- Operations: public status page (the explorer), on-call checklist for breaker trips, reserve top-ups, a written
  incident playbook.

## Milestones

- Dec 2026: judging done, v1 still running (weekly loops in the explorer).
- Jan 2027: v2 feature-complete: top-ups, due index, price limit, exits, ETH (tests, second internal review).
- Feb 2027: external audit and fixes (published report).
- Mar 2027: capped mainnet beta (explorer stats, no incidents).
- Q2 2027: consumer app: smart wallet, notifications, portfolios (users retained after 90 days).
- Q3 2027: institutional pilot: one treasury or DAO, permissioned hub, TWAP (signed pilot, monthly reports).

## Main risks

- Smart-contract risk: audit, caps, bounty, breakers, timelock.
- Reactive dependency: if Reactive stops, buying stops and funds stay withdrawable; monitor and keep reserves.
- Oracle and liquidity risk: Chainlink and sequencer guards, deep pools only, TWAP for size.
- Regulatory risk: non-custodial design, legal review before institutional marketing.
- Demand risk: DCA is crowded; the edge is the provable dial, keeperless execution and honesty about trade-offs.
