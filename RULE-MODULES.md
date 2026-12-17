# Rule modules: one vault, many bet shapes

Design for the next `InstantVault`, written 2 December 2026. **Built the same day** as v2 of the vault,
with the defaults under "Left to you", and tested; not deployed. It follows
"New game types" in [BSC-INTEGRATION.md](BSC-INTEGRATION.md): the vault cannot be changed once it
is deployed, so the way new games are added has to be designed in before the second testnet
vault and before mainnet.

> **Names.** Since 5 December 2026 the vault is `InstantVault` and module 1 is `UpDownModule` (was `LineModule`).
> This design uses those names; the map is in [AUDIT.md](AUDIT.md#v3-names-only).
>
> **Pools per event (InstantVault v1, 8 December 2026).** Modules did not change. What changed around them:
>
> - The oracle signs each reading inside a wrapper that names its event:
>   `EventReading(bytes32 eventId, Reading reading)`. The module-facing `Reading` (below) is unchanged, and the vault
>   hands modules only that. The vault checks that every reading a trade names is of the trade's event **and** market
>   (else `WrongMarket`) before it calls the module.
> - The signed order and the trade record gain `eventId` (before `marketId`): the pool the trade draws on. The
>   module's `open` and `decide` keep their signatures and never see it.
> - Module 1 is reused as deployed for the launch vault (`0x7c13…5920` on mainnet, `0xDEE7…981c` on testnet; the same
>   code hash): it holds no reference to any vault, so a v1 vault registers the same contract at deploy.
> - The house in the table below is now one pool per event, plus a treasury that backs nothing; see the README.

> **Graded results (InstantVault v1, 16 December 2026).** The owner asked for a vault that is generic for every future
> module's rules (VAULT-DESIGN-PROPOSAL.md, D1). The interface below is the first one; v1's is in `src/RuleModule.sol`:
>
> - `decide` answers two shares in parts per million, the part of the stake refunded with its fee and the share of the
>   rest's maximum paid, and a reason (a win is none refunded and all paid, a tie or a void all refunded), not Won,
>   Lost, Tied or Void. The vault does the arithmetic in integers (README, "What it holds").
> - `open` and `decide` are given the trade's price, read-only, and the operator's `witness` bytes; `decide` is also given
>   the trade's id and the session key that signed it (the cash-out door).
> - Each module has its own price ceiling, set with it at registration, in place of the vault-wide `maxPriceX100`.
> - The vault still keeps the money and the price: a module never sees an amount. Every module is rebuilt for it, so
>   the launch vault's module 1 is not reused.

## The idea

The vault keeps the money. A module decides trades.

Today the vault does both. It holds every balance, the house and the fees, and it also knows what
an Up/Down trade on a line is and how to prove its result. Every other kind of bet would need a
new vault, and a new vault splits the balance and the house.

After the change, the vault knows nothing about any game. It checks signatures, permissions,
limits and money, and it asks a module two questions: "may this trade open on these readings?"
and "how did this trade come out on these readings?". The module answers won, lost, tied or
void. The vault does all the arithmetic. Today's game becomes module 1, with no change to its
rules.

## What stays in the vault, and what moves

| Stays in the vault (any game) | Moves into a module (one bet shape) |
|---|---|
| Floats, house free and locked, fees, the fee ceiling and limit | What a side means (Up/Down, a team, over/under, an outcome index) |
| Standing permissions, session-key signatures, per-trade maximum, balance cap, daily loss limit | Which readings a trade opens on, and the checks on them (same market, entry lag) |
| The oracle's signature on every reading | How a result is proven from readings (first reading at or after a time, first change after entry, a final reading) |
| Price range, stake in whole units, the order's deadline, one id per order | When a result cannot be fairly read, so the trade is void (a reading too late) |
| The payout: won pays (stake − fee) × price, lost pays nothing, ties and voids return the whole stake | |
| Batches, the all-or-nothing rules, `exit`, epochs, pause, key rotation, operator voids | |

A module never sees an amount of money and never sends any. It returns an outcome. The worst a
wrong outcome can do is pay a trade that should have lost, or the reverse, and that is bounded by
the stake and the house liability the vault locked when the trade opened.

## The module interface

A module is a contract with no storage and no owner. The vault calls it with `staticcall`, so it
cannot change state or call back into the vault.

```solidity
interface IRuleModule {
    /// May this trade open? `side` and `terms` are what the player signed. `entry` are oracle readings the
    /// vault has already verified, all for the trade's match. Returns what the vault stores to decide the
    /// trade later (`state`), or a refusal code (0 = none).
    function open(bytes32 marketId, uint8 side, bytes calldata terms, Reading[] calldata entry)
        external view returns (bytes32 state, uint16 refusal);

    /// How did it come out? `state` is what `open` returned. `evidence` are verified readings of the
    /// trade's match. `NotYet` and a refusal code mean the evidence does not decide it: the vault refuses
    /// the item, as a bad proof is refused today.
    function decide(bytes32 marketId, uint8 side, bytes32 state, Reading[] calldata evidence)
        external view returns (Outcome outcome, bytes32 voidReason, uint16 refusal);
}

enum Outcome { NotYet, Won, Lost, Tied, Void }
```

- `state` is 32 bytes, kept inside the trade's record. Module 1 packs the entry lead, the entry
  `seq`, the settle time and the lateness limit into it. A module that needs more stores a hash
  there and asks for the preimage in `decide`.
- A module may return `Void` with a reason when the evidence proves the trade cannot be fairly
  decided: module 1 does this for a settle reading more than the signed limit late. Today that
  is an operator void the vault takes on trust. Under a module it is proven from the readings.
  The operator's own `voidTrades` stays, so audit finding A-05 (the operator can void a trade after
  seeing the result) is not closed by this alone.
- Each call to a module is capped at a fixed gas allowance. A module that reverts, runs out of
  gas, or returns something malformed is treated like a refusal.

## Readings become generic

```
Reading(bytes32 marketId, uint64 seq, int64 clock, bytes32 line)
```

(Since v1 the oracle signs it wrapped, `EventReading(bytes32 eventId, Reading reading)`, one signature per
`(event, market, seq)`; the module still receives the bare `Reading`.)

- `clock` widens to `int64`: seconds for Dota and F1, any rising counter for another game.
- `line` replaces `line`. It is 32 bytes the module decodes. Module 1 reads one signed 64-bit
  lead from it. A football module could read two scores; a race-winner module a final flag and a
  car number.
- The oracle signs exactly as today: one signature per `(market, seq)`, under the vault's
  EIP-712 domain. Which layout `line` uses is fixed per market by convention. Every market is
  created for one module, and its `marketId` is derived from the module id and the market key.

## The signed order

```
Order(address wallet, uint32 module, bytes32 eventId, bytes32 marketId, uint8 side, uint256 stake,
           uint16 minPriceX100, uint16 maxFeeBps, bytes terms, uint256 nonce, uint64 deadline)
```

(`eventId` since v1: the pool that backs the trade. It is the vault's, not the module's.)

- `module` names the rule the player accepts. A trade is only ever decided by that module.
- `terms` carries the module's own fields. For module 1 it is `(uint32 duration, uint64
  quotedSeq, uint32 entryLag, uint32 maxLate)`. Each game's timing therefore travels in what
  the player signs: Dota signs a 20 second lateness limit, F1 signs 3. This is the second change
  proposed in BSC-INTEGRATION.md, and it falls out of the design.
- Each module enforces hard caps on its own terms, fixed when the module is deployed (module 1:
  a lateness limit of at most 120 seconds, an entry lag of at most 10 readings). The vault has no
  game timing of its own any more: `maxOvershootSeconds` and `maxEntryLag` leave the
  constructor.
- `side` and `duration` leave the common fields; `side` is generic and `duration` is a term.
- EIP-712 hashes `terms` as `keccak256(terms)`, as the standard does for `bytes`.

## The trade record

```
TradeRecord(address wallet, uint32 module, bytes32 eventId, bytes32 marketId, uint8 side, uint64 stakeUnits,
           uint16 priceX100, uint16 feeBps, uint32 epoch, bytes32 state)
```

The vault still stores only its hash, so an open still costs one new storage slot. `TradeOpened`
carries the record, and settles and voids hand it back, as today.

## Void reasons

`voidTrades` takes any non-zero `bytes32` reason, such as `"pit_after"`, and records it in
`TradeVoided`. There is no fixed list. Every operator void returns the whole stake, so the reason
was never a protection. The engine's reason is posted as it is, and the mapping table in
BSC-INTEGRATION.md goes away. `voidTrades` never consults a module, so a trade under a faulty or
closed module can always be refunded. The player's `exit` stays as well.

## The module registry

| Action | Who | Delay | Notes |
|---|---|---|---|
| `proposeModule(id, address)` | admin | Starts the 24-hour key-change delay | Announced on chain with the time it can take effect |
| `addModule(id)` | admin | After the delay | Records the address and its code hash. An id is never reused |
| `closeModule(id)` | admin or guardian | None | No new trades under it. Open trades still settle, void and exit |
| `reopenModule(id)` | admin | None | Like `unpause`: the code was announced and added already, and is checked again. Changed from a 24-hour delay after review, so a mistaken guardian close cannot stop a race |
| Replace or remove a module | nobody | — | Not possible. A fixed module is a new id |

- The vault checks a module's code hash against the one recorded when it was added, once per
  batch. A proxy or a contract whose code can change is refused at registration and at every use.
- The 24-hour delay is the one the vault already uses for operator, oracle and guardian keys, so
  monitoring watches one kind of event.

## Flows

**Open.** The vault checks everything it checks today that is not about the game: deadline,
stake unit, permission, per-trade maximum, price range, fee, balance, daily loss, house. It checks
that the module is added, open, and has its recorded code hash. It trades `module.open` with the
entry readings the item names. A refusal rejects that trade alone (`OrderRejected` with the
module's code), as any other refusal does. Otherwise it stores the record with `state` and locks
the stake and liability.

**Settle.** The vault checks the record and the epoch as today. It trades `module.decide` with the
evidence readings the item names. Won, lost and tied move money as today. A void from the
module refunds the whole stake under the module's reason. `NotYet` or a refusal reverts the
batch, as a bad proof does today. An already-final trade is skipped, and so is a trade from an
exited epoch.

**Void.** No module is involved. The operator's reason is recorded, and the whole stake comes back.

## Why this does not add a new kind of risk

- **A module reaches only the trades signed for it.** The module id is in the order, the order
  digest is the trade id, and the record is hashed.
- **A module cannot move money.** It returns an outcome; the vault computes the payout within the
  amounts it locked at open. Floats, the free house and the fees are out of its reach.
- **A new module is visible a day ahead.** A compromised admin could register a module that
  decides badly, but only after an announced 24-hour wait. It reaches only trades that devices
  sign for it, within each player's daily loss limit. That is the reach the operator and the
  oracle already have together.
- **A broken module traps nothing.** Its trades can be voided by the operator or exited by the
  player, and neither consults the module.
- **A module cannot re-enter the vault.** It is called with `staticcall` and a gas cap.

## Gas

Each open and each settle gains one `staticcall` to the module. That adds the cold address on
the first trade of a batch (2,600) and the code-hash check, and after that the warm trade, the
encoding of `terms` and readings, and the module's own logic. My estimate was 3,000 to 6,000 gas
per trade on top of v1's 52,300 per open and 27,100 per settle.

**Measured** (each extra trade in a batch, 10 → 50, whole transaction): open 58,843 (+6,600),
settle 32,453 (+5,300) with shared readings, 47,240 with its own. Slightly above the estimate.
Module 1's own logic is about 2,300 of it; the rest is the trade, the code-hash check and the
longer order and record. At the plan's price that is about $0.0002 a trade more, about $0.0028
for a trade opened and settled.

## Module 1: today's line game

Module 1 holds today's rules unchanged:

- The outcome rule from `rules.rs`: Up if the line rose, Down if it fell, a tie if unchanged.
- The first-reading-at-or-after proof, with consecutive `seq`.
- The entry check against `quotedSeq`, with the signed entry lag.
- The signed lateness limit. Past it, the result is a proven void labelled `late_tick` instead of
  a reverted batch.

Dota and F1 both use module 1 with different terms. The rule-parity tests run against module 1.

## Shapes a later module could take

These are not designed here. They are listed to check that the interface carries them.

| Bet | `side` | `line` in a reading | Decided by |
|---|---|---|---|
| Next goal | Team A, team B | The two scores | The first reading whose score differs from the entry's, shown next to the reading before it |
| Over/under a fixed target at a time | Over, under | The total | The first reading at or after the time, as module 1 does |
| Which of several wins | An outcome index | A final flag and the winner | The reading the oracle marks final |

## Tests

Built: 238 tests pass (v1's ported plus 34 in `test/Modules.t.sol`), the invariants hold at
2,000 runs × 150 trades with two modules, and every fuzz test passes at 20,000 runs.

- The v1 tests run against the new vault, with module 1 standing in for today's rules. The rule
  parity with `rules.rs` is unchanged.
- **Registry:** propose, the delay to the second, add, close by admin and by guardian, reopen
  after the delay, ids never reused, the code-hash check.
- **Scope:**
  - An order signed for one module cannot be opened or decided under another.
  - Two modules run side by side in the invariant handler: module 1 and a toy module that
    returns random outcomes. The vault must stay solvent and balances must leave only to their
    owners whatever a module answers.
- **Hostile modules:** one that reverts, one that burns gas, one that returns a malformed answer,
  one that tries to write state. Each refuses its own trade and touches nothing else.
- **Void reasons:** any non-zero reason is accepted; zero is refused.
- **Gas:** the gas suite again, with the change against today's figures.

## Left to you

Built with the suggested answer to each: `bytes32` reasons, admin or guardian may close, 200,000
gas, and shipped before the second testnet vault. Module 1's caps were then set at deploy to the engine's own
largest values, 20 seconds and 3 readings, rather than the suggested 120 and 10.

1. **Label type for voids:** `bytes32` (a short readable text, my suggestion) or a number.
2. **Who may close a module:** admin and guardian, as proposed, or the admin alone.
3. **The gas allowance per module call:** 200,000 suggested. It bounds a misbehaving module, and
   a module needing more is a sign it is too complex.
4. **Module 1's hard caps:** a lateness limit of at most 120 seconds and an entry lag of at most
   10 readings are suggested.
5. **Whether this ships before the second testnet vault.** Without it, that vault keeps today's
   fixed rules, and a new bet shape later means another vault.

## Changes outside the contract

- **Engine and outbox:** orders carry `module` and `terms`. Readings carry `line` and an
  `int64` clock. Each settle row names its evidence readings instead of a fixed pair.
- **App:** the device signs the new order shape. Each market says which module it uses.
- **Audit:** the first independent audit covers the vault and module 1. Each later module is
  small and pure, and is audited on its own before it is added.
