# InstantVault v1: a vault built for rules not written yet

**Proposal, 16 December 2026. Decided the same day:** D1 adopted with the cash-out door, D2 and D3 deferred, D4 no
(a trade reads only its own market; combined markets are the oracle's to publish), D5 skipped. D6 is still open.
**D1 is built** (local, uncommitted), with **fee-proportional refunds** added at the owner's request the same day: a
decision is two shares, the part of the stake refunded with its fee and the share of the rest paid, in integers. The
vault is 24,222 bytes (354 under the limit), 314 tests and 8 invariant tests pass, and gas per trade in a batch of 50 is
open 64,897 (+1,579) and settle 39,981 (+3,440). See AUDIT.md, "InstantVault
v1: graded results and module ceilings". The owner asked for a vault that is justified and dynamic for
every future module's rules: opinionated, but reasonable and scalable, not hardcoded and short-sighted. v1 has not been
deployed, so now is when its shape can still change. Once deployed it never can.

Section 5 lists the decisions. Until they are made, no contract code changes. The work that encodes the vault's signed
shapes or its ABI is held as well: the engine's outbox rows, and the move of the chain processes into crisp-instant.

## 1. The principle, and the test

**The vault is the core. A module is a market rule.**

- **The vault owns** what must be the same for every market, because the money depends on it: custody, the pools,
  signatures, permissions and limits, fees, and the arithmetic that keeps every pool solvent.
- **A module owns everything about its market:** what a side means, the terms a player signs, when a trade enters and
  how that is proven, how it is decided, and its own caps.

**The test for every rule in the vault:** could a module added later change it? If yes, it is the module's business
and not a reason to change the vault. Module 1's three-reading cap passes: it is module 1's own setting, and a module
without it can sit beside it.

What fails the test is anything the vault fixes for every market alike, which no future module can get round. That is
what this proposal changes or states as a deliberate opinion.

## 2. What v1 fixes for every market today

Read from `src/InstantVault.sol` and `src/RuleModule.sol`:

1. **All-or-nothing results.** A module answers Won, Lost, Tied or Void, and `_settle` pays the full payout, nothing,
   or the stake back. No rule can pay a part of the maximum: not a payout that grows with the move, not a half-win, not
   a cash-out value.
2. **32 bytes of memory.** `decide` gets the `state` that `open` returned, but never the trade's `terms`. That state is
   one 32-byte word, and module 1 already packs 28 bytes into it. A reading's `line` is also 32 bytes, and the operator
   cannot hand a module any extra data.
3. **One price ceiling for every market.** `maxPriceX100` is one vault-wide constant, fixed at deploy at 10.00x.
   "Which of twenty drivers wins" can never be listed. Prices also have only two decimals (`uint16 priceX100`).
4. **One market per trade.** `_gather` refuses any reading of another market, so a rule on two markets (a head-to-head
   built from two drivers' lines) is impossible, even within one event.
5. **No trade longer than `silenceSeconds`.** `exit()` opens once a wallet's newest open trade is 6 hours old, and
   returns its stake.
6. **No early end.** Nothing lets a player close a trade by choice.
7. **Permissions cover every module.** A session key signs for any module, including one added after its user
   consented.

## 3. Proposed changes

### 3.1 Graded results (the vault keeps the price; the module returns a share)

**What stays.** The vault keeps the money and the price, exactly as today. The operator's price is in the `Fill`, the
player signs `minPriceX100`, the vault computes the maximum payout (`(stake − fee) × price`), and the pool locks that
maximum less the stake at open. A module still never sees an amount of money: the risk argument of RULE-MODULES.md
stands, and the signed `Order` does not change.

**The change.** A module's answer becomes:

- **`Paid`** with a share of the maximum payout, from 0 to 1,000,000 parts per million. The fee is kept.
  - Won is 1,000,000 and Lost is 0.
  - A payout that grows with the line, or a half-win, is a share in between.
- **`Refunded`** with a reason: the whole stake back, fee included. This is today's Tied and Void.

**What the module is given.** `open` and `decide` receive the trade's price, read-only, beside what they get today. A
half-win cannot be written as a share without it: half the stake wins at the price and half comes back, which is
`(price + 1) / (2 × price)` of the maximum.

**Solvency is untouched.** Whatever a module answers, it pays at most what was locked at open.

### 3.2 Witness bytes

**The change.** The operator may hand a module bounded extra data at open and at settle:

- `open(marketId, side, terms, priceX100, entryReadings, witness)` returns `(state, refusal)`.
- `decide(marketId, side, state, priceX100, evidenceReadings, witness)` returns `(kind, sharePpm, reason, refusal)`.

**Why it removes the 32-byte limit.** A module can keep its state as a hash and receive the full data back in
`witness`, checking it against the hash. The trade record is still hashed and stored as one word, so storage costs
nothing more.

**Readings stay 32 bytes and signed**, since the oracle's word is the vault's to verify. The general way to give a rule
richer data is a derived line the oracle signs: a running high and low, a score counter, a gap between two cars (as the
F1 duel line already is), or a commitment opened in `witness`.

### 3.3 A price ceiling per module

**The change.** Each module's registry entry gets its own price ceiling (x100, within `uint16`).

- **How it is set:** proposed with the module, announced in `ModuleProposed`, added behind the 24-hour delay, and never
  changed.
- **Storage:** today's `Module` struct takes three slots, because `codehash` sits between `impl` and `open`. Reordered,
  `impl`, `open` and the ceiling share one slot, so it costs no extra storage. `PendingModule` carries it too.

**Prices keep two decimals and `uint16`** (at most 655.35x). That is a stated opinion: it is the vault-wide limit, and it
covers a twenty-runner race many times over.

### 3.4 Kept, as stated opinions

Each of these is deliberate, with its reason:

| Opinion | Why |
|---|---|
| House against player only | The vault is a bookmaker's escrow, not an exchange. Matching players against each other is a different contract |
| Modules hold no storage and are called read-only with a gas cap | A module cannot move money, re-enter or keep anything. Its reach is the trades signed for it |
| One token, one fee rule, one pool per event | A trade draws on its own event's pool, which caps what one event can lose |
| One trade, one event | A trade across events would draw on two pools. Multi-event products (parlays) are out of scope |
| Trades no longer than `silenceSeconds` | The player's way out depends on it. The engine never lists a longer trade. Section 5 asks for the longest trade you intend |

## 4. Two checks that "generic" is real

### Future rules

The readings column counts what each rule needs, against the limit of 16 per trade. Entry is 1 reading on a
three-reading module, or 3 on the timed module; a settle by "first reading at or after a time" is 2.

| Rule | Readings (entry + settle) | Today | With 3.1 to 3.3 |
|---|---|---|---|
| Up/Down on a line at a time (today's game) | 1 or 3 + 2 | Carried | Carried |
| Over/under a fixed target at a time | 1 or 3 + 2 | Carried (new module) | Carried |
| Next goal: the first change after entry | 1 or 3 + 2 (a monotonic score: the pair shows the score still at its entry value, then changed) | Carried (new module) | Carried |
| Touch a level before a time | 1 or 3 + 1 to win; a loss must prove that no reading touched | Carried **only if the oracle signs a running high and low in `line`** | Same |
| Which of twenty wins (long odds) | 1 or 3 + 1 (the reading marked final) | **Blocked: 10.00x ceiling** | Carried (its own ceiling) |
| Payout grows with the move (scalar) | 1 or 3 + 2 | **Blocked: all-or-nothing** | Carried |
| Half-win, half-loss (quarter handicaps) | 1 or 3 + 2 | **Blocked: all-or-nothing** | Carried (share uses the price) |
| State larger than 32 bytes (several entry figures) | as the rule | **Blocked: 32-byte state** | Carried (witness) |
| Head-to-head from two markets of one event | as one derived market | Carried if the oracle signs the derived line | Same (D4: no) |
| Cash-out before the end | none (an agreed close) | **Blocked: no player action** | Blocked unless D2 |
| A trade of 8 hours | as the rule | **Blocked: exit at 6 h** | Blocked unless D3 |
| Third-party data, signed by its own provider | as the rule | The venue's oracle relays it | Same (opinion: one oracle, the venue's) |

**The general way round any limit on data** is a derived line: the oracle computes and signs what the rule needs.

### Every vault constant

| Constant | Whom it protects | What it blocks | Proposal |
|---|---|---|---|
| `unit` (1 cent) | Exact books, no dust | Stakes below a cent | Keep |
| `feeLimitBps` (5%) | Players, against a raised fee | Fees above 5% | Keep |
| `maxPriceX100` (10.00x, vault-wide) | Pools, against a fill at an absurd price | Long-odds markets | **Per module (3.3)**, within `uint16` (655.35x) |
| `MIN_PRICE_X100` (1.01) | Players: a win must pay more than the stake | Nothing reasonable | Keep |
| `silenceSeconds` (6 h) | Players: the way out | Trades over 6 h | Keep; set from D3 |
| `walletDelaySeconds` (10 min) | The house: no free cancel | A wallet's own instant withdrawal | Keep |
| `keyChangeDelay` (24 h) | Everyone: changes are announced | Instant key or module changes | Keep |
| `moduleGasLimit` (200,000) | Batches, against a module burning gas | Heavy modules | Keep; re-measure with witness bytes |
| `MAX_READINGS_PER_TRADE` (16) | Batches, against oversized evidence | Very long proofs | Keep |
| `dayOffsetSeconds` (UTC+8) | The daily loss limit's day | Nothing | Keep |
| Witness size limit (new) | Batches | Very large module data | New, for example 1 KB |

## 5. Decisions for the owner

- **D1. Adopt 3.1 to 3.3** (graded results with the price kept in the vault, witness bytes, a price ceiling per
  module, and the trade's id and opening session key handed to `decide`). **Recommended: yes, subject to fit:** a
  throwaway size build comes first (section 6). It keeps every opinion
  in 3.4, adds no new kind of risk, and leaves the signed `Order` and `EventReading` as they are.
- **D2. Cash-out. Deferred** (owner, 16 December 2026: longer-timeframe flexibility, not needed soon). The cheap door
  that keeps it possible later without a new vault is part of D1: `decide` also receives the trade's id and the
  session key that opened it, so a future module can check a player-signed close carried in `witness`. As first
  proposed: only the vault can provide this. The simplest form is an **agreed close** at the vault level, with
  no module and no reading, so every market gets it:
  - the player signs "close trade X for at least Y before time T";
  - the operator supplies an amount between Y and the trade's maximum;
  - the vault checks the signature against a live session key and pays it.

  The operator can sit on a signed close until its deadline, so the deadline is the player's protection.
  **Recommended: design it in now if cash-out is on your roadmap**, since adding it later means a new vault. It costs
  code size.
- **D3. The longest trade you ever intend. Deferred** (owner, 16 December 2026): `silenceSeconds` stays 6 hours. It sets `silenceSeconds`, which is also how long a player waits for the
  way out if the operator vanishes. **Recommended:** keep 6 hours unless a longer product is planned. For longer
  trades, see "For later: trades longer than a few hours need a due time per trade" below.
- **D4. Readings of other markets in the same event. Decided: no** (owner, 16 December 2026: if such markets exist
  later, publishing them is the oracle's responsibility). As recommended: no. A rule on two markets is a derived market
  whose line the oracle signs, as the F1 duel gap already is. Allowing other markets would move a safety check out of
  the vault and into every future module.
- **D5. Permissions scoped to modules. Skipped** (owner, 16 December 2026). As first proposed: the `Permission` names the modules its key may sign for, so a new module needs
  the user's new consent.
  - **The cost:** the stored permission is exactly 256 bits, so a scope would mean a second storage read on every
    open, unless fields are narrowed. Storing the per-trade maximum and the daily loss limit in 48 bits each would free
    32 bits for a mask of 32 modules.
  - **Recommended: yes, if that measures cheap.** It changes the signed `Permission` shape.
- **D6. Which entry modules ship** (your open question). The new interface means every module is rebuilt, so module 1
  cannot be reused as deployed.
  - **Recommended, conditionally:** ship only the timed-entry module, rebuilt, and no three-reading module, so the
    operator never chooses an entry.
  - **What it costs:** F1 and Dota trades enter one reading later, and every market needs the accept-then-book path.
  - **Three checks first, not yet run:** nothing in module 2 is crypto-specific, including a paused Dota clock; module
    2's open gas, measured; and parked orders against the one-open-trade rule and F1's pit hold.

### For later: trades longer than a few hours need a due time per trade (D3's follow-up)

**Agreed as the way forward when longer trades are wanted** (owner, 17 December 2026). Not built: InstantVault v1 as
deployed keeps the global window, and this needs a new vault.

**Why the deployed vault caps trade length.** `exit()` opens on either of two clocks, both `silenceSeconds` (6 hours,
`immutable`):

- **Operator silence:** no operator call for 6 hours. This is the way out if the operator vanishes, and it has nothing
  to do with trade length.
- **A stuck trade:** the player's newest open trade (`Player.lastOpenAt`) is 6 hours old. This catches an operator that
  is alive but sitting on one player's trades.

The vault doesn't know when each trade is due, because a trade's length lives in its module's `terms`. So the
stuck-trade clock uses one global window, and it opens on any trade still running at 6 hours. A trade longer than about
5 hours would hand its player a free exit with the stake back while it is still undecided. The venue also refuses
orders once the operator's last call is 5 hours old. Raising `silenceSeconds` would let longer trades in, but it makes
every stuck player wait longer. It is the wrong fix.

**The design: each trade carries its own due time.**

1. **The module states each trade's longest wall-clock length.** `open` returns it as a new value (`dueSeconds`),
   computed from the trade's terms. Each module keeps an `immutable` cap on it, so anyone can read the longest trade a
   module can make, as with `maxLateCap` today.
   - The length must include everything that can delay a result on that market. For a game clock, that's pauses, up to
     the engine's own timeout for returning a paused trade. For a market with trading hours, it's a close spanning the
     trade.
2. **The vault turns it into a due time** when the trade opens: `dueBy = order.deadline + dueSeconds + stuckGrace`.
   `stuckGrace` is a new constructor setting, the time the operator has to settle once a result exists (an hour, say).
3. **The player record keeps one number:** the latest `dueBy` of their open trades. It is updated with a `max` on each
   open. It replaces `lastOpenAt` in the same storage slot, so it costs no extra storage.
4. **The stuck-trade exit opens once that time has passed**, that is, once the player's last-due trade is overdue. A
   15-second trade and a 3-day trade can then share a vault.
5. **The operator-silence exit stays on its own clock** of a few hours. It no longer limits trade length, so it can be
   kept short, even shorter than 6 hours.

**What else changes:**

- **The rule-module interface** gains the extra return value, so every module is redeployed with the new vault.
- **The venue** refuses an order whose `dueBy` would exceed what the module's cap allows. It also changes its "no order
  near silence" rule to compare against the latest `dueBy`.
- **The engine** has to carry long trades across restarts and through market closes: chain rows are made per boot
  today, and the last 60 s of readings are kept in memory. Settling may need readings hours after entry.
- **Cash-out (D2)** becomes far more useful once trades last hours or days, so the two belong in the same vault.

**Cost:**

- **Code size.** InstantVault v1 is 354 bytes under the contract size limit (EIP-170). The new setting, the `max` on
  open and the changed exit check need room, which likely means trimming elsewhere.
- **A new audit of `exit()`**, the one function players rely on when everything else fails.

**When to do it:** as soon as a product needs trades longer than about 5 hours. Examples are day-long finance markets
(an index or FX pair "up at the close"), event markets, or anything settling the next day. Until then the global 6
hours costs nothing: today's trades last seconds to a minute.

## 6. Costs, stated up front

- **Code size.** 1,004 bytes are left under EIP-170. Each change is measured alone before choosing what moves out. If
  they do not fit, the candidates are the registry and key-rotation code and the public pure helpers, moved into
  libraries. Optimizer runs stay at 800, not lowered quietly.
- **Signed shapes.** `Order` and `EventReading` do not change. `Permission` changes only with D5. Builders and the
  engine's `eip712.rs` freeze on these, so they are settled first.
- **Every module is rebuilt** to the new interface, with a new pinned code hash.
- **Gas.** The gas suite is re-run and the per-trade change reported. A share in parts per million costs a
  multiplication; witness bytes cost calldata only when used.
- **Audit.** A wider interface on a vault that can never change makes the independent audit matter more.
- **Held meanwhile:** the shape of the engine's outbox rows and the move of the chain processes, until the shapes are
  settled. The engine work that does not depend on them carries on: BSC events and pools, readings, chain ids
  published ahead of time, accept-then-book, the practice rail and history.
