# Ballast v2: one brain per asset, a vault for anyone

Status: in development on the `v2` branch. Nothing here is deployed or audited.

## Goals

1. Anyone opens a personal plan in one transaction on Base, with no Reactive wallet and no REACT.
2. One brain per asset on Reactive computes the market state once for everyone.
3. Every plan is fully configurable: amount, cadence, monthly cap, mode, and the dial itself.
4. Many assets: any token with a Chainlink USD feed on Base and a deep Uniswap v3 pool.
5. Institutional readiness: separated roles, transparent fees, exact accounting, a pause.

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

The brain also subscribes to `VaultCreated`. A new vault gets its first buy at once (the
brain requests an execution for that asset) instead of waiting for the next cron tick. That is
the "Reactive finds it from the event" step.

### Fees and REACT

A protocol fee in basis points (at most 0.5%, default 0.1%) is taken from each buy in USDC and
accrued in the hub. A fee module swaps accrued USDC into REACT on the Base REACT/USDC pool and
bridges it to the brains' reserves, so usage turns into REACT bought on the market. The fee
module is separate from the hub and comes after the core is audited.

### Roles

- **admin**: lists assets, sets fees, batch size and the guardian, sweeps fees. A Safe multisig in production.
- **guardian**: can pause execution, never move funds.
- **vault owner**: the only one who can change a plan or withdraw from it. Anyone can deposit USDC into a vault (gift plans).

Withdrawals work even while execution is paused.

## Measured on a Base fork (Nov 29, 2026)

- Live cbBTC/USDC 0.05% pool: a batch filled at about 0.14% over the Chainlink price, pool fee included.
- Live WETH/USDC 0.05% pool (asset is token0): filled within about 0.04% of Chainlink.
- Gas: about 85k per vault plus one swap; the default batch of 20 vaults used 1.70M gas. Storage packing
  (USDC and asset balances in one slot) is the next optimization; the callback gas limit Reactive allows
  on Base decides the final batch size.

## Build order

1. VaultHub with mock pool and oracle tests, fuzzed invariants. (done)
2. Fork tests against the real cbBTC/USDC and WETH/USDC pools and Chainlink feeds on Base. (done)
3. BallastBrainV2 on Reactive (plan with Reactive MCP, `check_rc_source`), testnet end to end.
4. Dashboard v2: create a vault, plan builder with a backtest preview.
5. Fee module, then audit.

## Verified inputs (Nov 29, 2026, read on-chain)

- Chainlink BTC/USD on Base: `0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F`, 8 decimals.
- Chainlink ETH/USD on Base: `0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70`, 8 decimals.
- Uniswap v3 cbBTC/USDC 0.05%: `0xfBB6Eed8e7aa03B138556eeDaF5D271A5E1e43ef` (USDC is token0).
- Uniswap v3 WETH/USDC 0.05%: `0xd0b53D9277642d899DF5C87A3966A349A798F224`; 0.3%: `0x6c561B446416E1A00E8E93E221854d6eA4171372` (WETH is token0).
