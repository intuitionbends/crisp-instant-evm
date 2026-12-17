# crisp-instant-evm

Formerly `crisp-updown-contracts`; renamed on 5 December 2026 (the old GitHub URL redirects here).

`InstantVault`: the on-chain custody and settlement layer for Crisp's Instant Markets on BSC. It holds each player's
balance, a treasury, **one pool per event** (a race, a match, a game) and Crisp's fees, in USDT. It fills orders
signed by a player's session key, each opening a trade on its event's pool, and decides every payout from readings
signed by the oracle. The rules for each market type live in a **rule module** the vault calls; module 1,
[`UpDownModule`](src/modules/UpDownModule.sol), is Up/Down, restated from `crisp-instant/src/rules.rs`.

This is **InstantVault v1: one pool per event** (EIP-712 domain `InstantVault` version `1`). It replaces the
**launch vault** that has run on BSC mainnet since 6 December 2026 with one house pool for every market (source
`84c7441`; its signed messages say version `3`, from this repo's development count: UpDownVault, then rule modules,
then the Instant Markets names). The launch vault has no upgrade path, so v1 is a new contract at a new address, and
moving to it is planned in [MIGRATION-V1.md](MIGRATION-V1.md). What changed and why is in
[Pools per event](#pools-per-event); the review of the new surface is in [AUDIT.md](AUDIT.md#instantvault-v1-pools-per-event).
The Solana vault (`crisp-instant-solana`) makes the same change to the same spec, so the two chains behave alike.

```bash
forge build
forge test                                         # everything, 323 tests
forge test --match-contract Gas --isolate -vv      # the gas figures below
./test/fork/run.sh                                 # a real Kernel account on a local copy of BSC mainnet
./script/testnet-e2e.sh rehearse                   # the testnet end to end, on a local fork, with anvil's keys
```

Foundry 1.0, solc 0.8.28 (`via_ir`, optimizer **800 runs**, EVM `cancun`). The launch vault was built at 10,000 runs;
v1 needs fewer to fit EIP-170's 24,576-byte limit (see Not verified). `forge-std` v1.9.7 is vendored in `lib/`
(copied from a local checkout, not a submodule), and `foundry.toml` sets `offline = true`.

## Deployments

**BSC testnet (chain 97), InstantVault v1 (pools per event)**, deployed 2026-12-08 17:06 UTC from `4aa433e`, on the same
test USDT. Module 1 is the testnet UpDownModule below, reused (it holds no reference to any vault). The deployer is the
admin, guardian, fee recipient and, on testnet only, the allocator; the operator and oracle are the testnet keys below.
Record: [deployments/bsc-testnet-instant-v1.json](deployments/bsc-testnet-instant-v1.json).

| Contract | Address |
|---|---|
| InstantVault v1 | [`0x7355254CE6B801F24E5521736f6D4EA9A0746721`](https://testnet.bscscan.com/address/0x7355254CE6B801F24E5521736f6D4EA9A0746721) |
| UpDownModule (module 1, reused) | [`0xDEE7738339020665231Fd8dC5Bab52aF0D21981c`](https://testnet.bscscan.com/address/0xDEE7738339020665231Fd8dC5Bab52aF0D21981c) |

**End to end on it** (`script/testnet-e2e.sh`, 2026-12-08 17:32 to 17:34 UTC): 40 transactions, all successful. Pools for
two events open at once; one batch filled two trades on each, each on its own event's reading, and refused three orders
on chain in the same batch (24 `PoolClosed` for an event with no pool, 15 `WrongMarket` for an order of one event naming
the other's reading, 10 `HouseShort` on the small pool while the other could have paid); a top-up and a sweep; one settle
batch across both events (each pool paid its winner and kept its loser's stake, fees per pool); a void; fees swept, both
pools closed, every player withdrawn, the fees paid out. At the end the vault's tUSDT (2,000.90) equalled its books
(treasury 2,000.90, no pool, no balance, no fee) exactly. The transactions are in the record. Exit and `releaseStale`
need six hours of operator silence on these settings, so they were left to the unit, invariant and fork tests.

**BSC mainnet (chain 56), the launch vault**, deployed 2026-12-06 from `84c7441` (EIP-712 version `3`), with a Safe as
admin: InstantVault [`0x032133F278A04203935358f1C810190BB9Cb19Da`](https://bscscan.com/address/0x032133F278A04203935358f1C810190BB9Cb19Da#code)
and UpDownModule (module 1) [`0x7c13573ADEef58Db7330981B811aF05644E25920`](https://bscscan.com/address/0x7c13573ADEef58Db7330981B811aF05644E25920#code),
both verified on BscScan. The launch vault is empty and retires (owner, 16 December 2026). v1 does not reuse its
module 1: v1's module interface changed (graded results, witness bytes, the trade's id and key), so the deploy script
deploys new modules.

**BSC testnet (chain 97), the launch build** (EIP-712 version `3`), deployed 2026-12-05 16:50 UTC from `84c7441`, on
the same test USDT. Its house pool holds 1,000 tUSDT and its fee ceiling is 1%. Record:
[deployments/bsc-testnet-v3.json](deployments/bsc-testnet-v3.json).

| Contract | Address |
|---|---|
| InstantVault (launch build) | [`0x4f3c63E863C1F8680E27cDcBfe7fA8B20Aef8539`](https://testnet.bscscan.com/address/0x4f3c63E863C1F8680E27cDcBfe7fA8B20Aef8539) |
| UpDownModule (module 1; caps 20 s, 3 readings) | [`0xDEE7738339020665231Fd8dC5Bab52aF0D21981c`](https://testnet.bscscan.com/address/0xDEE7738339020665231Fd8dC5Bab52aF0D21981c) |

**BSC testnet (chain 97), UpDownVault with rule modules** (EIP-712 version `2`), deployed 2026-12-02 from `ea62082`,
on the same test USDT. Record: [deployments/bsc-testnet-v2.json](deployments/bsc-testnet-v2.json).

| Contract | Address | Source on Sourcify |
|---|---|---|
| UpDownVault | [`0xAed0C5B61005039BF60b98c86A84B961822c6E92`](https://testnet.bscscan.com/address/0xAed0C5B61005039BF60b98c86A84B961822c6E92) | [exact match](https://repo.sourcify.dev/97/0xAed0C5B61005039BF60b98c86A84B961822c6E92) |
| LineModule (module 1; caps 20 s, 3 readings) | [`0x75908873836bc2eD202A18f3aC949E7123DAF9e5`](https://testnet.bscscan.com/address/0x75908873836bc2eD202A18f3aC949E7123DAF9e5) | [exact match](https://repo.sourcify.dev/97/0x75908873836bc2eD202A18f3aC949E7123DAF9e5) |

**BSC testnet (chain 97), the first sharing deploy** (UpDownVault, EIP-712 version `1`), deployed 2026-11-26, kept for
the record: no rule modules and A-15 not fixed (see [AUDIT.md](AUDIT.md)).

| Contract | Address and verified source on BscScan | Also on Sourcify |
|---|---|---|
| UpDownVault | [`0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6`](https://testnet.bscscan.com/address/0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6#code) | [exact match](https://repo.sourcify.dev/97/0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6) |
| TestUSDT (tUSDT, 18 decimals, anyone can mint) | [`0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570`](https://testnet.bscscan.com/address/0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570#code) | [exact match](https://repo.sourcify.dev/97/0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570) |

Testnet roles: admin, guardian and fee recipient are the deployer `0x599db79A2f192A14bfef857462025014305AB33c`; the
operator is `0xD97d8C0451FCC2ef4078cdE3628fCd3Aa12220bF` and the oracle `0x9596702B27dD4b8F126c21383e298363410e9487`.
Their keys are encrypted keystores on the owner's machine. Settings are the tested values in
[script/DeployInstantVault.s.sol](script/DeployInstantVault.s.sol), including the 24-hour key-change delay; the fee
ceiling starts at 0.

To deploy v1 to testnet: `./script/deploy-testnet.sh` (asks for the deployer keystore password). Then
`./script/testnet-e2e.sh 0x<vault>` runs the end to end (asks for the deployer, operator and oracle passwords).
`script/deploy-mainnet.sh` is the mainnet deploy, for the migration only. Earlier contracts were verified on BscScan
through its web form (Standard-JSON-Input, compiler v0.8.28+commit.7893614a, "No License") and on Sourcify through its
v2 API (Foundry 1.0's built-in Sourcify step fails against Sourcify's current API).

## What it holds

Four balances in one token, kept apart:

| Balance | Where | Moves by |
|---|---|---|
| A player's balance | `players[w].balance` (free) and `openStakeUnits` (staked in open trades) | `deposit` in; `withdraw` and `exit` out, to the player's own wallet only (the wallet's own `withdraw` after the wallet delay: see [The wallet delay](#the-wallet-delay)). One balance per player, shared across every event |
| The treasury | `treasury` | `fundHouse` and `withdrawHouse` (admin); the allocator moves it to and from pools |
| One pool per event | `pools[eventId]`: `freeUnits`, `lockedUnits`, `feeUnits`, `openTrades`, `open` (in units) | The allocator opens, tops up, sweeps and closes it, from and to the treasury only; every open trade of the event locks its liability there; wins are paid from it, losses kept in it |
| Accrued fees | `state.fees` (the fee balance) | Fees accrue in each trade's pool, and move here when the pool is swept or closed; `withdrawFees()` pays all of it to `feeRecipient` |

At every moment the vault's USDT equals treasury + every pool (free, locked and fees) + every player's balance and
open stakes + the fee balance, exactly, apart from tokens sent to it directly (the invariant tests check this).

**Units.** Signed messages and balances are in token base units (18 decimals). A trade's stake, fee, payout and
liability, and a pool's books, are counted in whole `unit`s (`1e16` = one cent): a stake must be a whole number of
units, the fee and the payout round to a unit, and a pool move must be whole units. This is the engine's "rounded
down to a whole coin", with one coin as one cent.

**What a trade locks.** The player's whole stake comes out of the balance. The trade's event pool locks
`liability = payout(stake − fee) − (stake − fee)` from its free money. Together they cover the full payout plus the
fee, so a win can always be paid. When it settles:

A trade's module decides it with two shares, each in parts per million: the part of the stake refunded (with the same
part of its fee), and the share of the rest's maximum payout that is paid. The vault does the arithmetic
(`settled`), in whole units, each step rounded down, the rounding staying in the pool:

```
fee     = feeOf(stake, feeBps)              net     = stake − fee
pay     = net × price / 100                 (the most it can pay; the pool locked pay − net at open)
netBack = net × refundPpm / 1,000,000       feeBack = fee × refundPpm / 1,000,000
won     = (net − netBack) × price / 100 × sharePpm / 1,000,000
back    = netBack + feeBack + won           to the player
feeKept = fee − feeBack                     to the pool's fees
gain    = pay − netBack − won               to the pool's free money (its lock back and the rest)
```

`back + feeKept + gain` always equals the stake plus the lock, and `gain` is never negative. No step uses anything but
integers; the engine and the operator restate it exactly, never in floating point.

| Decision (refunded, paid) | Player gets | Its event's pool | Fees (in the pool) |
|---|---|---|---|
| Won (0, all) | `(stake − fee) × price`, rounded down | pays its liability | `+ fee` |
| Lost (0, none) | nothing | gets back its liability and keeps `stake − fee` | `+ fee` |
| A tie, a reading too late, any void the module proves (all, none) | the whole stake, fee included | liability released | nothing |
| A half-loss (half, none) | half the stake after fee and half the fee | keeps the other half, liability released | `+` half the fee |
| A half-win (half, all) | half back with half the fee, and the other half's payout | pays the rest | `+` half the fee |
| Any other mix | as the formula | as the formula | `+ feeKept` |
| Voided by the operator (`voidTrades`) | the whole stake, fee included | liability released | nothing |

## Pools per event

**Why.** The launch vault backed every market from one house pool and relied on the engine's off-chain loss budget
(`stake_that_fits`) to cap what one race or match could lose. v1 enforces the cap on chain: a trade draws only on
its own event's pool, so an event that goes as badly as possible loses its pool and nothing else, whatever the engine
does. All of an event's markets share that pool, so liquidity is never split per moment.

**Lifecycle**, by the allocator only, free money only, whole units only, also while paused. No pool move transfers a
token: the treasury and the pools are the vault's own books.

| Function | Does |
|---|---|
| `openPool(eventId, amount)` | Opens the event's pool with `amount` from the treasury (may be 0). The event id may not be zero; an open pool cannot be opened again; a closed one can |
| `fundPool(eventId, amount)` | Tops up an open pool from the treasury |
| `sweepPool(eventId, amount)` | Moves `amount` of the pool's free money back to the treasury (`type(uint256).max` = all of it, 0 = none) and **all its accrued fees to the fee balance**. Locked money never moves |
| `closePool(eventId)` | Only with no open trade (handed-back ones included) and nothing locked: free money back to the treasury, fees to the fee balance, the pool closed with all its books zero |

**The allocator** is a key of its own (`Role.Allocator`), rotated behind `keyChangeDelay` like the operator, oracle and
guardian, and never the same key as the operator or the oracle. It cannot fill, settle or void, withdraw the treasury,
touch a player's balance or send anything out of the vault; the worst a stolen allocator key can do alone is move free
money between the treasury and pools (for example sweep every pool, which makes new orders refuse `HouseShort`) until
the admin rotates it out. Funding one pool with too much is only a risk together with a misbehaving operator.

**Event binding.** The order a session key signs carries `eventId`; the oracle signs every reading as an
`EventReading` (event id + the module-facing `Reading`, unchanged). Entry and evidence readings must be of the
trade's event and market; a reading of another event is refused as `WrongMarket`, like a reading of another market.
The trade records its event, so settle, void and stale release move money only in its own pool. Modules never see the
event id.

**Refusals.** `PoolClosed` (24) when the order's event has no open pool; `HouseShort` (10) now means the event's pool
cannot cover the trade's worst case, however rich the treasury or another pool. Both are checked after the daily loss
limit and before the module, in this order, on both chains.

**Exit with pools.** `exit` pays the player at once, as before, and bumps the epoch; it no longer releases any pool
money. Each trade it hands back keeps its lock in its own pool until it is released: by a settle or void that names it
(skipped `StaleTrade`, as before, and now its lock goes back to its pool, with `StaleReleased`), or by anyone through
`releaseStale(trades)`. The vault keeps no list of a player's trades, so releasing at exit would cost every open and
settle about 5,000 gas more, or make exit take every open trade; released later, exit stays O(1) and a trade costs
nothing extra. A pool with unreleased trades cannot close until they are released (the allocator, or anyone, calls
`releaseStale` with the records from `TradeOpened`).

## Functions

| Function | Caller | Checks |
|---|---|---|
| `authorise(Permission, sig)` | operator | Signed by the wallet: ERC-1271 if it has code (Kernel), else plain ECDSA. Not expired. Nonce greater than the last one for that session key, so an old permission cannot be replayed. Works while paused |
| `deposit(wallet, sessionKey, amount)` | operator | Not paused. The session key's permission is live. Balance + open stakes + amount ≤ its balance cap. Pulls from the wallet |
| `openTrades(fills, readings)` | operator | Not paused. Every reading signed by the oracle for its event. Per order: deadline, stake a whole unit; not filled before; the operator's witness at most `MAX_WITNESS_BYTES`; order signed by a live session key of the wallet; stake ≤ per-trade maximum; price ≥ the signed minimum and within 1.01 to the order's module's own ceiling; fee ≤ the ceiling and ≤ the signed maximum; balance covers the stake; daily loss limit; **the order's event has an open pool, and its free money covers the liability**; the order's module is registered, open and unchanged; its entry readings are of the order's event and market; then the module accepts the side, the terms and the entry readings (for module 1: side 0 or 1, duration > 0, lateness and entry lag within the module's caps, one entry reading within the entry lag after the quoted one). An order that fails any check is rejected on its own (`OrderRejected`, with the module's code if it refused) and the rest open |
| `settleTrades(items, readings)` | operator | Every reading signed by the oracle. Per trade: the record matches the stored hash and the player's epoch; the evidence readings are of the trade's event and market; the witness at most `MAX_WITNESS_BYTES`; the trade's module decides it, paid a share of the maximum or refunded (for module 1: the first reading at or after the settle time, see below; a win pays the whole share, a loss none, a tie and a reading later than the signed lateness are refunds, `tie` and `late_tick`). Money moves in the trade's own pool. Works while paused |
| `voidTrades(items)` | operator | A non-zero `bytes32` reason (the engine's void reason); the record matches and is current. Refund only; the lock goes back to the trade's pool. Works while paused |
| `withdraw(wallet, amount)` | operator or the wallet | Free balance only (never open stake), sent to `wallet`. `type(uint256).max` means all. The operator's is immediate. The wallet's own needs a `requestWithdrawal` that has waited `walletDelaySeconds`, and uses it up (one request, one withdrawal); amount 0 takes the request back at any time. Works while paused |
| `requestWithdrawal()` | the wallet | Starts the wallet delay: the wallet's own `withdraw` opens `walletDelaySeconds` from now. Moves and sets aside nothing. A new request starts the wait again; nothing the operator does sets, clears or delays it. Works while paused |
| `exit()` | the wallet | The operator has been silent for `silenceSeconds`, **or** the caller's newest open trade is that old. Hands back every open trade (stake returned) and sends the whole balance to the caller; the trades' locks stay in their pools until released. Clears a withdrawal request. Works while paused |
| `releaseStale(trades)` | anyone | Returns the locks of trades an exit handed back to their own pools. Already-final ones are skipped; a live trade or a wrong record reverts `NotStale(index)`. Works while paused |
| `revoke(sessionKey)` | the wallet | Ends one of its own session keys' permission `walletDelaySeconds` from now (or when it was due to end, if sooner; never later). Trades already open stand |
| `fundHouse(amount)` | admin | Pulls from the admin into the treasury |
| `withdrawHouse(to, amount)` | admin | Treasury money only: never a pool's, a player's or the fees |
| `openPool`, `fundPool`, `sweepPool`, `closePool` | allocator | See [Pools per event](#pools-per-event). Work while paused |
| `setFeeBps(bps)` | admin | ≤ `feeLimitBps`. Applies to trades opened afterwards: each trade keeps its own rate |
| `setFeeRecipient(to)` | admin | Not zero |
| `transferAdmin(to)`, `acceptAdmin()` | admin, then the new admin | Two steps; `transferAdmin(address(0))` cancels |
| `withdrawFees()` | anyone | No arguments; pays the whole fee balance to `feeRecipient`. Works while paused |
| `pause()` | guardian | Stops `deposit` and `openTrades` only |
| `unpause()` | admin | Not in the brief; see Departures |
| `proposeKey(role, key)` | admin | Proposes a new operator, oracle, guardian or allocator key. Not zero; the operator, oracle and allocator must be three different keys. Announced with `KeyChangeProposed` and the earliest time it can take effect (`keyChangeDelay` from now). A new proposal for the role restarts the delay |
| `executeKey(role)` | admin | Puts the proposed key in place once the delay has passed (rechecks that the operator, oracle and allocator differ) |
| `cancelKey(role)` | admin | Withdraws a proposal before it takes effect |
| `proposeModule(id, impl, maxPriceX100)` | admin | An id never used before, a contract with code, a price ceiling of at least 1.01. Its code hash and ceiling are pinned. Announced with `ModuleProposed` and the earliest time it can be added (`keyChangeDelay` from now) |
| `addModule(id)`, `cancelModule(id)` | admin | Adds it once the delay has passed (rechecks the code hash), or withdraws the proposal |
| `closeModule(id)` | admin or guardian | Stops the module opening new trades at once. Its open trades still settle, void and exit |
| `reopenModule(id)` | admin | Reopens a closed module at once, like `unpause` (its code is checked again). The guardian can close but never reopen |

**How batches fail.** In `openTrades` each order stands alone: one that fails a check emits
`OrderRejected(id, wallet, eventId, index, reason, code)`, takes nothing, and the rest open. The engine returns that
stake as `chain_rejected`. In `settleTrades` and `voidTrades`, a trade that is already final (a retried batch) or
belongs to an epoch its player has exited is passed over with `TradeSkipped(id, index, reason)` (an exited one also
has its lock returned to its pool: `StaleReleased`). Anything else there means the operator sent wrong data (a forged
record, evidence the module does not accept or of another event, an empty void reason), so it reverts the whole batch
with `SettleRefused(index, reason, code)` or `VoidRefused(index, reason)`. A reading the oracle did not sign reverts any
batch with `BadReading(index)`.

The money rules are public pure functions on the vault (`payout`, `returned`, `liability`, `feeOf`), and module 1's
rule is `UpDownModule.outcome`. Settlement uses them, so the parity tests check the code that moves money.

## The wallet delay

**Why.** Every order the vault fills was accepted by the operator first, and lands a moment later (a batch, then a
block). The operator books it on the balance it knows. Before this change a wallet held two levers that could make that
open fail after it was accepted: `withdraw` (the open is refused `BalanceShort`) and `revoke` (`NoPermission`). A
wallet that held its own key, a builder's user, could pull either one once the first second after its entry had gone
against it: the open was refused and the operator returned the stake. That is a free cancel of every trade that looks
like losing. On BTC 15-second trades, knowing the next second wins about 60% of the time.

**The change** (16 December 2026, before v1's first mainnet deploy). Both levers wait `walletDelaySeconds`, a
constructor setting (10 minutes in the deploy script):

- `requestWithdrawal()` starts the wait. It moves nothing and sets nothing aside, so every order already accepted
  still lands. Once the wait is over, the wallet's own `withdraw` opens, once. Amount 0 takes the request back.
- `revoke(key)` ends the key's permission `walletDelaySeconds` from now instead of at once.
- The operator's `withdraw` stays immediate, and goes to the wallet and nowhere else. So does `exit` after operator
  silence, the way out that needs no operator.

**What it leaves to the operator** (each pinned by a `test_residual_` test in `test/audit/Audit.t.sol`):

1. **A matured request is an instant withdrawal again.** The operator accepts no order from a wallet while it has a
   request: from the `WithdrawalRequested` event until it is used (`Withdrawn` by the wallet) or taken back
   (`WithdrawalRequested` with 0). After a restart, and once a minute, it reads each wallet's `withdrawableAt` from chain. The
   delay must be above the longest an accepted order may wait to land (the order lifetime the operator accepts, 120 s
   on BSC today); what is left of it is how late the operator may learn of a request, and it refuses vault orders when
   it has heard nothing that recent.
2. **Exit after operator silence.** `exit` opens after `silenceSeconds` with no operator call and empties the balance
   at once. The operator calls well inside that even when idle (an empty `voidTrades` changes nothing else), and
   accepts no order while its last call is near `silenceSeconds` old, or from a wallet whose newest open trade is.
3. **A newer permission replaces the old one at once.** One with smaller limits or an earlier end makes an accepted
   order fail. The wallet signs it, but only the operator lands it: the operator holds a new permission back until the
   wallet's accepted orders have landed.

The operator also stops taking a key's orders as soon as it sees `Revoked`: only the operator submits orders, so a
stolen session key is dead from then, whatever the delay.

**Cost.** `withdrawableAt` sits in the second slot of `Player`, which an open already reads, so opens and settles cost
what they did. The vault's code grew by 544 bytes (23,572 at 800 runs, 1,004 under the limit).

## Rule modules

A module is a contract with two view functions, called with `staticcall` and at most `moduleGasLimit` gas:

- `open(marketId, side, terms, priceX100, entryReadings, witness)` returns the state to keep for the trade, or a
  refusal code.
- `decide(tradeId, sessionKey, marketId, side, state, priceX100, evidenceReadings, witness)` returns the part of the
  stake refunded with its fee (`refundPpm`), the share of the rest's maximum payout paid (`sharePpm`), a `bytes32`
  reason (which a refund must have), or a non-zero refusal code (this evidence does not decide it).

**The vault is the core; a module is a market rule** (VAULT-DESIGN-PROPOSAL.md, decided 16 December 2026). The vault
keeps the money and the price: it computes the maximum payout, locks it in the trade's event pool at open, and pays a
module's share of it, so a module never sees an amount and can never pay more than was locked. A module owns its market's
rule: what a side and the terms mean, when a trade enters and how that is proven, how it is decided, and its own caps.

- **Graded results and fee-proportional refunds.** A decision is two shares, so a payout that grows with the line, a
  half-win, a half-loss or a dead heat is exact, and a refunded part takes back the same part of its fee. A module is
  given the price, read-only, to work such shares out.
- **Witness bytes.** The operator may hand a module up to `MAX_WITNESS_BYTES` of extra data at open and at settle, as
  the module's terms say: a module can keep its state as a commitment and receive the data back, so it is not limited
  to 32 bytes.
- **A price ceiling per module**, pinned at registration with the module.
- **The cash-out door.** `decide` is given the trade's id and the session key that signed its order, so a later module
  can check a close the player signed with that key, carried in the witness. Nothing uses it yet; it costs no new vault.
- **Opinions kept:** house against player only; modules hold no storage; one token, one fee rule, one pool per event;
  a trade reads only its own market (a market built from two others is the oracle's to publish); no trade longer than
  `silenceSeconds`.

The vault keeps the money, players, pools, limits, signatures and the registry. A new market type is a new module,
added by the admin after `keyChangeDelay`, and applies only to orders that name its id. Module ids are never
reused. The design and its reasoning are in [RULE-MODULES.md](RULE-MODULES.md). Pools changed nothing for modules:
they never see the event id. The graded results of 16 December 2026 changed the interface, so every module is
rebuilt for v1.

## Signed messages

EIP-712, domain `InstantVault` / `1` / chain id / vault address. The domain is rebuilt if the chain id changes.

```
Permission(address wallet,address sessionKey,uint256 balanceCap,uint256 perTradeMax,uint256 dailyLossLimit,uint64 validUntil,uint64 nonce)
Order(address wallet,uint32 module,bytes32 eventId,bytes32 marketId,uint8 side,uint256 stake,uint16 minPriceX100,uint16 maxFeeBps,bytes terms,uint256 nonce,uint64 deadline)
EventReading(bytes32 eventId,Reading reading)Reading(bytes32 marketId,uint64 seq,int64 clock,bytes32 line)
```

- **What changed from the launch vault:** the domain version (`3` → `1`); `Order` gained `eventId` before `marketId`;
  the oracle signs an `EventReading` (primary type) wrapping the unchanged `Reading` as a nested struct, instead of
  a bare `Reading`. `Permission` is unchanged. No launch-vault signature verifies on v1, and v1's domain is unique
  anyway, since the verifying contract is part of it.
- `eventId` is the engine's id for the event (a race, a match), non-zero, as 32 bytes; the engine numbers its events
  as it numbers its markets (see [INTEGRATION-V1.md](INTEGRATION-V1.md)). It names the pool the trade draws on.
- `stake`, `balanceCap`, `perTradeMax` and `dailyLossLimit` are token base units. `maxFeeBps` is the player's fee limit.
- `module`, `side` and `terms` belong to the module. For module 1, `side` 0 is Up and 1 is Down, and `terms` is
  `abi.encode(uint32 duration, uint64 quotedSeq, uint32 entryLag, uint32 maxLate)`: the trade's duration in seconds,
  the sequence number of the reading the player's quote was priced on, how many readings later the entry may be, and
  how late in seconds the settle reading may be before the trade is void. Each game sets its own (F1 3 s, Dota 20 s).
- A reading's `line` belongs to the module. For module 1 it is `abi.encode(int64 line)`.
- **Outcome codes.** `TradeSettled.outcome` is 1 Won, 2 Lost, 3 Tied. 0 (`NotYet`) and 4 (`Void`) are never emitted
  there: a void emits `TradeVoided`.
- **A trade's id is the digest of its order.** The vault fills a digest once and keeps it marked after settling, so
  an order cannot be replayed (not even into a pool reopened under the same event id). The nonce makes otherwise
  identical orders distinct. The engine's `requestId` maps to it naturally.
- Session-key and oracle signatures are 65-byte ECDSA; malleable (high-s) signatures are refused.
- `test/Eip712.t.sol` checks all three digests against signatures made by `cast wallet sign --data` (alloy's
  EIP-712, a separate implementation) from the JSON in `test/fixtures/`.

**Events.** `TradeOpened(id, wallet, eventId, sessionKey, trade)`, `TradeSettled(id, wallet, eventId, outcome,
returned, fee)`, `TradeVoided(id, wallet, eventId, reason, returned)` and `OrderRejected(id, wallet, eventId, index,
why, code)` carry the event id as their third indexed topic, so logs can be filtered by event. New:
`PoolOpened(eventId, by, amount)`, `PoolFunded(eventId, by, amount)`, `PoolSwept(eventId, by, amount, fees)`,
`PoolClosed(eventId, by, amount, fees)` and `StaleReleased(id, wallet, eventId, released)`. `TradeSkipped(id, index,
why)` is unchanged: an already-final trade's record is no longer stored, so its event cannot be checked there.
`HouseFunded` and `HouseWithdrawn` now mean money into and out of the treasury.

## Proving the settle reading is the first at or after the settle time (module 1)

`settleAt` = the entry reading's clock + the trade's duration. A settle names two oracle readings of the trade's event
and market:

1. `settle.seq == prev.seq + 1`: consecutive sequence numbers, so no reading lies between them;
2. `prev.clock < settleAt <= settle.clock`: `prev` is before the settle time and `settle` is at or after it;
3. `prev.seq >= entrySeq`: both come after the trade opened (`prev` may be the entry reading itself);
4. If `settle.clock − settleAt` is more than the trade's signed `maxLate`, the module returns a void with the reason
   `late_tick`, as the engine does. The proof is the same pair, so a late void needs no trust in the operator.

This rests on the oracle signing one reading per sequence number per market. The plan's anchored roots make a second,
conflicting reading for the same number publicly detectable, but the vault does not check them. Readings verified
once per batch serve every trade that names them, so a reading that decides fifty trades is checked once.

**What it cannot prove.** If the match clock passed the settle time, went backwards, then passed it again, there are
two crossing pairs and the vault cannot tell which was first. The engine voids such a trade (`clock_rewound`). The
vault relies on the operator doing the same: one more place where the oracle and operator are trusted, as the plan
says they are.

## Daily loss limit

Counted per player per day, in units: stakes lost (full stake, fee included) less profit on wins, with ties and
voids counting nothing. A new order is refused if today's loss so far + every open stake + the new stake would pass
the limit of the permission that signed it. A day in profit counts as 0 here, so open stakes alone never pass the
limit, and a trade opened before midnight cannot push the next day past it (A-15 in [AUDIT.md](AUDIT.md)). Open
stakes count as already lost, so the limit holds even if every open trade loses. The day is
`(block.timestamp + dayOffsetSeconds) / 1 day`. The limit is per player across every event.

## Parameters for the owner to set

None of these are final. Each is a constructor field (`InstantVault.Config`) or a named constant. The tests use the
values shown.

| Parameter | Kind | Test value | Suggested or note |
|---|---|---|---|
| `feeLimitBps`: fixed fee limit | constructor | 500 | 5% suggested by the plan; `setFeeBps` can never pass it |
| `feeRoundsUp`: fee rounding | constructor | false | Down to the unit suggested (a stake under $1 at 1% pays no fee). `true` rounds up |
| `unit`: the rounding unit for stake, fee, payout and pool books | constructor | `1e16` (one cent) | The plan's "cents". With a smaller unit, open stakes per player cap at 2^48 units and a pool's books at 2^64 units |
| `silenceSeconds`: operator silence before `exit` | constructor | 6 hours | Also how old a player's newest open trade must be to exit while the operator is otherwise active |
| `dayOffsetSeconds`: day boundary for the daily loss limit | constructor | 28,800 (midnight UTC+8) | 0 is midnight UTC. The engine's PnL day is Asia/Kuala_Lumpur |
| Price ceiling, per module (was the vault-wide `maxPriceX100`) | each module, at registration | 500 | The deploy script gives modules 1 and 2 10.00x each. The engine quotes up to 8.50x on Dota and 7.91x on F1. A market needing more arrives as a module with its own. At most 655.35x (`uint16`) |
| `MAX_WITNESS_BYTES` | constant | 1,024 | The most extra data the operator may hand a module for one trade |
| `moduleGasLimit`: gas each module call gets | constructor | 200,000 | Module 1 uses about 2,300. At least 50,000. Fixed at deploy. A batch's gas limit must leave this much at each module call, so size batch gas from an estimate, not from gas used |
| Initial modules | constructor | the launch UpDownModule reused as id 1 (`UPDOWN_MODULE`); tests use `UpDownModule(120, 10)` | Registered at deploy without the delay; later ones go through `proposeModule` |
| Module 1 caps: `maxLateCap`, `maxEntryLagCap` | `UpDownModule` constructor | 20 s, 3 readings (deployed) | The most a signed `maxLate` and `entryLag` may say. The signer still sets each game's own value |
| Per-trade timing: duration, `maxLate`, `entryLag` | signed in each order's terms | 30 s, 20 s, 3 | Set by the engine per game, signed by the session key |
| `keyChangeDelay`: wait before a new operator, oracle, guardian or allocator key takes effect | constructor | 24 hours | **Chosen: 24 hours.** Must be above 0 and is fixed at deploy |
| `walletDelaySeconds`: how long a wallet's own `withdraw` waits after its request, and a `revoke` before the key stops | constructor | 10 minutes | **Suggested: 10 minutes.** Must be above 0 and above the longest an accepted order may wait to land plus how late the operator may learn of a request. Fixed at deploy. The operator's own withdrawal stays immediate |
| `admin`, `operator`, `oracle`, `guardian`, `allocator`, `feeRecipient` | constructor | test addresses | The operator, the oracle and the allocator must be three different keys. Operator, oracle, guardian and allocator change by `proposeKey` after the delay; the admin by its two-step handover; the fee recipient by `setFeeRecipient`. The allocator is meant to be a hot key the console's pool moves go through (see INTEGRATION-V1.md), not the Safe |
| Pool sizes | allocator | per event | Each event's pool is its loss cap: the engine's per-race budget becomes the pool's funding |
| Void reasons | free `bytes32` | `"match_gone"`, `"late_tick"`… | Any non-zero reason is accepted, so new games bring their own without a contract change |
| `MIN_PRICE_X100` | constant | 101 | A price must pay more than the stake |

The fee ceiling (`setFeeBps`) starts at 0 on deploy, so no trade can carry a fee until the admin sets it. The
treasury starts empty and no pool is open, so nothing can trade until the admin funds the treasury and the allocator
opens a pool.

## Measured gas

Measured with `forge test --match-contract Gas --isolate -vv`, which runs each vault call as its own transaction
with cold storage, as on chain. Figures are **whole-transaction gas**, including the 21,000 base and calldata. Each
player has one open trade (the engine's rule), so every trade in a batch touches a different, cold player.
"Returning" means the player has traded before. All trades are module 1. The launch vault's figures were measured on
the same machine with the same harness at `84c7441`.

| Per trade | Batch of 1 | Batch of 10 | Batch of 50 | Launch vault, batch of 50 |
|---|---|---|---|---|
| Open, one event | 111,513 | 68,173 | **64,897** | 59,770 |
| Open, two events alternating | | 69,444 | 65,159 | |
| Settle, one reading pair per event | 95,971 | 44,276 | **39,981** | 33,671 |
| Settle, two events alternating | | 46,343 | 40,405 | |
| Settle, each trade with its own reading pair | | 58,510 | 55,792 | 48,125 |
| Settle, player's first ever | | 61,513 | 57,216 | 50,701 |

So v1 costs about **3,500 more per open (+6%) and 2,900 more per settle (+9%)** in a batch of 50. About 500 and 400 of
that is the lower optimizer setting (the launch vault rebuilt at 800 runs measures 60,298 and 34,063); the rest is the
event id (in the order's digest, every reading's digest and check, the trade record and an extra indexed topic on each
trade event, about 400 to 650 gas each) and the pool's books (one slot, written once at the cold price per batch and
pool, then about 300 gas per further trade). A second event in the batch adds a second cold pool slot. At the plan's
price (about $0.003 per 100k gas), a trade opened and settled in a batch of 50 costs about $0.0030.

## Tests

| Suite | What it covers | Result |
|---|---|---|
| `test/InstantVault.t.sol` | Every function, and every revert or rejection: each custom error and each `Refusal` reason, with its index in the batch; pool refusals and their place in the check order; settle and void releasing exited trades; `releaseStale` | 127 pass |
| `test/Pools.t.sol` | One pool per event: the allocator's lifecycle and its refusals (zero event, already open, not open, whole units, more than the treasury or the pool, only the allocator), pool moves moving no token; a trade drawing only on its own pool; a short pool refusing while others are rich; wins, losses and fees staying in their pool; one batch across two events; settling on another event's evidence; **an event losing at most its own pool**; trade events carrying the event id; closing refused with locked money, a zero-liability trade or an exited trade; fees moving at sweep and close; exited trades' locks returning to their own pools; the allocator fuzzed (no token and no locked money ever moves) and with no path out | 26 pass |
| `test/Modules.t.sol` | The registry (delay, cancel, close by admin or guardian, reopen, ids never reused, code hash pinned); a second module beside module 1; 11 hostile modules; `UpDownModule` directly, with fuzzed encoding round trips; per-game timing | 34 pass |
| `test/RuleParity.t.sol` | Every outcome case of `up_and_down_and_tie`, the payout cases and the 1..2000 loop of `payout_rounds_down_and_never_mints`, and the due-time cases of `settling_waits_then_settles_then_gives_up`, against the pure functions and end to end. Outcome and payout rules fuzzed against an independent restatement | 7 pass |
| `test/invariant/` | A handler drives random sequences of every state-changing function across two modules and **three events**: the allocator opening, topping up, sweeping and closing pools; exits handing trades back; `releaseStale` and settles or voids of handed-back trades; and attacks (an outsider or the allocator withdrawing someone's balance, the admin taking more than the treasury, the allocator sweeping locked money, funding past the treasury, reopening an open pool or acting as another role, the operator settling a forged record or one moved to another event, settling on another event's evidence, replays, griefing). Invariants: the books equal the token balance; money leaves only to its owner, the admin's sink or the fee recipient; balances, open stakes, liabilities, the treasury and each pool match a shadow ledger; each pool's locked money and open trades match its own trades, handed-back ones included; a closed pool holds nothing; the daily loss limit; no attack succeeded | 6 invariants pass (256 runs × 100 calls), plus two checks that the handler reaches the daily limit, closed pools and stale locks. Every path is reached in a 3,000-call run |
| `test/Eip712.t.sol` | v1 digests (`Order.eventId`, `EventReading`, domain version 1) against `cast`-signed fixtures | 5 pass |
| `test/Gas.t.sol` | The gas table | 10 pass |
| `test/SettledFixture.t.sol` | Prints the vault's `settled` on 400 inputs: the fixture the engine's parity test reads (crisp-instant `tests/golden/vault-settled.json`) | 1 pass |
| `test/GradedResults.t.sol` | Graded results (a share paid, the rest and the fee kept), whole refunds with their reason, a half-loss and a half-win with their fee refunded in proportion, the settlement formula fuzzed (it always adds up to the stake plus the lock, never mints, and equals its restatement), each module's own price ceiling, the operator's witness reaching the module within its limit, and the cash-out door (a close signed by the trade's own key pays its share; one signed by another key decides nothing) | 11 pass |
| `test/KeyRotation.t.sol` | Replacing the operator, oracle, guardian and **allocator**: the delay to the second, cancel, a new proposal restarting the delay, each role handing over, the operator, oracle and allocator kept apart (also at execution), admin only (fuzzed) | 21 pass |
| `test/audit/Audit.t.sol` | The audit's attack and edge-case tests, by role; see [AUDIT.md](AUDIT.md) | 58 pass |

`test/fork/run.sh` deploys v1 with the real deploy script on a local copy of BSC mainnet (with new modules since 16 December 2026; not yet run on that version),
and runs a real Kernel 0.3.1 account (Predict's ECDSA validator) through permission, deposit, fills and settles on two
race pools at once, the pool refusals (24, 15), void, late void, pool moves, an exit with a trade open and its
release, and closing both pools until the vault is empty, with real USDT. It sends nothing to BSC.

## Departures and ambiguities

1. **`unpause` (admin only) added.** The brief lists only `pause`. Without an unpause, one guardian action would end
   the vault for good. The admin (a multisig) restarts it, and the hot guardian key can only stop it.
2. **`revoke(sessionKey)` added, callable by the wallet.** A revoked permission cannot be replayed, because its nonce
   is spent. Since the wallet delay it ends the permission `walletDelaySeconds` later rather than at once.
3. **`exit` also opens for a stuck trade.** A live operator could keep posting other batches and never settle one
   player's trade, locking that stake for ever. So `exit` also opens when the caller's newest open trade is
   `silenceSeconds` old. Free balance can be withdrawn at any time anyway.
4. **`exit` and the pools.** Exit hands back the caller's open trades with an O(1) epoch bump: their stakes return at
   once. Their locks stay in their pools until released (settle or void naming them, or `releaseStale`). A player who
   exits just as a silent operator returns keeps a stake the operator might have settled as a loss. That is the price
   of the way out.
5. **"Locks its full possible payout from the house pool"** is read as: the trade's pool locks the payout less the
   stake at risk (its liability), and the player's stake is locked from the balance.
6. **Each order signs its own lateness limit and entry lag.** Since the rule-module build they are in the signed
   terms, so F1 and Dota can differ, within module 1's caps.
7. **The daily loss limit nets wins against losses** and counts open stakes as already lost, per player across all
   events, bounded by the signing permission's limit.
8. **The balance cap counts open stakes.** Winnings can take the balance above the cap; only deposits are bounded.
9. **Bad orders are rejected one at a time, not by reverting the batch.** Rejections and skips are events, so the
   chain sink and the reconciler must read them.
10. **Only a hash of each open trade is stored.** Settle, void and `releaseStale` hand the record back. The full record
    is in the `TradeOpened` event for the chain sink.
11. **Operator, oracle, guardian and allocator keys can be replaced, after a delay.** The admin proposes a key; it can
    take effect only `keyChangeDelay` later, announced on chain.
12. **Rule modules.** The market type's rules live in modules, so new games and new void reasons need no new vault.
    See [RULE-MODULES.md](RULE-MODULES.md).
13. **One pool per event (v1).** The owner's decision of 8 December 2026: each event's cap enforced on chain, the same
    change on Solana. The house became the treasury.
14. **The allocator (v1).** A new role moves pool money, so neither the operator (which fills trades) nor the admin
    (a Safe, too slow for daily events) does. Owner's decision.
15. **Fees per pool (v1).** Fees accrue in each trade's pool and reach the fee balance at a sweep or a close, as on
    Solana, where writing the vault-wide balance every batch would serialise every batch.
16. **Pool moves are whole units (v1).** A pool's free money is exactly its room in units; a remainder below one unit
    could never back a trade. The treasury takes any amount, as the house did.
17. **Refusal 23 is reserved.** `NoTradeSlot` is the Solana vault's own (no free trade slot); BSC never uses it, but
    keeps the number so `PoolClosed` is 24 on both chains.
18. **The wallet delay (v1).** A wallet's own `withdraw` needs a request that has waited `walletDelaySeconds`, and its
    `revoke` takes effect that long after. Owner's decision of 16 December 2026, so a wallet cannot cancel an accepted
    order for free. See [The wallet delay](#the-wallet-delay).

## Not verified, and not built

- **Kernel 0.3.1's ERC-1271 with real money.** `test/fork/run.sh` shows v1 accepting a real Kernel account's signature
  on a copy of BSC mainnet. No real player's account has signed a v1 permission on mainnet.
- **Counterfactual accounts (ERC-6492)** are not supported: an account must be deployed before it signs a permission.
- **Fee-on-transfer tokens** are not handled. BSC USDT takes none.
- **The oracle's anchored reading roots** are not built here.
- **The engine, crisp-trading and the console** do not speak v1 yet: their changes are planned in
  [INTEGRATION-V1.md](INTEGRATION-V1.md). The testnet end to end drives the vault directly.
- **No independent audit.** The internal audit reviewed the first build line by line; [AUDIT.md](AUDIT.md) reviews
  v1's new surface. Slither was not run on v1 (not installed on the machine that built it).
- **Contract size.** v1 is 24,222 bytes of runtime code at 800 optimizer runs, **354 under** the 24,576-byte limit
  (the launch vault: 22,978 at 10,000 runs): 23,028 before the wallet delay (+544) and the graded results with
  fee-proportional refunds, module ceilings, witness bytes and the cash-out door (+650). At 900 runs and above the compiler inlines past the limit. Any
  further feature, or an audit fix of size, needs code moved out first (the public pure helpers and the registry are
  the candidates).
