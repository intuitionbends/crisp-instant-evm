# Wiring the BSC vault into the engine

Plan for two goals: every match can be traded in coins and in BSC USDT at the same time, and a
USDT trade is as fast and as concurrent as the chain allows. Coins are the paper book. USDT is
the real book. Written 2 December 2026, and revised the same day after a review against
the engine (then `crisp-updown`, now `crisp-instant`) at `df0416d` and the deployed vault. The chain comparison is
[SETTLEMENT-CHAINS.md](SETTLEMENT-CHAINS.md). The contract is [src/InstantVault.sol](src/InstantVault.sol).
The engine is `crisp-instant`.

> **Names.** Since 5 December 2026 the contract is `InstantVault`, and this plan uses its names: a trade (was a
> call), an order (was an intent), a balance (was a float), a session key (was a device key). The engine's own names
> (`usdt_calls`, `match_key`, the `usdt` rail) change in the engine's own rename. The map is in
> [AUDIT.md](AUDIT.md#v3-names-only).
>
> **InstantVault v1: one pool per event (8 December 2026).** The vault no longer has one house for every match. Each
> event (a race, a match) has its own pool, opened and funded from a treasury by a new allocator key, and a trade can
> only draw on its own event's pool, so the per-event cap this plan kept in the engine is now also enforced on chain.
> For the wiring below that means: every order names its event (`Order.eventId`); every reading the oracle signs
> names its event (`EventReading`); the trade record carries it; "the house" for a trade is **its event's pool**, and
> "`house.free`" is that pool's free money, read per event (`pools(eventId)`) rather than once (`house()`); a new
> refusal, 24 `PoolClosed`, means the event has no open pool. The full set of changes for the engine, crisp-trading
> and the console is in [INTEGRATION-V1.md](INTEGRATION-V1.md); where this plan says "house", read "the trade's event
> pool" for v1.

## The mechanism

One pricing engine. Two settlement engines. The chain is never on the click path.

Every match is tradable on both rails at once. The price is computed once per reading, from the
line, and both rails take that quote. A trade names its rail. Coins keep today's path: Postgres is
the balance, `place` books the trade, the player is answered when that write commits. USDT uses the
vault as the balance. The same rules decide both outcomes from the same readings. A paper trade
does not lock USDT, and a USDT trade does not spend the coin match budget.

The player may hold one open coin trade and one open USDT trade. The one-open-trade rule is per rail,
so practising does not block a real trade and a real trade does not block practising.

USDT answers the player from a local reservation, in the same turn a coin trade is answered. A
separate operator process ships that reservation to BSC and corrects the engine if the vault
refuses it. Coin settlement stays in the engine task. The two settlements run side by side off the
same reading: the engine writes the coin results, and the outbox carries the USDT results.

`SettlementSink` is the wrong seam. It is told only after a trade is final, and it is not allowed to
fail that settlement. The vault has to lock the stake and the house liability before the result
exists. The seam is an outbox written in the same database transaction as the trade, read by a
process that never runs inside the engine task.

Waiting for `eth_sendRawTransaction` inside `place` is also the wrong seam. The engine task owns
every match and finishes one command before the next. A BSC round trip there freezes paper trades, real trades, and F1 for the duration.

## What the player waits for

| Moment | Coins | USDT |
|---|---|---|
| Trade accepted on screen | The Postgres batch `place_many` already writes | The same batch, after a local check against the vault mirror. No RPC |
| Stake locked, house liability locked | That same write | The next operator flush, one BSC block. About 0.45 s to inclusion, about 0.65 s to the in-memory finality BNB Chain reported in June 2026 |
| Result on screen | The reading that decides the trade | The same reading. The engine decides it |
| Payout in the balance the player can spend | That same write | The settle flush after the decision, one more block |

So a USDT click matches a coin click on screen. The money becomes final about a second later.
A 15, 30, or 60 second trade can spare that second. A deposit cannot: `deposit` and `withdraw` move
USDT that is not already reserved, and the player waits until the vault event lands. A trade may
spend only balance the mirror has seen confirmed.

## USDT trade, end to end

1. The player's session key signs an EIP-712 `Order`. The request carries the signature. The
   engine does not invent one. The order digest is the trade id the vault stores, and it maps to
   the engine's `request_id`. The engine recovers the signer and checks it against the mirrored
   permission for that account. It books the module, side, stake, match, minimum price and terms
   (length, the reading seen, entry lag and lateness limit) from the signed order, not from the request's other fields, so the vault opens exactly the trade the
   engine booked.
2. `place_many` checks the rules, the shared quote, the one-open-trade rule for the USDT rail, and
   a reservation against the mirrored balance, the mirrored daily loss, and the USDT house. The
   reservation counts the stake and the house liability the vault will lock. It does not touch the
   coin balance or the coin match budget. Trades in the batch are checked in order, each against
   what the earlier ones on the same rail reserved. Three vault checks are made here too, so they
   never fail on chain: the price is at least the order's `minPriceX100` (the same test as the
   engine's slip rule) and no more than the vault's `maxPriceX100`; the entry reading is at most
   the signed entry lag after the order's `quotedSeq`; and the order's `deadline` leaves
   time to land.
3. The booking and the outbox row commit together. The player is answered. The trade is live.
4. The oracle signer, its own process with its own key, signs the readings carried on the outbox
   rows that are not signed yet: the entry reading for an open, and the previous and the settle
   reading for a settle, each with the `seq` the engine assigned in memory. It never reads the
   tick table. The operator, outside the engine, collects those signatures and flushes
   `openTrades`. One process never holds both keys, or one compromised host has both powers. One
   operator key, one nonce sequence, two to four transactions pipelined so the next batch is in
   the mempool while the previous one is in a block.
5. `TradeOpened` confirms the reservation. `OrderRejected` voids the trade as `chain_rejected`,
   releases the reservation, and tells the player. The stake was never taken on chain. One
   rejection does not revert the rest of the batch. That is already how the vault works. The one
   exception is `OrderRejected` with `Duplicate`. The vault returns it only when it already holds
   the trade (`trades[id]` is set, open or done), so on a resend after a crash it means the first
   transaction landed, and it is success. The record to settle that trade with comes from the first
   transaction's `TradeOpened` log; the vault keeps only its hash.
6. When the feed reaches the settle time, the engine decides every due trade on that reading, coin
   and USDT, with the same outcome rule, and shows each result. Coin payouts commit in that write.
   USDT trades enqueue `settleTrades` or `voidTrades` with the oracle readings. The operator flushes
   those on the same timer, and only for trades whose `TradeOpened` it has seen: a settle or void
   for a trade the vault does not hold is `UnknownTrade`, which reverts the whole batch. The record
   sent back is the one `TradeOpened` carried, byte for byte, epoch included. `TradeSkipped` with
   `AlreadyFinal` on a retry is success. `TradeSkipped` with `StaleTrade` is not: the player exited,
   the vault refunded the stake, and the engine records the trade as void. `SettleRefused` and
   `VoidRefused` are a bad batch and are not retried unchanged.

The oracle key signs a reading once per `(market, seq)` and the signature is reused by every trade
in the batch that names it. The vault already verifies a reading once per batch.

## Flush policy

Flush on a clock, not on a full batch. The gas table shows a batch of 50 is cheaper per trade
(about $0.0024 open and settle at the plan's price). A batch of one is still about a third of a
cent. Waiting for 50 trades adds delay and does nothing for throughput until the block is full.

Flush every 200 ms, or sooner when the batch reaches a gas budget of about 8 million (on the
order of 150 opens at the measured 52k gas). Whichever comes first. 200 ms is under one BSC
block, so the player-visible lag to a locked stake is one block plus at most one interval. The
interval is for the player's experience. The vault puts no time limit on a pending open except
the order's `deadline`.

## Concurrency

The vault is not the first ceiling. At the measured open cost, a 55 million gas BSC block holds
on the order of a thousand opens, and blocks are 0.45 s apart. One Up/Down match will not fill
that. The first ceiling is the engine: one task, one command at a time, open trades in memory,
exactly one process. `place_many` already gathers the trades waiting behind the current one, up
to `PLACE_BATCH`, and books them in one write. Keep that. The operator then gathers those
outbox rows into one vault batch.

Do not shard the vault. Two vaults split the USDT house and the balance. Do not run two pricing
writers on one match. The coin settlement and the USDT settlement are already two writers; they
share the reading and do not share a balance. When one task is actually full, shard the pricing
engine by match: each match keeps a single price, both rails stay on it, and every USDT trade
still shares one vault, one operator, and one nonce sequence. That is later work.

The operator must not share the engine's thread and must not hold the database transaction open
across an RPC. Coin calls then keep their current speed while USDT batches are in flight.

## The mirror

The operator keeps a mirror of the vault: balance per player, open stake, daily loss, house free
and locked, the trades the vault has accepted (each with the record `TradeOpened` carried), and the
account's epoch. It also mirrors what the engine's checks need before a trade reaches the chain:
each session key's permission (account, expiry, per-trade maximum, daily loss limit, balance cap,
nonce), the paused flag, the fee ceiling, and the current oracle key. A paused vault reverts
every `openTrades` batch, so while it is paused the engine refuses USDT trades locally. It is
rebuilt from vault events at startup and updated from `TradeOpened`, `OrderRejected`,
`TradeSkipped`, settles, voids, deposits, withdrawals, exits, `Authorised`, `Revoked`, `Paused`,
`Unpaused`, `FeeBpsSet`, and `KeyChanged`. Rebuilding from events needs an RPC that serves
`eth_getLogs` from the deploy block; the public BSC endpoints do not.

Reservations sit on top of the mirror for trades accepted by the engine and not yet confirmed.
A reservation only decreases what a new trade may use. If the mirror is behind, the safe failure
is a refusal or a `chain_rejected`, not a double spend. The chain remains the balance of record
for USDT. The engine's USDT numbers are a projection that the reconciler corrects.

## Sync

Two pipes. The engine waits on neither.

**Service to vault.** `place_many` writes the trade and an outbox row in one Postgres transaction,
then returns. The row is `pending`. The operator, a separate process, takes pending rows, submits
a batch, and marks them `submitted` with the nonce and the transaction hash. It does this on the
flush clock. It pipelines the next nonce while the previous transaction is still in a block. A
crash mid-submit is safe: the vault treats a resent open as `Duplicate` and a resent settle as
`AlreadyFinal`. Both mean the first send landed, and the operator counts them as success.

**Vault to service.** The operator follows the vault's logs. `TradeOpened` moves the row to
`confirmed` and drops the reservation, because the mirror now includes the stake. `OrderRejected`
moves it to `rejected`, releases the reservation, and the engine records `chain_rejected`, except
`Duplicate`, which means the vault already holds the trade: `confirmed`.
Settles, voids, deposits, withdrawals, and exits update the mirror the same way. Spendable USDT is the
mirror, never a reservation and never an unconfirmed payout.

The engine reads the mirror and the reservations. It does not read BSC. A log that arrives late
only delays the moment a balance becomes spendable or a rejection is shown. It does not stall
`place`, the coin book, or the pricing loop.

If the operator falls behind, a pending USDT open that has not been sent by its settle time, or
that can no longer land before its order's `deadline`, is never sent. It is `chain_rejected`
locally and the reservation is released. An open already sent keeps its reservation until its
`deadline` passes. The entry lag plays no part here: the vault checks it once, between the
entry reading and the reading the player saw, and the engine already checked it when it took the
trade. New USDT trades keep being answered from the mirror. They are refused only when the reserved
balance or the reserved house can no longer cover them. Coin calls are unaffected.

## Coins and USDT on the same match

The rail is a property of the trade. The match does not choose. Both books see the same line, the
same quote, and the same settle reading. They do not see each other's money.

| | Coins, the paper book | USDT, the real book |
|---|---|---|
| Balance | Postgres | The vault balance |
| House | The in-memory match budget already in the engine | The event's pool: its free money (`pools(eventId).freeUnits`) minus reservations |
| Open trades | One per user on this rail | One per user on this rail |
| Settlement | The engine's write, as today | The operator's next flush |
| Board | Coins won | USDT won |

`realised` and `open_liability` are kept per rail. A paper trade must not shrink the USDT house,
and a USDT loss must not widen the coin budget. The price is not a function of either book. It
comes from the pricing model on the line, once per reading, and both rails read that quote.

The leaderboard and the activity stream are per rail. A paper win is not a USDT win, and the two
units are not added together.

Void reasons stay the engine's, and the vault records them as they are. A void's reason is the
engine's `void_reason` string as a `bytes32` (`"match_gone"`, `"pit_after"`, `"gaps_unsettled"`…),
and any non-zero reason is accepted, so no mapping table is needed and a new reason needs no
contract change. Every void returns the whole stake. One reason is proven rather than labelled:
under module 1, a `late_tick` trade is sent through `settleTrades` with its consecutive reading
pair, and the module itself returns the void. The operator should send it that way, not through
`voidTrades`, so that void needs no trust. (The v1 testnet vault took eight fixed codes; that
deploy is not used for the rail.) `chain_rejected` is not a void on the vault:
the trade never opened there, and the engine records it so the player and the USDT book agree.
The coin book is untouched.

## What the player sees

The match screen has one line and one price. A switch chooses Paper or USDT. Paper never mentions the chain. USDT has three visible states for money: accepted, locked, spendable. The result of a trade is a fourth thing, and it does not wait for spendable.

**Good.** The player taps Up for a USDT trade. A chip sits on the button. Within about a second the chip becomes a locked card and nothing else on the screen moves. At the settle time the result shows, won or lost, with the paper trades on that reading. About a second later the USDT balance ticks by the payout. A player who is not watching the chip cannot tell the chain was involved.

**Normal.** The same sequence, with the waits left visible. "Locking" stays up for about a second. The result still appears on the reading, while the balance still shows the old balance and the payout is marked unpaid. The balance updates when the settle event lands. A deposit works the other way: the transfer can be sent immediately, and the balance stays unchanged, with the deposit marked pending, until the fill event lands. The player cannot bet that pending amount.

**Bad.** The trade was shown, then the vault refuses it. The card leaves the open list and the stake returns to the spendable balance, with the reason `chain_rejected`. No USDT moved. A win that the vault has not paid yet stays on screen as won and unpaid. If the operator is down, it stays unpaid until the settle lands. It does not become spendable early. A new USDT trade is refused, with the house or balance reason, when the reservation cannot cover it. Paper trades on the same match continue, including one already open.

## Remedies for the bad case

A refused open must never have looked like a position. Until `TradeOpened`, the USDT tap is a pending chip on the button, not a card in the open list and not a trade that can win. Most refusals are caught before that chip is shown: the engine rejects locally when the mirrored balance, the daily loss, the per-match budget, or `house.free` cannot cover the stake, when the price is outside the vault's range, when the entry is more than the signed entry lag past the reading the player saw, or when the vault is paused. The chip is sent only when those pass and the open can still land before the order's `deadline`. If the vault still refuses, the chip disappears and one line says why. The open list does not change.

A win stays provisional until the settle event. The card can say won. The balance does not include it, and exit is not offered on that trade. Exit on the vault would cancel the still-open trade and return only the stake, which would throw away the payout. The outbox retries a settle that is still pending after one block. A second process holds the same operator key through the KMS and takes the lease if the first process stops. The lease is strict: a Postgres lock with a fencing token, so two processes never send with the same key, and the new holder reads the pending nonce from the chain before it sends anything. The player-visible gap is an extra block, not the six-hour exit. The 24-hour key delay is for a stolen key. A crashed process does not rotate the key.

A reservation expires on `chain_rejected`, when its open was not sent by the trade's settle time, or when the order's `deadline` passes, whichever comes first. An expired reservation frees the balance and the house in the engine even if the log has not arrived yet. If a transaction already sent still lands after that and emits `TradeOpened` for that trade, the operator posts `voidTrades` to refund it, and raises an alarm. It is never a silent re-lock. A refusal that remains after that is a real one: the balance is short, or the house is full. The button says which. It does not turn into a paper trade.

## Constraints

These are part of the mechanism. Leaving them implicit would make the two books disagree.

The screen shows a USDT trade as accepted, and a result as decided, before the vault has moved
the money. The balance the player can spend changes only when the vault event lands. A
`chain_rejected` open and a settle that has not landed yet must stay visible as unsettled money.

A Crisp user maps to one vault account. The reservation checks that account's balance. There is no
USDT trade without that link.

Coin stakes stay coins. USDT stakes are whole cents, the vault's `unit`. Both rails use the same
`price_x100`, so the multiple matches. The numbers are not converted into each other.

The quoted price is before the vault fee. A USDT trade pays the fee the player signed, up to the
ceiling. The paper book charges no fee. The two payouts differ by that fee, and the boards show
each rail's own payout. On the USDT rail the engine works out the fee, the payout and the house
liability with the vault's arithmetic: the fee rounded to the cent inside the stake, the payout
on the stake less the fee, and the liability as that payout less the stake at risk. The coin
rule `rules::liability` ignores the fee and must not be used for USDT, or the reconciler flags
every trade. The testnet vault's fee ceiling is 0, so USDT trades there carry no fee until the
admin sets one.

The vault refuses a price above its `maxPriceX100` and below 1.01. The testnet vault's ceiling is
5.00x. The engine quotes up to 8.50x on Dota (a 10% chance with the 15% underdog margin) and up to
7.91x on F1 (its 12% band). The rail is tested where it is riskiest, on the underdog prices, so it runs
on a second testnet vault deployed with a ceiling of 10.00x (`maxPriceX100` 1000), not on the
current one. 10.00x rather than 8.50x because 8.50x comes from today's settings: the engine
accepts an underdog margin down to 5% (9.50x at a 10% chance) and a minimum chance down to 5%, and
an F1 refit can widen its band. The mainnet vault uses the same ceiling, because it cannot be
raised later. The engine still refuses any side priced above the ceiling of the vault it is
wired to, and the button says so, so a settings change can never send a trade the vault refuses.

The engine's settle rules travel with each trade. The lateness limit (`UPDOWN_MAX_OVERSHOOT`, 20
seconds for Dota, F1's own 3 seconds) is signed in the trade's terms as `maxLate`, and module 1
refuses anything above its cap of 20 seconds (Dota's own; F1 signs 3). The engine and the vault therefore judge lateness
by the same number for every trade.

The engine's daily-loss reservation must use the vault's rule, or the vault refuses trades the
engine took: today's loss so far (a day in profit counts as 0) plus every open stake plus the new
stake must fit the permission's limit. Profit does not add room, because a trade opened before
midnight may settle after it.

The launch vault had one house for every match, so the engine kept a per-match USDT budget, the same
shape as the coin match budget, so one match could not take the whole real house. A trade had to fit
both the per-match budget and `house.free`. In v1 each match's budget becomes its pool: the allocator
funds the pool to the budget, and a trade has to fit the pool's free money (less reservations). The
engine's own budget check stays as a first, local refusal.

The entry reading is fixed when the trade is accepted. The vault checks once that it is at most
the signed entry lag (3 readings, also module 1's cap) after the reading the player signed. Time does
not move that check, so the engine makes it when it takes the trade and refuses a trade whose entry
is further along. What bounds a pending open in time is the order's `deadline`. An open that
misses it is `chain_rejected`. An open sent before its settle time that lands after it, but
before the deadline, is still valid on the vault and settles normally.

## New game types

**Built (v2, 2 December 2026).** The vault now has rule modules, free void reasons, and each game's
timing in the signed order, as proposed below; module 1 is today's game. The table and proposals
are kept as the record of why. See [RULE-MODULES.md](RULE-MODULES.md) and the README.

The vault was written for today's games, and it cannot be changed once it is deployed. Before the
second testnet vault, and certainly before mainnet, decide how much of it stays tied to them.

| Part of the vault | v1 (testnet deploy) | With a new game type |
|---|---|---|
| Void reason | Eight fixed codes named for Dota and F1 (`MAX_VOID_REASON`) | A new reason borrows an old code, or the void batch reverts |
| How late a settle reading may be | One `maxOvershootSeconds` for every game | A game whose readings come further apart than that never settles in time, and every trade is voided |
| Entry lag | One `maxEntryLag`, counted in readings | Means a different time in every game, because reading rates differ |
| The bet | Up, Down or level on one number at a clock time | Fits any game with a moving number. Does not fit next goal, over/under a fixed target, or several outcomes |
| Price ceiling, fee, balances, house, daily loss | Not tied to a game | Unaffected |

Proposed for the second testnet vault:

1. **The void reason becomes a free reason.** Any non-zero code is accepted and recorded in
   `TradeVoided`; what each code means is a published table off the chain. Every void returns the
   whole stake, so the fixed list never protected anything: the operator can already pick any of
   the eight. The crude mapping in "Coins and USDT on the same match" is then no longer needed.
2. **Each game's timing travels in the signed order:** its settle-lateness limit and its entry
   lag. The vault enforces them up to hard caps fixed at deploy. The player signs the rules of the
   game they play, and one vault serves every game built on a moving number.

A new bet shape needs new settlement code. There are two ways to add it:

- **A new vault per shape.** Simple, and each contract is audited on its own. It splits the house
  and the balance: each shape needs its own approval, permission and fill from every player, and the
  house capital is divided between vaults.
- **Rule modules in this vault.** The vault keeps all the money and all the arithmetic. A module
  only answers how a trade came out (won, lost, tied or void) from the trade's record and its
  readings. The admin adds a module behind the 24-hour delay. A module is never replaced or
  removed, only closed to new trades. Each order names its module, so a trade is only ever decided
  by the rule its player signed. A faulty module can misjudge only the trades opened under it,
  within their locked stake and liability: the same reach the operator and the oracle have
  together today.

Rule modules are the better choice if new bet shapes are expected while this vault is live. The
plan is built on one Cash figure and one approval per player, and a vault per shape works against
both. Modules have to be designed in before mainnet, because the vault cannot gain them later.
The cost is a larger first audit; moving today's line game into the first module exercises the
interface from day one. If no new shape is expected before a new vault would be deployed anyway,
a vault per shape is the simpler choice.

Rule modules were chosen on 2 December 2026. The design is [RULE-MODULES.md](RULE-MODULES.md): it
also carries the free void reason and each game's timing in the signed order, so the two proposed
changes above come with it.

## What this does not include yet

Deposits, recalls, and the Kernel permission are a second path beside trades. They wait for the
vault. The first milestone does not need the app: a testnet session key, a minted tUSDT balance,
and one signed order through the engine are enough to prove the rail.

Anchored reading roots stay off the vault, as the audit accepted. The operator and the oracle
stay separate keys. Monitoring on `KeyChangeProposed` is an operational requirement of the
existing contract, not part of the rail.

Mainnet stays behind the list in [AUDIT.md](AUDIT.md): an independent audit, a 2-of-3 Safe as
admin, a real Kernel 0.3.1 signature on testnet, and the decision on whether a void must carry
a proof. The rail can be built and run on testnet before any of that, on a second
testnet vault with the 10.00x ceiling. The vault already deployed
(`0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6`, 5.00x) stays as the sharing deploy.

## Open before the first slice

The mechanism, the screen, and the bad cases are decided. These are not, and the first slice needs the first group.

The vault's reading is `(marketId, seq, clock, data)`; under module 1, `line` is the lead. A snapshot today has a clock and a lead, and no sequence. Each market needs a monotonic, gapless `seq`. That is the `quotedSeq` the player signs, and the oracle signs the same series. The match key becomes a `bytes32` by a fixed hash, chosen once. A settle proves its reading is the first at or after the settle time with two consecutive `seq` numbers, so the series has to hold exactly the readings the engine may settle on:

- The engine assigns `seq` in memory, on the reading it acts on, and carries whole readings `(match, seq, clock, data)` on the outbox rows. The signer signs what the outbox carries. The tick table is the wrong source: a failed `record_tick` is only logged and the engine settles anyway.
- The previous reading a settle needs is the last reading of that market that got a `seq` before the settle reading. The engine has it in memory and puts it on the row.
- A `seq` is never used twice. If the counter started again after a restart, the oracle could sign two different readings with the same number, which breaks the proof and looks like the oracle contradicting itself. The engine resumes each market's counter above the highest `seq` already used, from a high-water mark it persists or from the outbox.
- The stream to players carries the same `seq` with each reading, because the player signs it as `quotedSeq`.
- F1 duels keep no tick log today. Their readings get a `seq` in memory and reach the outbox the same way as Dota's.
- A stale F1 second, and a second with no trusted line, get no `seq`. The engine settles on the next fresh second; if the stale one sat in the series, the vault would refuse the proof (`NotFirstAtOrAfter`) after the engine had shown the result.

Decided for the first slice: the rail runs on a second testnet vault, v2 with rule modules and a 10.00x ceiling. Void reasons post as their own reasons, with no mapping table. The changes in "New game types" are built and tested; the second vault is not deployed yet.

A USDT trade has states, and a restart must restore them: chip pending, locked, result provisional, paid, rejected. The engine already reloads open trades from Postgres. The outbox resumes with them. A pause-cancel voids a paper trade in the database today. On USDT, a chip is dropped locally, a locked trade is `voidTrades` with the reason `"cancelled"`, and a provisional win cannot be cancelled. Rebuys and welcome coins stay on the paper book.

The place API rejects a USDT trade that has no valid device signature. Spendable balance changes on fast finality, not on the pending receipt.

These can wait until deposits and the app. Where the session key lives, how the Kernel account is created, and the numeric limits: fee, minimum and maximum USDT stake, daily loss, balance cap, and the per-match USDT budget. Who funds the house, and how it is topped up. The testnet round trip can use a fixed key, a fixed account, and the vault's current settings.

## Build order

1. A rail on the trade, defaulting to coins. Existing matches keep paper trading with no change.
   A USDT trade is refused until the outbox exists. Coin and USDT liability are counted apart, the
   USDT side with the vault's fee arithmetic. Each market gets its gapless `seq`, F1 duels
   included.
2. The outbox and the reservation, committed in the same write as the trade. The engine task
   does not talk to BSC.
3. A second testnet vault (v2, rule modules) with the 10.00x ceiling. The operator and the oracle signer, two
   processes, against it. One signed
   order opens, settles, and a forced rejection comes back as `chain_rejected`. A resent open
   comes back `Duplicate` and counts as success. Every engine void reason lands with its own
   reason, and a late trade settles as a proven `late_tick` void.
4. Pipelined flushes on the 200 ms clock, with `OrderRejected` and `TradeSkipped` handled.
5. The result shown from the engine, and the USDT moved on the settle flush.
6. Fill, recall, and a Kernel permission on testnet. Only a confirmed balance can be reserved.
7. The independent audit and the Safe, then mainnet. The contract cannot be upgraded.
