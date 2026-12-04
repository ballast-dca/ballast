# Ballast v2: one brain per asset, a vault for anyone

Status: in development on the `v2` branch. Nothing here is deployed or audited.

## Ballast holds no user funds (Dec 3, 2026)

v2's hub is now `PlanHub` (`src/v2/PlanHub.sol`). A plan is a set of rules, not an account: the owner's USDC stays
in the owner's wallet. When plans are due, one atomic batch sizes each plan with its own dial and monthly cap, pulls
exactly that buy from each owner's wallet (within the owner's allowance), swaps the total once (Chainlink and
sequencer guards), sends each plan's share of the asset straight to its payout address and the fees straight to
the treasury. If anything fails, every pull reverts with it: nothing is taken. Between transactions the hub's
token balances are zero; tests assert it after every batch, including a fuzz test and the live-pool fork tests.

- What a bug or a bad brain can still do: mis-size a buy inside a plan's own dial maximum and monthly cap, paid
  from the owner's wallet up to the allowance the owner granted. A monthly cap is required on every plan.
- What it cannot do: take funds that are not in flight. There are no deposits and no withdrawals to attack.
- A failed pull (allowance revoked, wallet empty) skips only that plan's period (`Unfunded`), never the batch.
- Gas: about 112k per plan on the live Base pools (pull, sizing, share of the swap, payout); batches are capped at
  15 plans (1.69M gas measured), under the ~1.87M a 2M callback leaves after the proxy.
- The custodial `VaultHub` described in parts of this document is superseded. It remains only because it is the
  hub deployed on Base Sepolia on Dec 3, 2026; where the text below talks about vault balances, deposits or
  withdrawals, read it as history.

## Goals

1. Anyone opens a personal plan in one transaction on Base, with no Reactive wallet and no REACT.
2. One brain per asset on Reactive computes the market state once for everyone.
3. Every plan is fully configurable: amount, cadence, monthly cap, mode, and the dial itself.
4. Many assets: any token with a Chainlink USD feed on Base and a deep Uniswap v3 pool.
5. Institutional readiness: separated roles, transparent fees, exact accounting, a pause.

## Principles

**Security first, with Reactive as the guard.** Reactive decides in about a second and our first mainnet
loop crossed two chains in about 3 seconds. That speed is used for protection, not just convenience:

- Per-asset circuit breakers. Each asset's brain follows its Chainlink price (see Price samples below). If the
  price moves further than `jumpBps` (default 15%) between samples it calls `tripBreaker` and that asset stops
  trading; only the guardian or admin resets it. Other assets keep running. With the default hub samples the
  breaker reacts at the round after the move (about 2.2 hours apart); an asset that needs it within seconds can
  also subscribe to its feed directly. Every swap is guarded at execution time on Base either way: it carries a
  minimum out derived from the live Chainlink price, so a pool pushed away from the oracle reverts the batch and
  charges nothing. Watching the pool from Reactive would mean reacting to every Swap event on a busy pool, and
  each reaction is billed.
- Batch keys include the brain's address, so a replacement brain that restarts its round numbers is never
  mistaken for a duplicate.
- Funds only ever leave a vault to its payout address. Changing it takes 48 hours and can be cancelled, so a
  stolen key cannot drain a plan faster than its owner (or an alert on `PayoutRequested`) can react.
- No admin path to vault funds. The admin lists assets, sets a capped fee and batch size, and pauses; no
  function moves a vault's balance except its owner's withdrawal. Withdrawals work while paused.
- Every brain is confined to its own asset: the hub checks the network-injected sender against that asset's
  registered brain, on top of the callback proxy check.
- Defense in depth: Chainlink-guarded swaps, stale-oracle skips, atomic batches, caps, a fuzzed accounting
  invariant, timelocked admin changes (`AdminTimelock`); then an audit and a bug bounty.

**Privacy, stated honestly.** Balances on a public EVM chain are public; no contract changes that. What
Ballast does: pooled swaps, so the market sees one aggregate trade per batch instead of each plan's buy
(no copy-trading or front-running of individual plans); payout addresses that need not be the owner's
main wallet; an app with no accounts, email or trackers. Later: entry and exit through privacy protocols
where available, and research into confidential accounting for institutions.

**Speed where it matters.** A new vault's first buy follows its `VaultCreated` event within seconds;
Shield exits and breakers fire on the price update that triggers them, not at the next scheduled run.
Reactive is only as current as the feeds it reads and the origin chain's finality, and we say so.

**Built to scale.** One hub for many assets, one brain per asset, packed storage (about 35k gas per vault
in a 40-vault batch on the live pools), and batches that continue themselves through events.

## Contracts

```
Reactive Network                         Base
----------------                         ----
BallastBrainV2 (one per asset)  --cb-->  VaultHub
  - Chainlink feed: 200-day EMA,           - assets (token, pool, oracle)
    trend, distance from average           - vaults (owner, plan, balances)
  - Cron10000: "execute asset X"           - pooled swaps, pro rata split
  - VaultHub events:                       - fees in USDC
    VaultCreated -> serve now               - roles: admin, guardian
    BatchDone(more) -> next batch
```

### VaultHub (Base)

One contract holds every vault as an account with its own USDC and asset balances. There are
no shares: a vault's balances are plain numbers, so the core invariant is simple and checkable:

    sum(vault.usdc) + feesAccrued == USDC held by the hub
    sum(vault.asset[a]) == asset a held by the hub, for every listed asset

A vault has an owner, one asset, an amount per period (USDC), an interval, a next-due time,
a monthly cap, a mode, a paused flag, and its dial parameters:

- `perPct`: extra multiplier per 1% below the 200-day average, in hundredths (default 5, so +0.05x per 1%).
- `maxMult`: the multiplier ceiling, in hundredths (default 300 = 3x, at most 500).
- `overheat`: percent above the average where buying starts to shrink (default 30%), floor 0.5x.

Modes: **Accumulate** (always buy, sized by the dial) and **Gated** (buy only while the trend
is up; a skipped period keeps its USDC in the vault). Trend exits back to USDC are a later
addition.

The multiplier is computed on Base, per vault, from the distance the brain sends. So one
brain serves vaults with different dials.

### Execution: one callback, many vaults, one swap

`execute(rc, assetId, round, distanceBps, trendUp, cursor)` arrives from the asset's brain
through Reactive's callback proxy. It runs the batch in a self-call, so the batch is atomic:

1. Walk the asset's vaults from `cursor`, at most `batchSize` of them.
2. For each due, active vault: size the buy (amount x dial, Gated skips in a downtrend,
   monthly cap, available USDC), take the protocol fee, schedule the next due time.
3. One swap for the batch total on the asset's pool, guarded by the Chainlink price
   (stale oracle or excess slippage reverts the whole batch: nothing is charged, every vault
   stays due, the next tick retries).
4. Split the output pro rata to the vaults that bought; rounding dust goes to the last one,
   so balances always sum exactly.
5. Emit `Bought` per vault and `BatchDone(assetId, round, nextCursor, more)`.

The brain subscribes to `BatchDone` and, when `more` is true, requests the next batch at
`nextCursor`. No keeper, no off-chain queue: Reactive continues the work by reacting to the
hub's own events. Each `(asset, round, cursor)` runs at most once.

### Discovery

The brain also subscribes to `VaultCreated`. A new vault gets its first buy at once instead of
waiting for the next cron tick: the brain counts its asset's vaults, so it knows the new vault's
position and requests one batch starting there. That is the "Reactive finds it from the event" step.
Fast rounds are rate limited (`fastGap`, default 60 s); a vault created inside the gap is covered
by the batch already on its way or by the next tick.

### BallastBrainV2 (Reactive)

`src/v2/BallastBrainV2.sol`, one per asset. Subscriptions:

- Cron10000: start a scheduled round (`roundGap` sets a minimum spacing; 0 means every tick).
- VaultHub `VaultCreated` filtered by asset in topic3; `BatchDone`, `Skipped` and `BreakerReset`
  filtered by asset in topic1. The brain checks the asset topic again before acting.
- Optional: Chainlink `AnswerUpdated` on the feed's aggregator (`setFeed`), off by default.

### Price samples

Every `BatchDone` and `Skipped` carries the asset's Chainlink price and its `updatedAt`, read by the hub
through the feed's proxy. The brain keeps its market state from these samples: the first sample of a new
UTC day closes the previous day at the last price seen, and samples no newer than the last are ignored.
Rounds run on every cron tick even when no vault is due, so the samples keep coming.

Why not subscribe to the feed directly (v1 does):

- Cost. Each feed update is a billed reaction. On Nov 30, 2026 the BTC/USD feed on Base updated 76 times in
  two hours (Base now makes a block every 0.2 s), about 10.7 REACT a day for one brain; v1 averaged about
  3.3 REACT a day over four days. Samples from round events cost about 0.38 REACT a day per asset
  (`estimate_cost`: 11 cron ticks and about 13 hub events, 0.016 REACT per reaction).
- Reliability. Feed proxies emit no events; only the aggregator behind them does, and Chainlink replaces
  aggregators (both feeds below are in phase 3). A brain subscribed to an aggregator goes quiet at the next
  swap with no error. The hub reads the proxy, which always points at the current aggregator.

The trade-off is resolution: one sample per round instead of every update, so daily closes are the last
round's price before midnight UTC (at most about 2.2 hours old) and the jump breaker sees moves between rounds.

A scheduled round snapshots the distance and trend once, so every batch of the round uses the same
market state. `BatchDone(more)` continues it; `Skipped` (paused, breaker, failed swap) ends it and
the next tick retries with every vault still due. If the hub never answers (a lost or unpaid
callback), the round is abandoned after `stallAfter` (default 6 h) and a fresh one starts.

The brain never holds funds or sizes a buy; each vault's dial, cap and cadence are applied on Base.

Callbacks are billed to the recipient on Base in ETH, not to the brain: the hub pays about
0.00001 ETH per batch (about 0.00013 ETH a day per asset) from its callback reserves, and a reverted or
skipped callback is still billed. The hub's deployer funds it; the fee module should top it up later.

Known cost: a scheduled round walks every vault of the asset, due or not. That is cheap at hundreds
of vaults; at larger scale the hub should keep a due-time index so rounds touch only due vaults.

### Fees and REACT

A protocol fee in basis points (at most 0.5%, default 0.1%) is taken from each buy in USDC and
accrued in the hub. A fee module swaps accrued USDC into REACT on the Base REACT/USDC pool and
bridges it to the brains' reserves, so usage turns into REACT bought on the market. The fee
module is separate from the hub and comes after the core is audited.

### Roles

- **admin**: lists assets and their brains, sets fees, batch size and the guardian, sweeps accrued fees. In
  production this is `AdminTimelock` (`src/v2/AdminTimelock.sol`): a Safe multisig queues each change in public,
  it waits at least 48 hours (the delay itself and the proposer can only change through the same delay), then
  anyone can run it within 14 days. The guardian can cancel anything queued, so vault owners always see an admin
  change coming and can withdraw first. A guardian key that is compromised can pause, reset a breaker or cancel
  queued changes, but never move funds or change the plan rules.
- **guardian**: can pause execution and reset breakers, never move funds.
- **asset brain** (a reactive contract): can execute batches and trip the breaker for its own asset only.
- **vault owner**: the only one who can change a plan or withdraw from it. Anyone can deposit USDC into a vault (gift plans).

Withdrawals work even while execution is paused.

## Live on testnet (Dec 3, 2026 UTC)

BallastBrainV2 on Reactive Lasna, VaultHub on Base Sepolia with test tokens and a pool that fills at the live
Chainlink BTC/USD price on Base Sepolia (`script/v2/deploy_testnet.sh`, optimized `v2` build profile).

- BallastBrainV2 (Lasna): `0x6A72B29fb883c68dAaf4b22E576F2664b47401a3`
- VaultHub (Base Sepolia): `0xb87d5B69ad36e0E2Bd60b92EeeEd835216473d36`

The first vault's loop, from block timestamps:

1. Vault opened, `VaultCreated` on Base Sepolia, 02:45:56 UTC:
   [`0x882ea597...8cba`](https://sepolia.basescan.org/tx/0x882ea5974a3f62f39f974d3f39db65b5ed60046e6effd612894d56664a118cba)
2. The brain reacts on Lasna in the same second and requests a batch starting at that vault:
   [`0x180f8853...d31a`](https://lasna.reactscan.net/tx/0x180f88535b8e7fe9560589eedf15d2c195a8c0804c4e003d043433530b88d31a)
3. First buy on Base Sepolia **2 seconds** after the vault opened: 20 tUSDC (2x the 10 base, BTC about 20% under
   its 200-day average) for 0.00033663 tBTC, `BatchDone` in
   [`0xe89fd12d...2202`](https://sepolia.basescan.org/tx/0xe89fd12d59902719addef7a2a5057920e1833937c572628ebf6832af2a0c2202)

## Trust and failure review (Dec 1, 2026)

Who can do what, and what the worst case is:

- **Vault owner:** changes their own plan, withdraws to their payout address (48 h to change it).
- **Admin (AdminTimelock, a Safe proposing):** lists assets, swaps a brain, sets fee (max 0.5%), opening fee
  (max 5 USDC), batch size (max 45), slippage (max 1%), sequencer feed, roles. Every change waits 48 h in public. No function moves vault funds;
  `sweepFees` only touches accrued fees. Roles can never be set to zero.
- **Guardian:** pause, reset a breaker, cancel queued admin changes (but not changes to who governs). Worst case: stops buying. Withdrawals keep
  working while paused.
- **Asset brain (Reactive):** triggers batches and trips its asset's breaker. A wrong or malicious brain can only
  mis-size buys inside each vault's own limits (its `maxMult`, monthly cap and due time); every swap is still
  checked against the live Chainlink price, so it cannot buy at a bad price or take funds.
- **Brain owner key (on Reactive):** seeds the market state once (it cannot be reseeded), sets the breaker
  threshold within 5% to 50% (it cannot be switched off), gas limits above Reactive's floor, round timing,
  the optional feed, pause. Worst case: a stopped or mis-sized brain, bounded as above. This key is not behind the
  timelock; it should be a hardware wallet, and a production brain should be redeployed with no owner powers
  beyond pause once parameters settle.
- **Reactive Network:** delivers callbacks through its proxy on Base, which injects the requesting brain's address.
  If Reactive stops, Ballast stops buying; funds stay in the hub and remain withdrawable. Nothing depends on an
  off-chain server or keeper.
- **Chainlink:** the price guard on every swap (max 2 h old) plus the L2 sequencer uptime feed: no swaps while
  Base's sequencer is down or within an hour of it restarting (`setSequencerFeed`, live feed
  `0xBCF85224fc0756B9Fa45aA7892530B47e10b6433`, checked in the fork tests).
- **Uniswap pools:** a pool pushed away from Chainlink makes the swap revert; the batch charges nothing and retries.

Interoperability: Reactive delivers callbacks to Ethereum, Arbitrum, Base, BNB Chain, Avalanche, HyperEVM,
Unichain and Robinhood Chain (registry read Nov 30, 2026). The same hub can be deployed on any of them that has
native USDC, Chainlink feeds and deep pools; each deployment gets its own brains, all on Reactive. A brain is cheap
(about 0.38 REACT a day), so more chains and assets mean more REACT consumed, not more servers.

## Second internal review: the no-custody PlanHub (Dec 3, 2026)

A fresh adversarial review of `PlanHub` and `MarketMoodLite`, written after the first audit. No way was found
for an attacker, a payout address, a pool callback or the timelocked admin to take user funds. Findings were
proved with forge tests; the fixed hub is redeployed on Base Sepolia with a new brain on Lasna, and the tests
are now regressions (`test/v2/AdversarialReview.t.sol`).

- **High, fixed: one plan could stall every plan of its asset.** A batch is atomic, so a plan that can never
  be filled (too large for the pool's slippage guard, or paying out to an address the token refuses) failed
  its whole batch every round without being charged, and the brain ended the round on that failure. Now a
  failed batch emits `BatchFailed` and a `BatchDone` that moves the round on, a payout that cannot receive is
  paid to the plan's owner instead (`PayoutRedirected`), and the guardian can quarantine a plan
  (`setPlanQuarantined`): it is never pulled from and its owner keeps every cent. Live-pool gas: 113k a plan.
- **Medium, open: the plan list only grows.** Paused and abandoned plans are still walked every round. The
  create fee limits spam; the due-time index on the roadmap removes the cost.
- **Low, documented: the cap is per fixed 30-day window,** so up to 2x the cap can be pulled across a window
  boundary. **Low, documented: the 48-hour payout delay is a convenience,** since a key holder can open a new
  plan instead. **Low, fixed: the hub itself can no longer be a payout.**
- **Low, documented (MarketMoodLite, mainnet):** an update with a day far in the future would freeze later
  updates. The live brain derives the day from block time, so it does not send one.
  Update Dec 4: no update reaches MarketMoodLite at all. Replaying the brain's 200k-gas delivery on Base shows
  the callback proxy reverting `InsufficientGas(115093, 133409)` before it calls the recipient: the proxy
  needs about 133k available at its own check, so any callback needs a limit of roughly 220k or more. v2's
  floors (1M, 250k) clear it; v1's constant 200k cannot be changed without a new brain.
  For v1 we added `MoodRelay` instead of redeploying: a reactive contract that subscribes to the brain's
  `DailyClose` on Reactive itself and re-sends `setMood` at 400k to a MarketMoodLite that accepts only it.

## Internal audit (Dec 1, 2026)

An internal adversarial review, not a substitute for an external audit. Every finding below was proved with a
forge test before the fix, and each has a regression test now (`test/v2/AuditFixes.t.sol`).

- **High, fixed: one vault could halt an asset.** A plan with an enormous `interval` made the next-due addition
  overflow, so every batch containing it reverted and every round restarted at it. Intervals are now capped at
  365 days and the schedule math runs in uint256.
- **Medium, fixed: free empty-vault spam.** Vaults cost nothing to open and were written every round even when
  empty, adding callbacks billed to the hub and reactions billed to the brain. Opening a vault now costs a fee
  (default 1 USDC, at most 5, paid into protocol fees), and empty vaults are skipped with one storage read:
  a batch of 40 empty vaults fell from 782k to 280k gas. Remaining: a due-time index so rounds skip them entirely.
- **Medium, reduced: front-running the pooled swap.** Slippage is capped at 1% (was 3%); list assets at 30 to 50
  bps. Remaining: an oracle-derived price limit on the swap, which needs partial-fill accounting.
- **Medium, fixed: the timelock guardian could veto its own replacement.** Calls that change who governs (anything
  on the timelock itself, and `setRoles` on the hub) can no longer be cancelled by the guardian.
- **Low, fixed: the swap callback paid whatever the pool asked.** It now pays exactly the batch's USDC, only when
  the asset side flows out, and the output is measured from the hub's balance rather than taken from the pool.
- **Low, fixed: decimals and token order were assumed.** `listAsset` now requires an 8-decimal feed, the token's
  real decimals and the pool's actual token order.
- **Info, fixed:** batch size capped at 45 (about 1.67M gas at the 37k per vault measured on the live pools);
  a malformed oracle reply cannot revert a round; several missed days each get a daily close (up to 14);
  `coverDebt` and `withdrawEth` for the hub's callback ETH; the timelock rejects a mismatched `msg.value`.

## Measured on a Base fork (Nov 29, 2026)

- Live cbBTC/USDC 0.05% pool: a batch filled at about 0.14% over the Chainlink price, pool fee included.
- Live WETH/USDC 0.05% pool (asset is token0): filled within about 0.04% of Chainlink.
- Gas: after packing (balances in one slot, one fee write per batch), a 40-vault batch used 1.40M gas,
  about 35k per vault including its share of the swap (the first version used 85k per vault). The callback
  gas limit Reactive allows on Base decides the final batch size.

## Build order

1. VaultHub with mock pool and oracle tests, fuzzed invariants. (done)
2. Fork tests against the real cbBTC/USDC and WETH/USDC pools and Chainlink feeds on Base. (done)
3. BallastBrainV2 on Reactive. (written; loop tests run brain, callback proxy and hub together;
   `check_rc_source` clean; live on Lasna and Base Sepolia since Dec 3, 2026, first loop 2 seconds)
4. Dashboard v2: `docs/plan.html`, a plan builder that replays the exact hub and brain rules on daily
   closes since 2019 against plain DCA, and builds the approve and `createVault` calldata (checked byte for
   byte against `cast`). The create button stays off until the hub address is filled in. (built)
5. Timelocked admin. (built; 9 tests drive the real hub through it)
6. Fee module, then audit.

## Verified inputs (Nov 29, 2026, read on-chain)

- Chainlink BTC/USD on Base, proxy (what the hub reads): `0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F`,
  8 decimals; aggregator in phase 3 (what emits `AnswerUpdated`): `0xe5ec87a39445b8D5b751b116802A53C5ae7e9Df1`.
- Chainlink ETH/USD on Base, proxy: `0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70`, 8 decimals; aggregator in
  phase 3: `0x05c84a58FE042275b37db038bAAcD15F410c7bB0`.
- Callback overhead: the Base proxy keeps about 130k gas of each callback's limit (traced on mainnet,
  Dec 2, 2026), so the 2M default leaves about 1.87M for a batch (a 40-vault batch uses about 1.5M). The loop
  tests now deliver every callback with this overhead removed. Lesson from v1: its daily MarketMood callback
  asked for 200k, about 42k reached the contract, and the ~210k `setMood` never landed; the weekly buy (600k)
  works. v2's gas limits have floors (1M for batches, 250k for the breaker) so this cannot recur.
- Uniswap v3 cbBTC/USDC 0.05%: `0xfBB6Eed8e7aa03B138556eeDaF5D271A5E1e43ef` (USDC is token0).
- Uniswap v3 WETH/USDC 0.05%: `0xd0b53D9277642d899DF5C87A3966A349A798F224`; 0.3%: `0x6c561B446416E1A00E8E93E221854d6eA4171372` (WETH is token0).
