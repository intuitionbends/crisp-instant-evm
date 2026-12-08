# crisp-instant-evm

Formerly `crisp-updown-contracts`; renamed on 5 December 2026 (the old GitHub URL redirects here).

`InstantVault`: the on-chain custody and settlement layer for Crisp's Instant Markets on BSC. It holds each player's
balance, the house pool and Crisp's fees in USDT. It fills orders signed by a player's session key, each opening a
trade, and decides every payout from readings signed by the oracle. The rules for each market type live in a **rule
module** the vault calls; module 1, [`UpDownModule`](src/modules/UpDownModule.sol), is Up/Down, restated from
`crisp-instant/src/rules.rs`.

This is **v3**: v2 (rule modules, [RULE-MODULES.md](RULE-MODULES.md)) with every name moved to the Instant Markets
glossary agreed on 3 December 2026, and nothing else changed. `UpDownVault` became `InstantVault`, a call became a
trade, an intent an order, a float a balance and a device key a session key. The full map, and how the rename was
checked, are in [AUDIT.md](AUDIT.md#v3-names-only). Names on chain are frozen once a vault is deployed, which is why
this happened before mainnet. v3 is not on mainnet.

```bash
forge build
forge test                                         # everything, 238 tests
forge test --match-contract Gas --isolate -vv      # the gas figures below
slither .                                          # static analysis; settings in slither.config.json
```

Foundry 1.0, solc 0.8.28 (`via_ir`, optimizer 10,000 runs), EVM `cancun`. `forge-std` v1.9.7 is vendored in `lib/`
(copied from a local checkout, not a submodule), and `foundry.toml` sets `offline = true`.

## Deployments

**BSC testnet (chain 97), v3**, deployed 2026-12-05 16:50 UTC from `84c7441`, on the same test USDT: the Instant
Markets names (`InstantVault`, `UpDownModule`, EIP-712 domain `InstantVault` version `3`). Its house pool holds
1,000 tUSDT and its fee ceiling is 1% (`script/testnet-setup.sh`). Record:
[deployments/bsc-testnet-v3.json](deployments/bsc-testnet-v3.json).

| Contract | Address |
|---|---|
| InstantVault (v3) | [`0x4f3c63E863C1F8680E27cDcBfe7fA8B20Aef8539`](https://testnet.bscscan.com/address/0x4f3c63E863C1F8680E27cDcBfe7fA8B20Aef8539) |
| UpDownModule (module 1; caps 20 s, 3 readings) | [`0xDEE7738339020665231Fd8dC5Bab52aF0D21981c`](https://testnet.bscscan.com/address/0xDEE7738339020665231Fd8dC5Bab52aF0D21981c) |

Roles as for v1 below. Source is not yet published on Sourcify.

**BSC testnet (chain 97), v2**, deployed 2026-12-02 from `ea62082`, on the same test USDT. It uses the v2 names
(`UpDownVault`, `LineModule`, EIP-712 version `2`), so v3 signers and decoders do not work against it. Record:
[deployments/bsc-testnet-v2.json](deployments/bsc-testnet-v2.json).

| Contract | Address | Source on Sourcify |
|---|---|---|
| UpDownVault (v2) | [`0xAed0C5B61005039BF60b98c86A84B961822c6E92`](https://testnet.bscscan.com/address/0xAed0C5B61005039BF60b98c86A84B961822c6E92) | [exact match](https://repo.sourcify.dev/97/0xAed0C5B61005039BF60b98c86A84B961822c6E92) |
| LineModule (module 1; caps 20 s, 3 readings) | [`0x75908873836bc2eD202A18f3aC949E7123DAF9e5`](https://testnet.bscscan.com/address/0x75908873836bc2eD202A18f3aC949E7123DAF9e5) | [exact match](https://repo.sourcify.dev/97/0x75908873836bc2eD202A18f3aC949E7123DAF9e5) |

Roles as for v1 below. The fee ceiling starts at 0 until the admin sets it.

**BSC testnet (chain 97), v1**, deployed 2026-11-26: the first sharing deploy, kept for the record. It is **v1**: no
rule modules, the v1 signed messages (EIP-712 version `1`) and A-15 not fixed (see [AUDIT.md](AUDIT.md)).

| Contract | Address and verified source on BscScan | Also on Sourcify |
|---|---|---|
| UpDownVault | [`0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6`](https://testnet.bscscan.com/address/0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6#code) | [exact match](https://repo.sourcify.dev/97/0xfBAc8E64AD6c74B3a8b0282d09A00Cf704190Cd6) |
| TestUSDT (tUSDT, 18 decimals, anyone can mint) | [`0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570`](https://testnet.bscscan.com/address/0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570#code) | [exact match](https://repo.sourcify.dev/97/0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570) |

Roles: admin, guardian and fee recipient are the deployer `0x599db79A2f192A14bfef857462025014305AB33c`; the operator
is `0xD97d8C0451FCC2ef4078cdE3628fCd3Aa12220bF` and the oracle `0x9596702B27dD4b8F126c21383e298363410e9487`. Their
keys are encrypted keystores on the owner's machine. Settings are the tested values in
[script/DeployInstantVault.s.sol](script/DeployInstantVault.s.sol), including the 24-hour key-change delay; the fee
ceiling starts at 0. The full record is [deployments/bsc-testnet.json](deployments/bsc-testnet.json).

To deploy again: `./script/deploy-testnet.sh` (asks for the deployer keystore password). The same script deploys to
BSC mainnet on real USDT when pointed at a mainnet RPC. Both contracts are verified as exact matches on BscScan
(through its web form, Standard-JSON-Input, compiler v0.8.28+commit.7893614a, "No License") and on Sourcify (through
its v2 API; Foundry 1.0's built-in Sourcify step fails against Sourcify's current API). The compiler inputs and the
vault's encoded constructor arguments used are in [deployments/bscscan-verify/](deployments/bscscan-verify/).

## What it holds

Three balances in one token, kept apart:

| Balance | Where | Moves by |
|---|---|---|
| A player's balance | `players[w].balance` (free) and `openStakeUnits` (staked in open trades) | `deposit` in; `withdraw` and `exit` out, to the player's own wallet only |
| The house pool | `house.free` and `house.locked` | `fundHouse` and `withdrawHouse` (free money only); every open trade locks its liability |
| Accrued fees | `state.fees` | Fees on won and lost trades in; `withdrawFees()` pays all of it to `feeRecipient` |

**Units.** Signed messages and balances are in token base units (18 decimals). A trade's stake, fee, payout and
liability are counted in whole `unit`s (`1e16` = one cent): a stake must be a whole number of units, and the fee and
the payout round to a unit. This is the engine's "rounded down to a whole coin", with one coin as one cent.

**What a trade locks.** The player's whole stake comes out of the balance. The house locks
`liability = payout(stake − fee) − (stake − fee)` from its free pool. Together they cover the full payout plus the
fee, so a win can always be paid. When it settles:

| Result | Player gets | House | Fees |
|---|---|---|---|
| Won | `(stake − fee) × price`, rounded down | pays its liability | `+ fee` |
| Lost | nothing | gets back its liability and keeps `stake − fee` | `+ fee` |
| Tied, or void | the whole stake, fee included | liability released | nothing |

## Functions

| Function | Caller | Checks |
|---|---|---|
| `authorise(Permission, sig)` | operator | Signed by the wallet: ERC-1271 if it has code (Kernel), else plain ECDSA. Not expired. Nonce greater than the last one for that session key, so an old permission cannot be replayed. Works while paused |
| `deposit(wallet, sessionKey, amount)` | operator | Not paused. The session key's permission is live. Balance + open stakes + amount ≤ its balance cap. Pulls from the wallet |
| `openTrades(fills, readings)` | operator | Not paused. Every reading signed by the oracle. Per order: deadline, stake a whole unit; order signed by a live session key of the wallet; stake ≤ per-trade maximum; price ≥ the signed minimum and within 1.01 to `maxPriceX100`; fee ≤ the ceiling and ≤ the signed maximum; not filled before; balance covers the stake; daily loss limit; the house's free pool covers its liability; the order's module is registered, open and unchanged; its entry readings are on the order's market; then the module accepts the side, the terms and the entry readings (for module 1: side 0 or 1, duration > 0, lateness and entry lag within the module's caps, one entry reading within the entry lag after the quoted one). An order that fails any check is rejected on its own (`OrderRejected`, with the module's code if it refused) and the rest open |
| `settleTrades(items, readings)` | operator | Every reading signed by the oracle. Per trade: the record matches the stored hash and the player's epoch; the evidence readings are on the trade's market; the trade's module decides it (for module 1: the first reading at or after the settle time, see below; a void with reason `late_tick` if that reading is later than the signed lateness). Works while paused |
| `voidTrades(items)` | operator | A non-zero `bytes32` reason (the engine's void reason); the record matches and is current. Refund only. Works while paused |
| `withdraw(wallet, amount)` | operator or the wallet | Free balance only (never open stake), sent to `wallet`. `type(uint256).max` means all. Works while paused |
| `exit()` | the wallet | The operator has been silent for `silenceSeconds`, **or** the caller's newest open trade is that old. Cancels every open trade (stake returned, house lock released), sends the whole balance to the caller. Works while paused |
| `revoke(sessionKey)` | the wallet | Removes one of its own session keys. Trades already open stand |
| `fundHouse(amount)` | admin | Pulls from the admin |
| `withdrawHouse(to, amount)` | admin | Free house money only |
| `setFeeBps(bps)` | admin | ≤ `feeLimitBps`. Applies to trades opened afterwards: each trade keeps its own rate |
| `setFeeRecipient(to)` | admin | Not zero |
| `transferAdmin(to)`, `acceptAdmin()` | admin, then the new admin | Two steps; `transferAdmin(address(0))` cancels |
| `withdrawFees()` | anyone | No arguments; pays the whole fee balance to `feeRecipient`. Works while paused |
| `pause()` | guardian | Stops `deposit` and `openTrades` only |
| `unpause()` | admin | Not in the brief; see Departures |
| `proposeKey(role, key)` | admin | Proposes a new operator, oracle or guardian key. Not zero; the operator and oracle must differ. Announced with `KeyChangeProposed` and the earliest time it can take effect (`keyChangeDelay` from now). A new proposal for the role restarts the delay |
| `executeKey(role)` | admin | Puts the proposed key in place once the delay has passed (rechecks that operator and oracle differ) |
| `cancelKey(role)` | admin | Withdraws a proposal before it takes effect |
| `proposeModule(id, impl)` | admin | An id never used before, a contract with code. Its code hash is pinned. Announced with `ModuleProposed` and the earliest time it can be added (`keyChangeDelay` from now) |
| `addModule(id)`, `cancelModule(id)` | admin | Adds it once the delay has passed (rechecks the code hash), or withdraws the proposal |
| `closeModule(id)` | admin or guardian | Stops the module opening new trades at once. Its open trades still settle, void and exit |
| `reopenModule(id)` | admin | Reopens a closed module at once, like `unpause` (its code is checked again). The guardian can close but never reopen |

**How batches fail.** In `openTrades` each order stands alone: one that fails a check emits
`OrderRejected(id, wallet, index, reason)`, takes nothing, and the rest open. The engine returns that stake as
`chain_rejected`, as the plan describes. In `settleTrades` and `voidTrades`, a trade that is already final (a retried
batch) or belongs to an epoch its player has exited is passed over with `TradeSkipped(id, index, reason)`. Anything
else there means the operator sent wrong data (a forged record, evidence the module does not accept, an empty void
reason), so it reverts the whole batch with `SettleRefused(index, reason, code)` or `VoidRefused(index, reason)`. A
reading the oracle did not sign reverts any batch with `BadReading(index)`. This came out of the audit; see
[AUDIT.md](AUDIT.md).

The money rules are public pure functions on the vault (`payout`, `returned`, `liability`, `feeOf`), and module 1's
rule is `UpDownModule.outcome`. Settlement uses them, so the parity tests check the code that moves money.

## Rule modules

A module is a contract with two view functions, called with `staticcall` and at most `moduleGasLimit` gas:

- `open(marketId, side, terms, entryReadings)` returns the state to keep for the trade, or a refusal code.
- `decide(marketId, side, state, evidenceReadings)` returns Won, Lost, Tied or Void (with a `bytes32` reason), or a
  refusal code.

The vault keeps the money, players, limits, signatures and the registry. A new market type is a new module, added
by the admin after `keyChangeDelay`, and applies only to orders that name its id. Module ids are never
reused. The design and its reasoning are in [RULE-MODULES.md](RULE-MODULES.md).

## Signed messages

EIP-712, domain `InstantVault` / `3` / chain id / vault address. The domain is rebuilt if the chain id changes.

```
Permission(address wallet,address sessionKey,uint256 balanceCap,uint256 perTradeMax,uint256 dailyLossLimit,uint64 validUntil,uint64 nonce)
Order(address wallet,uint32 module,bytes32 marketId,uint8 side,uint256 stake,uint16 minPriceX100,uint16 maxFeeBps,bytes terms,uint256 nonce,uint64 deadline)
Reading(bytes32 marketId,uint64 seq,int64 clock,bytes32 line)
```

- Each type has the same fields, in the same order and of the same types, as v2's `Permission`, `CallIntent` and
  `Reading`; only the names, the domain name and the version changed. A v2 signature does not verify on a v3 vault.
- `stake`, `balanceCap`, `perTradeMax` and `dailyLossLimit` are token base units. `maxFeeBps` is the player's fee limit.
- `module`, `side` and `terms` belong to the module. For module 1, `side` 0 is Up and 1 is Down, and `terms` is
  `abi.encode(uint32 duration, uint64 quotedSeq, uint32 entryLag, uint32 maxLate)`: the trade's duration in seconds,
  the sequence number of the reading the player's quote was priced on, how many readings later the entry may be, and
  how late in seconds the settle reading may be before the trade is void. Each game sets its own (F1 3 s, Dota 20 s).
- A reading's `line` belongs to the module. For module 1 it is `abi.encode(int64 line)`.
- **Outcome codes.** `TradeSettled.outcome` is 1 Won, 2 Lost, 3 Tied (v2 called 3 Level; the number is the same).
  0 (`NotYet`) and 4 (`Void`) are never emitted there: a void emits `TradeVoided`. The v1 testnet vault used 0 Won,
  1 Lost, 2 Tied, so anything decoding events must use the v3 ABI.
- **A trade's id is the digest of its order.** The vault fills a digest once and keeps it marked after settling, so
  an order cannot be replayed. The nonce makes otherwise identical orders distinct. The engine's `requestId`
  maps to it naturally.
- Session-key and oracle signatures are 65-byte ECDSA; malleable (high-s) signatures are refused.
- `test/Eip712.t.sol` checks all three digests against signatures made by `cast wallet sign --data` (alloy's
  EIP-712, a separate implementation) from the JSON in `test/fixtures/`.

## Proving the settle reading is the first at or after the settle time (module 1)

`settleAt` = the entry reading's clock + the trade's duration. A settle names two oracle readings of the trade's market:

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
`(block.timestamp + dayOffsetSeconds) / 1 day`.

## Parameters for the owner to set

None of these are final. Each is a constructor field (`InstantVault.Config`) or a named constant. The tests use the
values shown.

| Parameter | Kind | Test value | Suggested or note |
|---|---|---|---|
| `feeLimitBps`: fixed fee limit | constructor | 500 | 5% suggested by the plan; `setFeeBps` can never pass it |
| `feeRoundsUp`: fee rounding | constructor | false | Down to the unit suggested (a stake under $1 at 1% pays no fee). `true` rounds up |
| `unit`: the rounding unit for stake, fee and payout | constructor | `1e16` (one cent) | The plan's "cents". With a smaller unit, open stakes per player cap at 2^48 units |
| `silenceSeconds`: operator silence before `exit` | constructor | 6 hours | Also how old a player's newest open trade must be to exit while the operator is otherwise active |
| `dayOffsetSeconds`: day boundary for the daily loss limit | constructor | 28,800 (midnight UTC+8) | 0 is midnight UTC. The engine's PnL day is Asia/Kuala_Lumpur |
| `maxPriceX100`: price ceiling | constructor | 500 | The deploy script now uses 1000 (10.00x). The engine quotes up to 8.50x on Dota and 7.91x on F1, and its settings allow more, so 5.00x (the testnet sharing deploy) refuses underdog prices |
| `moduleGasLimit`: gas each module call gets | constructor | 200,000 | Module 1 uses about 2,300. At least 50,000. Fixed at deploy |
| Initial modules | constructor | `UpDownModule(20, 3)` as id 1 in the deploy script (tests use `UpDownModule(120, 10)`) | Registered at deploy without the delay; later ones go through `proposeModule` |
| Module 1 caps: `maxLateCap`, `maxEntryLagCap` | `UpDownModule` constructor | 20 s, 3 readings (deploy) | The most a signed `maxLate` and `entryLag` may say: the engine's own largest settings (Dota 20 s, F1 3 s; 3 readings), so even a signer mistake cannot sign looser timing. The signer still sets each game's own value |
| Per-trade timing: duration, `maxLate`, `entryLag` | signed in each order's terms | 30 s, 20 s, 3 | Set by the engine per game, signed by the session key. Not in the brief's list; see Departures |
| `keyChangeDelay`: wait before a new operator, oracle or guardian key takes effect | constructor | 24 hours | **Chosen: 24 hours.** Must be above 0 and is fixed at deploy. It is users' warning time against a bad admin installing its own keys, and also how long Up/Down stays paused while a stolen key is swapped. Consider 48 hours once the house pool and balances are large; not below about 12 hours |
| `admin`, `operator`, `oracle`, `guardian`, `feeRecipient` | constructor | test addresses | The operator and oracle must differ. Operator, oracle and guardian change by `proposeKey` after the delay; the admin by its two-step handover; the fee recipient by `setFeeRecipient` |
| Void reasons | free `bytes32` | `"match_gone"`, `"late_tick"`… | The engine's `void_reason` string, as `bytes32`. Any non-zero reason is accepted, so new games bring their own without a contract change. `chain_rejected` is not a void: an order rejected on chain never opened there |
| `MIN_PRICE_X100` | constant | 101 | A price must pay more than the stake |

The fee ceiling (`setFeeBps`) starts at 0 on deploy, so no trade can carry a fee until the admin sets it.

## Measured gas

Measured with `forge test --match-contract Gas --isolate -vv`, which runs each vault call as its own transaction
with cold storage, as on chain. Figures are **whole-transaction gas**, including the 21,000 base and calldata. Each
player has one open trade (the engine's rule), so every trade in a batch touches a different, cold player. "Returning"
means the player has traded before. A player's first settle writes their daily-loss slot for the first time, which
costs about 17,000 more, once. All trades are module 1.

| | Batch of 1 | Per trade, batch of 10 | Per trade, batch of 50 | Each extra trade (10 → 50) | v2, each extra trade |
|---|---|---|---|---|---|
| Open | 109,801 | 63,482 | 59,770 | **58,842** | 58,843 |
| Settle, trades sharing one reading pair | 94,417 | 38,465 | 33,671 | **32,473** | 32,453 |
| Settle, each trade with its own reading pair | | 51,577 | 48,125 | 47,263 | 47,240 |
| Settle, player's first ever | | 55,497 | 50,701 | 49,502 | 49,481 |

The rename moved gas only through the order in which the compiler's dispatcher checks function selectors: renamed
functions have new selectors, and the dispatcher compares them in numeric order. `openTrades` is found 24 checks
sooner than `openCalls` was (about 540 gas less per batch), `settleTrades` 40 checks later than `settleCalls` (about
850 more per batch), and the module's `decide` one check later (about 20 more per settled trade). Nothing else moved.

Modules (v2) cost about 6,600 gas more per open and 5,300 more per settle than v1. That covers the module call
(`staticcall`, about 2,300 inside the module), the code-hash check, the longer order (module id and terms) and the
module's state in the trade record. The plan's estimate was 35,000 to 50,000 per open and 25,000 to 35,000 per
settle. Open execution's largest single cost is still the new storage slot recording the trade (22,100), followed by
two ECDSA recoveries (the session key, plus the oracle's once per batch) and the event.

At the plan's price (about $0.003 per 100k gas), a trade opened and settled in a batch of 50 costs about $0.0028.

## Tests

| Suite | What it covers | Result |
|---|---|---|
| `test/InstantVault.t.sol` | Every function, and every revert or rejection: each custom error and each `Refusal` reason, with its index in the batch | 110 pass |
| `test/Modules.t.sol` | The registry (delay, cancel, close by admin or guardian, reopen, ids never reused, code hash pinned); a second module running beside module 1 without touching its trades; 11 hostile modules (reverting, gas-burning, short or out-of-range answers, state-writing, Void without a reason, never deciding); `UpDownModule` directly, with fuzzed encoding round trips; per-game timing (F1 3 s against Dota 20 s lateness) | 34 pass |
| `test/RuleParity.t.sol` | Every outcome case of `up_and_down_and_tie`, the payout cases and the 1..2000 loop of `payout_rounds_down_and_never_mints`, and the due-time cases of `settling_waits_then_settles_then_gives_up`. Each is run against the pure functions and end to end (open, settle, money moved = `returned`). The outcome and payout rules are also fuzzed, 1,000 runs each, against an independent restatement | 7 pass |
| `test/invariant/` | A handler drives random sequences of every state-changing function, across module 1 and a toy second module that returns every outcome including void, plus attacks: an outsider withdrawing someone else's balance, the admin withdrawing locked money, the operator settling a forged record (including one switched to another module), resending a fill or a settle that already landed, and a player emptying their balance just before a batch with someone else's order. Invariants: the vault's USDT equals balances + open stakes + house (free and locked) + fees, exactly, apart from tokens sent to it directly; every token the vault ever sent went to its owner by withdrawal or exit, to the admin's chosen address from the free pool, or to the fee recipient, and to nobody else; balances, open stakes, liabilities and fees match a shadow ledger computed from the engine's rules; locked house money equals the liability of every open trade; no player's loss today plus open stakes ever passes its daily limit; no attack succeeded | 5 pass, plus a check that the handler really reaches the daily limit; 256 runs × 100 calls by default, and 2,000 runs × 150 calls (300,000 calls per invariant) in the audit and again on v2 |
| `test/Eip712.t.sol` | v3 digests against `cast`-signed fixtures | 4 pass |
| `test/Gas.t.sol` | The gas table | 7 pass |
| `test/KeyRotation.t.sol` | Replacing the operator, oracle and guardian: the delay to the second, cancel, a new proposal restarting the delay, each role handing over (including trades opened under the old key), operator and oracle kept apart, admin only (fuzzed) | 17 pass |
| `test/audit/Audit.t.sol` | The audit's attack and edge-case tests, by role; see [AUDIT.md](AUDIT.md) | 53 pass |

The smart-account tests use `MockSmartAccount`, which answers ERC-1271 for its owner's signature over the vault's own
digest. `test/fork/run.sh` runs a real Kernel 0.3.1 account (Predict's ECDSA validator) through permission, deposit,
fill, settle, void, late void and withdrawal with real USDT, against v3 deployed on a local copy of BSC mainnet. It
sends nothing to BSC.

## Departures and ambiguities

1. **`unpause` (admin only) added.** The brief lists only `pause`. Without an unpause, one guardian action would end
   the vault for good. The admin (a multisig before mainnet) restarts it, and the hot guardian key can only stop it.
2. **`revoke(sessionKey)` added, callable by the wallet.** The brief gives no way to withdraw a session key. A
   revoked permission cannot be replayed, because its nonce is spent.
3. **`exit` also opens for a stuck trade.** The brief says "after the operator has been silent". A live operator could
   keep posting other batches and never settle one player's trade, locking that stake for ever. So `exit` also opens
   when the caller's newest open trade is `silenceSeconds` old. Free balance can be withdrawn at any time anyway.
4. **`exit` and the house.** Exit cancels the caller's open trades with an O(1) epoch bump: their stakes return and
   the house's locks release. A settle or void of an earlier-epoch trade is then refused (`StaleTrade`). A player who
   exits just as a silent operator returns keeps a stake the operator might have settled as a loss. That is the price
   of the way out.
5. **"Locks its full possible payout from the house pool"** is read as: the house locks the payout less the stake at
   risk (its liability), and the player's stake is locked from the balance. Together they are the full payout plus
   the fee. Locking the whole payout from the house as well would lock the stake twice.
6. **Each order signs its own lateness limit and entry lag** (in v1 these were vault-wide `maxOvershootSeconds` and
   `maxEntryLag`). The brief does not name them. Without the lateness limit, the operator could settle trades the
   engine voids (`late_tick`). Without the entry lag, an operator who has seen later readings could choose a later
   entry reading against the player. Since v2 they are in the signed terms, so F1 and Dota can differ, within module
   1's caps.
7. **The daily loss limit nets wins against losses** and counts open stakes as already lost. The plan says only that
   a lost trade counts its full stake. It is tracked per player but bounded by the signing permission's limit, so
   several session keys do not multiply it.
8. **The balance cap counts open stakes**, matching "the most the vault may hold for a user at one time". Winnings
   can take the balance above the cap; only deposits are bounded.
9. **Bad orders are rejected one at a time, not by reverting the batch** (changed in the audit). The first version
   reverted the whole batch, which let one player stop everyone's trades by withdrawing their balance just before
   the batch landed. Rejections and skips are events, so the chain sink and the reconciler must read them.
10. **Only a hash of each open trade is stored.** Settle and void hand the record back. This saves two new storage
    slots (about 44,000 gas) per open. The full record is in the `TradeOpened` event for the chain sink.
11. **Operator, oracle and guardian keys can be replaced, after a delay** (added after the audit, at the owner's
    request; not in the brief). The admin proposes a key; it can take effect only `keyChangeDelay` later, and the
    proposal is announced on chain, so a change cannot be slipped in unnoticed. Until then the old key keeps its
    powers. What a stolen operator key can do in that window is limited (see AUDIT.md, A-06).
12. **Rule modules (v2; not in the brief).** The market type's rules moved out of the vault into modules, so new
    games and new void reasons need no new vault. See [RULE-MODULES.md](RULE-MODULES.md).
13. **Names (v3).** Every name follows the Instant Markets glossary (3 December 2026). Nothing else changed; see
    [AUDIT.md](AUDIT.md#v3-names-only).

## Not verified, and not built

- **Kernel 0.3.1's ERC-1271 with real money.** Kernel wraps the digest in its own EIP-712 domain and expects a
  validator-mode prefix on the signature; the ZeroDev SDK's `signTypedData` on the Kernel account produces that, and
  `test/fork/run.sh` shows the vault accepting it from a real Kernel account on a copy of BSC mainnet. No real
  player's account has signed a permission on mainnet yet.
- **Counterfactual accounts (ERC-6492)** are not supported: an account must be deployed before it signs a permission.
  Predict accounts already are.
- **Fee-on-transfer tokens** are not handled. BSC USDT takes none.
- **The oracle's anchored reading roots** are not built here.
- **No independent audit.** The internal audit ([AUDIT.md](AUDIT.md)) reviewed v1 line by line. v2's module code
  is tested but has not had that second review. v3 renames v2 and changes nothing else.
- **Contract size.** The v3 vault is 22,978 bytes of runtime code, 1,598 under the 24,576-byte limit (v2 measured
  23,018 on the same compiler settings; the difference is the new selectors and constants). A further feature will
  likely need code moved out (into a library or module) or fewer optimizer runs.
