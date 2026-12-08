# Integration plan: InstantVault v1 (one pool per event)

What changes outside this repository for the engine (`crisp-instant`), the operator, oracle and a new allocator
(`crisp-trading`) and the console (`crisp-console`) to run on InstantVault v1. Written 8 December 2026 with the
contract; **not built**. The contract is [src/InstantVault.sol](src/InstantVault.sol); what it does is in the
[README](README.md#pools-per-event); the shared spec with the Solana vault is the same (each chain's names differ).
The launch vault keeps running unchanged until the migration ([MIGRATION-V1.md](MIGRATION-V1.md)).

## The one idea

Today the engine caps each race or match with a loss budget it keeps itself (`rules::stake_that_fits`, budgets per
race in the console), and the vault holds one house for everything. In v1 **an event's room on BSC is its pool**:
the allocator funds each event's pool to that event's budget, the vault refuses anything its pool cannot cover
(`HouseShort`) or any order whose event has no open pool (`PoolClosed`, 24), and the engine's own budget check stays as
the first, local refusal. What the engine called "the house" for a trade becomes the trade's event pool.

## crisp-instant (the engine)

1. **Event ids.** A new table `chain_events (id bigserial, event_key text, rail text, boot text, created_ms bigint,
   UNIQUE (event_key, rail, boot))`, the counterpart of `chain_markets`, and a column `chain_markets.event_id`
   (each market belongs to exactly one event). `event_key` is the race or match key the market belongs to (today's
   `race_key` / `match_key`). On BSC the event id is the row number as 32 bytes, as `vault::market_id_hex` does for
   markets (`0x{:064x}`); the Solana rail gives the same row's number as its u64. One event per market is what makes
   the vault's checks meaningful (AUDIT.md V1-05): never move a market to another event.
2. **Outbox rows** (`chain_outbox.payload`, built in `src/vault.rs`): an open's `order` gains `eventId` (before
   `marketId`); every reading in a row gains `eventId`; a settle's and a void's `record` gains `eventId`. Readings are
   still one row per `(market, seq)` in `chain_readings`; the event comes from the market's row, so no reading table
   change is needed.
3. **Room per event.** `house.rs` keeps one mirror per rail today (`POST /v1/chain/house`, the operator's reading of
   `house().free`, minus trades not yet shown locked). Make it one mirror per `(rail, event)`: a new
   `POST /v1/chain/pools` takes the operator's readings `[{eventId, freeCents, lockedCents, openTrades, open, block}]`;
   the unshown-liability logic is the same, keyed by the trade's event. `rules::room_for(budget, realised,
   open_liability, house, price)` keeps its shape: `house` is the trade's event pool. An event with no open pool on
   chain refuses locally (a new engine refusal, e.g. `vault_pool_closed`, shown as "Market paused." like a full house),
   before an order is ever sent. Keep `/v1/chain/house` for the launch vault until the migration ends.
4. **Refusal 24.** `converge.rs` `refusal_name`: grow `NAMES` to 25 with `"PoolClosed"` at 24 (23 `NoTradeSlot` is
   already there). A chain `PoolClosed` is handled like `HouseShort`: `chain_rejected`, stake back, alert (it means the
   engine and the chain disagree about which pools are open).
5. **Exits.** An exit leaves the trades it hands back stale on chain, their locks still in their pools. The engine
   needs no new behaviour for this: it settles or voids those trades as it normally would, the vault skips them
   (`TradeSkipped`, `StaleTrade`, as today) and now also releases their locks (`StaleReleased`). Book `StaleReleased`
   like a void for the pool's room (the lock comes back), and never pay the player again (the exit already did).
6. **Budgets become pool sizes.** `vault_races.budget` (and the per-market budget) is what the allocator funds the
   event's pool to. When the budget changes, the engine asks the allocator to top up or sweep; when an event ends and
   its trades are final, the engine asks it to close the pool (sweeping its fees). Requests go through a new
   allocator outbox (`chain_pool_moves`: event, kind open/fund/sweep/close, amount, status), the same pattern as the
   trade outbox, so a move is never lost and never sent twice.
7. **Tests.** The BSC golden copy (`tests/golden/bsc-rail.json`) gains the event ids; a new DB test for
   `chain_events` and the per-event mirror; `scripts/rails_e2e.sh` checks a closed pool refusing locally and a chain
   `PoolClosed` returning the stake.

## crisp-trading (operator, oracle, allocator)

1. **Signed messages** (`src/instantVault/vault.ts`): the domain version becomes a setting of the vault in use
   (`"3"` for the launch vault, `"1"` for v1) rather than the constant `"3"`. For v1: `TYPES.Order` gains
   `{ name: "eventId", type: "bytes32" }` after `module`; the oracle signs `EventReading` with `Reading` nested
   (`types: { EventReading: [eventId bytes32, reading Reading], Reading: [...] }, primaryType: "EventReading"`);
   `readingDigest(domain, eventId, reading)`; `TradeRecord` gains `eventId`. Check every digest against
   `test/Eip712.t.sol`'s fixtures here (they are alloy-signed), as the launch build was.
2. **ABI** (`vaultAbi.ts`): regenerate from v1's `out/InstantVault.sol/InstantVault.json`. Batches take
   `SignedReading { eventId, reading, signature }`; the trade events carry `eventId` as their third indexed topic
   (`OrderRejected`'s data is unchanged: index, why, code); new events `PoolOpened`, `PoolFunded`, `PoolSwept`,
   `PoolClosed`, `StaleReleased`; `house()` is gone (`treasury()`, `pools(bytes32)`); `Refusal` gains
   `NoTradeSlot: 23, PoolClosed: 24`.
3. **Operator** (`operator.ts`): `houseTick` becomes `poolsTick`: read `pools(eventId)` for every event the engine has
   a market open in (one multicall, as the house read uses Multicall3 today) and post them to `/v1/chain/pools` with
   the block. Batches may mix events freely. Batch gas: keep sizing it from an estimate with headroom, never from gas
   used: the vault refuses to call a module unless the module's whole allowance (200,000 gas) is left, and a settle
   sized from gas used runs short on chain (AUDIT.md V1-07; the testnet rehearsal hit it). Decode `StaleReleased` and
   post it to the engine.
4. **Oracle** (`oracle.ts`): sign each reading as `EventReading(eventId, reading)`, with the event id the engine gives
   in the reading row. Refuse to sign a reading whose market's event differs from one it signed before for that market
   (V1-05: one event per market).
5. **Allocator** (new, `allocatorMain.ts`, its own PM2 process and its own key, like the operator and the oracle):
   reads the engine's `chain_pool_moves`, checks each (whole cents; the event known and on this rail; a fund never past
   the event's budget; a daily cap on the total funded; never a sweep of more than the pool's free money), sends
   `openPool` / `fundPool` / `sweepPool` / `closePool`, and posts the result back. It alerts on every move above a
   threshold (AUDIT.md V1-01). Its key is made in the owner's terminal and stored as the operator's and oracle's are;
   it must never be the operator's or the oracle's key (the vault refuses that anyway).
6. **Settings:** `INSTANT_VAULT_VERSION` (`3` launch, `1` pools), `INSTANT_VAULT_ADDRESS` (the v1 address after the
   migration), `INSTANT_VAULT_ALLOCATOR_*` for the allocator's key and limits. The testnet v1 vault is in
   `deployments/bsc-testnet-instant-v1.json`.
7. **Testnet run** (`scripts/instant-vault-testnet.sh`, `src/instantVault/testnet/e2e.ts`): open a pool for the
   synthetic market's event through the allocator before trading; add a step that closes the pool at the end; add a
   forced `PoolClosed` (a market whose event has no pool). Run it against the v1 testnet vault before mainnet.

## crisp-console

1. **Pools per event** on the Instant Markets vault page: per rail, each event's pool (free, locked, fees, open trades,
   open or closed), the treasury and the fee balance, from the engine's admin API (which has the operator's readings).
2. **Budgets are pool sizes.** Setting a race's budget (`app/api/console/instant/vault/races/[slug]/route.ts`) shows
   the pool move it will cause (open, top up or sweep, and the amount) and asks the engine to queue it; the move's
   status (queued, sent, landed, refused) shows beside the race.
3. **Actions:** open a pool, top up, sweep free money, sweep fees, close (offered only when the pool has no open trade
   and nothing locked; a pool held open by exited trades shows them and offers to release them, which anyone may do).
4. **Trades turned down** shows refusal 24 as "no pool for this event".
5. **Alerts** in the console's feed for every allocator move, and for any chain `PoolClosed` or `HouseShort` (the engine
   should have refused first).

## The Solana rail (same spec, its own mechanics)

The Solana vault (`crisp-instant-solana`) makes the same change to the same spec (refusal 24, the check order, the
allocator, fees per pool, exit releasing later). Three things differ in how it runs, and they matter to this
integration (the Solana session's notes of 9 December, in the shared spec):

1. **A heartbeat, not batches, keeps the operator live.** Solana batches take the vault account read-only, so they no
   longer refresh the operator's last activity; a small heartbeat account does. crisp-trading's Solana operator must
   update it on its own schedule (about every minute), or players' `exit` opens after 6 hours of silence even while
   trades flow. BSC is unchanged: every operator call still refreshes `lastOperatorAt`.
2. **One event per Solana batch.** Each Solana fill, settle or void transaction names exactly one pool account, and
   every item in it must be of that pool's event (a mismatch fails the transaction). The engine's Solana outbox rows
   must therefore be grouped by event, and the Solana operator sends one transaction per event, in parallel, each paid
   by its own fee-payer key with the operator signing read-only. It keeps a few fee-payer keys. BSC batches may still
   mix events.
3. **Pools are accounts.** A pool is the PDA `["pool", vault, event_id]` (u64, non-zero, the same `chain_events` row
   number); `close_pool` deletes it and refunds its rent, and `open_pool` creates it again with the allocator (or a payer
   it names) paying rent, so the Solana allocator needs SOL for rent. A batch whose pool account does not exist refuses
   each fill with 24 `PoolClosed`, as on BSC.

The Solana reading tag becomes `instant-vault/1/reading`, and devnet gets fresh vault instances (the vault account
gains the allocator), on the same program id.

## Order of work

1. Engine: event ids, outbox shape, per-event mirror, refusal 24 (behind the vault version setting, so the launch
   vault keeps today's shapes).
2. crisp-trading: v1 messages and ABI behind `INSTANT_VAULT_VERSION`, the allocator process, `poolsTick`.
3. Console: pools per event and pool moves.
4. Testnet: the full crisp-trading testnet run against the v1 testnet vault, with two events open at once.
5. The migration (MIGRATION-V1.md), then remove the launch-vault shapes.
