# UpDownVault: internal audit

An internal security review and test campaign on `src/UpDownVault.sol`, done before any deployment. It does not
replace the independent audit the plan requires before mainnet.

> **Version.** The line-by-line review below covers **v1**, the vault as first committed (`e047d95`) and deployed to
> BSC testnet. The vault has since become **v2**, with rule modules ([RULE-MODULES.md](RULE-MODULES.md)). v2 was tested
> in full (unit, hostile-module, fuzz and invariant runs, and Slither), but it has not had a second line-by-line
> review. See "v2: rule modules" at the end. A-15 was found in v2's deep invariant run. The bug it fixes is also in v1,
> and so in the testnet deployment.
>
> **v3 (5 December 2026)** is v2 renamed to the Instant Markets glossary: `UpDownVault` is now `InstantVault`,
> `LineModule` is `UpDownModule`, a call is a trade, an intent an order, a float a balance. Nothing else changed. The
> findings below keep the names of the code they reviewed; "v3: names only" at the end maps every name and says how
> the rename was checked. v3 is the **launch vault** on BSC mainnet (6 December 2026).
>
> **InstantVault v1: pools per event (8 December 2026)** replaces the launch vault's one house pool with one pool per
> event, a treasury and a new allocator role, and binds every reading and order to an event. The owner named it v1
> (EIP-712 version `1`); the development count above (v1 to v3) is history. Its new surface is reviewed in
> "InstantVault v1: pools per event" at the end, with findings V1-01 to V1-09.

- **Source reviewed:** `src/UpDownVault.sol`, SHA-256 `60692fc76295dd2f…` after the fixes and the key rotation below.
  This is the source as first committed, in `e047d95`.
- **Method:** a line-by-line review of every function against each party that could act against the vault. Each
  conclusion is backed by a test that tries the attack or checks the edge, plus fuzzing and invariant runs.
- **Tools:** Foundry 1.0 (unit, fuzz and invariant tests) and Slither 0.11.6 (static analysis, 102 detectors; see
  "Slither" below). Slither was installed into a throwaway virtualenv; nothing was added to the repository except
  `slither.config.json`.

## Result

Five issues were fixed in the contract: A-01 to A-04, and key rotation (A-06), added at the owner's request.
Slither's two useful points were fixed too. One trust point and eight informational points remain open; the owner
decides on those. No issue was found that lets anyone take a user's float, take locked house money, mint value, or
pay out other than as the signed readings say.

| ID | Severity | Finding | Status |
|---|---|---|---|
| A-01 | Medium | One player could block every other player's calls | **Fixed** |
| A-02 | Low | Resending a batch that had already landed reverted it | **Fixed** |
| A-03 | Low | With `feeRoundsUp` set, the fee charged could pass the user's signed limit | **Fixed** |
| A-04 | Low | An account's ERC-1271 answer was copied in full, however large | **Fixed** |
| A-05 | Medium (trust) | The operator can void, or not settle, a call after it knows the result | Open: design decision |
| A-06 | Low (trust) | Operator, oracle and guardian keys could not be rotated | **Fixed** (delayed rotation) |
| A-07 | Info | The admin can redirect fees already accrued, not only future ones | Open |
| A-08 | Info | `fill` uses the float cap of whichever live key the operator names | Open |
| A-09 | Info | A permission survives a change of the smart account's owner | Open |
| A-10 | Info | A clock that rewinds past the settle time cannot be told apart on chain | Open (documented) |
| A-11 | Info | Tokens that take a transfer fee, or blacklist the vault, are not supported | Open (documented) |
| A-12 | Info | A call's length and the entry reading's clock are not bounded on chain | Open |
| A-13 | Info | An intent signed before an `exit` can still open after it, until its deadline | Open |
| A-14 | Info | Operator and oracle together can settle against users | Open (the plan's trust model) |
| A-15 | Low | A day's profit let open stakes pass the daily loss limit across midnight | **Fixed** in v2 (still in v1 and the testnet deploy) |
| S-1 | Info | Events were emitted after token transfers | **Fixed** (Slither) |
| S-2 | Info | Admin, fee-recipient and pause events did not index their addresses | **Fixed** (Slither) |

Severity: **Medium** means loss of availability for many users, or an unfair result for users, without breaking the
money's custody. **Low** means a limited or conditional effect. **Info** is something the owner should know.
"Trust" marks behaviour the plan accepts by trusting a Crisp key; the finding says what that trust allows.

## Fixed

### A-01 · Medium · One player could block every other player's calls

**Before.** `openCalls` was all or nothing. A player could make their own call fail between the operator's
simulation and the block: recall their float, or revoke their device key. That reverted every call in the batch.
Repeated each block, it would stop Up/Down for everyone. `exit`, once open, did the same to a settle batch, because
the exited player's call reverted it (`StaleCall`).

**Fix.** Each call in `openCalls` now stands alone. A call that fails a check emits
`CallRejected(id, account, index, reason)`, takes nothing, and the others open. The house is checked call by call
(`HouseShort`). This is also what the plan's `chain_rejected` path assumes. In `settleCalls` and `voidCalls`, a call
of an exited epoch is passed over with `CallSkipped`.

**Tests.** `UserAttackTest.test_cannotStopOtherPlayersCalls`, `test_exitCannotStopOtherPlayersSettles`,
`OpenTest.test_badItemDoesNotStopTheRest`, `test_houseShortRejectsOnlyTheCallThatDoesNotFit`. The invariant
handler's `griefBatch` attempts this throughout every invariant run.

### A-02 · Low · Resending a batch that had already landed reverted it

**Before.** If the chain sink resent a batch whose first send had landed unseen, every call in it was a duplicate,
or already final, and the resend reverted. That is exactly the retry the plan's outbox does.

**Fix.** A resent open is rejected (`Duplicate`) without effect. A resent settle or void is passed over
(`AlreadyFinal`). A record that does not match what was opened still reverts the batch: that is wrong data, not a
retry.

**Tests.** `SettleTest.test_settlingTwiceIsSkipped_retrySafe`, `VoidTest.test_revert_unknownOrAlreadyFinal`,
`OperatorCompromiseTest.test_cannotOpenTheSameIntentTwice`. The handler's `replayOpen` and `replaySettle` resend
landed batches, the settle with a different result, and count any change as a successful attack.

### A-03 · Low · With `feeRoundsUp` set, the fee charged could pass the user's signed limit

**Before.** Only the fee *rate* was checked against the ceiling and the user's `maxFeeBps`. Rounded up, 1% of a
1-cent stake is 1 cent: the whole stake.

**Fix.** The fee actually charged must also satisfy `fee × 10,000 ≤ stake × min(ceiling, maxFeeBps)`. With the
suggested rounding (down) nothing changes. Rounding up now refuses any call where the rounded fee would pass a limit.

**Tests.** `FeeRoundsUpLimitTest.test_oneCentStakeCannotPayAWholeCentFee`, `test_roundedUpFeeWithinTheLimitsIsTaken`.

### A-04 · Low · An account's ERC-1271 answer was copied in full, however large

**Before.** `authorise` copied whatever the account returned. An account returning a megabyte cost the operator's
transaction about 4.1M gas.

**Fix.** The vault now reads back 32 bytes only. The same account now costs about 2.07M gas, all of it the account's
own memory expansion inside its own frame. The vault cannot prevent that part without capping the gas it forwards,
which could break heavier validators such as passkeys. It is the user's own account, and the operator simulates
`authorise` before sending it.

**Tests.** `Erc1271HardeningTest.test_returnBombIsNotCopiedAndFails`. The test fails against the old code (4,110,800
gas) and passes against the new (2,076,725). `test_gasBurnerFailsInsteadOfStealingTheCall` covers an account that
burns all its gas.

### A-06 · Low (trust) · Operator, oracle and guardian keys could not be rotated

**Before.** They were immutable, because the brief listed no setters. Replacing a compromised operator or oracle key
meant pausing, deploying a new vault and moving everyone over. A stolen guardian key could pause again every time the
admin unpaused, stopping new calls until a redeploy.

**Fix.** `proposeKey(role, key)`, `executeKey(role)` and `cancelKey(role)`, all admin only.
- A proposal can take effect only `keyChangeDelay` later (a constructor parameter, fixed at deploy; 24 hours
  chosen). It is
  announced with `KeyChangeProposed`, including that time, so anyone watching the vault sees it coming.
- A new proposal for the same role restarts the delay, so the delay cannot be shortened by re-proposing.
- The operator and the oracle must always be different keys. This is checked at deploy, at proposal and again at
  execution, so proposing both as one new address cannot merge them.
- Calls opened under the old operator or oracle settle normally under the new one.
- Rotation does not reset the silence clock that opens `exit`.

**Still true during the delay.** The old key keeps its powers until the change takes effect. For a stolen operator
key that means: it can void calls or leave them unsettled (A-05), and settle only on readings the oracle signed. It
can fill floats up to their caps (the money stays the user's), and recall floats only to their owners. It cannot take
anything. Pausing stops new fills and calls meanwhile. The admin's own handover stays two-step without a delay, as
before.

**Tests.** `test/KeyRotation.t.sol`, 17 tests: the delay to the second, a new proposal restarting it, cancel, each role
handing over (`test_operatorMoves`, `test_oracleMoves`, `test_guardianMoves`), `test_aStolenGuardianIsRotatedOut`,
operator and oracle kept apart at proposal and at execution, rotation while paused, the exit clock, admin only
(fuzzed).

## Open

### A-05 · Medium (trust) · The operator can void, or not settle, a call after it knows the result

A void needs only a reason code from the list, at any time. An operator, or a stolen operator key, could therefore
void the calls the house would lose and settle the ones it wins. Simply never settling a winning call works too:
after `silenceSeconds` the user can exit, but gets back only the stake. The plan accepts this ("voids are used for
their listed reasons"), but it is the main way the house could be unfair while every check passes.

Options, cheapest first:
- The reconciler alerts on voids that follow a decided reading, and on void rates per match.
- `late_tick` voids carry their proof: the same consecutive reading pair, showing the overshoot. **Done in v2:**
  module 1 itself proves a late settle and returns a `late_tick` void through `settleCalls`. `voidCalls` still takes
  any non-zero label, so A-05 stays open for every other reason.
- Other voids are allowed only before the settle time, or only with a reading showing why (the match gone, the clock
  stopped).

### A-07 · Info · The admin can redirect fees already accrued

`setFeeRecipient` followed by `withdrawFees` sends the current fee balance to the new address, not only future fees,
as the plan's wording suggests (`AdminGuardianLimitsTest.test_adminCanRedirectAccruedFees`). Sweeping to the old
recipient inside `setFeeRecipient` would close this. It is not done here, because a recipient that cannot receive
would then block the change.

### A-08 · Info · `fill` uses the float cap of whichever live key the operator names

Floats are per account; caps are per device key. With keys signed at different caps, `fill` is bounded by the
largest. Normally every key of an account carries the same caps.

### A-09 · Info · A permission survives a change of the smart account's owner

`authorise` checks the account's signature once. If the Kernel account's owner later changes, existing device keys
keep their permission until it expires or is revoked. crisp-trading should revoke them on an owner change.

### A-10 · Info · A clock that rewinds past the settle time cannot be told apart on chain

If the match clock passes the settle time, goes back, and passes it again, there are two reading pairs that each
look like "the first at or after". The engine voids such calls (`clock_rewound`). The vault relies on the operator to
do the same (see README, "Proving the settle reading is the first").

### A-11 · Info · Tokens that take a transfer fee, or blacklist the vault, are not supported

`fill` credits the amount asked for. On a token that keeps part of a transfer, the vault ends up short
(`TokenBehaviourTest.test_knownLimitation_feeOnTransferLeavesTheVaultShort`). A token that returns nothing on
transfer works (`test_worksWithATokenThatReturnsNothing`). BSC USDT takes no fee. A token able to freeze the vault's
address would freeze everything in it. Deploy only on the token the vault was tested for.

### A-12 · Info · A call's length and the entry reading's clock are not bounded on chain

The engine offers 30 or 60 seconds (15 for F1) and takes calls only once a game has started. The vault checks only
`length > 0`. A user-signed call with a huge length stays open until it is voided or the user exits.

v2: the length, the lateness allowed and the entry lag are now signed terms that module 1 reads. The lateness and the
entry lag are capped at deploy (20 s, 3 readings, the engine's own largest settings). The length still has no cap beyond `> 0`.

### A-15 · Low · A day's profit let open stakes pass the daily loss limit across midnight (fixed in v2)

**Before.** The limit check at open was today's net loss + open stakes + the new stake ≤ limit. Today's net loss is
negative after a win. So a player up 1,225 USDT on a 1,500 limit could hold 1,835 USDT of open calls. If midnight
passed before they settled, the profit no longer counted, and losing them booked 1,835 against the new day's 1,500.

**Fix.** A day in profit counts as 0 at open: today's loss (if any) + open stakes + the new stake ≤ limit. Open
stakes therefore never pass the limit on their own, and the invariant holds at every day boundary. A winner can
still play on; profit just does not add room. Under the engine's one-open-call-per-player rule this changes almost
nothing.

**Found by** the 2,000 × 150 invariant run on v2 (`invariant_dailyLossNeverExceeded`, a win followed by two opens
and a warp past midnight). **Tests:** `DailyLossTest.test_profitDoesNotBuyRoomPastTheLimit`, and the invariant.

### A-13 · Info · An intent signed before an `exit` can still open after it, until its deadline

The intent carries no epoch, so within its deadline (60 seconds in the tests) it can open in the new epoch, if the
float allows. This is harmless (the user signed it), but the engine should drop pending intents for an account that
exits.

### A-14 · Info · Operator and oracle together can settle against users

The oracle can sign any reading, and the operator chooses what to post. Together they could settle every open call
as a loss. Per account, that is bounded by the open stakes and the daily loss limit. The plan accepts this trust and
adds anchored reading roots, which the vault does not check. Keeping the two keys separate (KMS) is what protects
users here.

## Slither

Slither 0.11.6, all 102 detectors, on `src/` (tests and `lib/` excluded through `slither.config.json`). The first run
found 34 results, none of them High severity. 11 were fixed (S-1 and S-2). The 23 left were each checked against the
code. Re-run on v2: the same results, plus one more `timestamp` (the module delay in `addModule`)
and one more `assembly` (the module call). `LineModule` has none. The counts below are v2's:

| Detector | Count | Verdict |
|---|---|---|
| `timestamp` | 10 | Intended. Deadlines, permission expiry, the silence before `exit`, the key-change delay and the day of the daily loss limit are all measured in seconds to days. A validator's few seconds of clock leeway changes nothing material. Several of the nine are not timestamp comparisons at all (`stored == DONE`, a transfer's return value); Slither's taint tracking over-reaches |
| `uninitialized-local` | 6 | Intended. Batch totals and `back` start at zero, which is Solidity's default |
| `incorrect-equality` | 3 | False positive. The detector looks for `balance == x` checks an attacker can upset. These compare a sentinel (`DONE`), a day number, and a stored fee balance that only the vault changes |
| `low-level-calls` | 2 | Intended. The safe-transfer pattern for tokens that return `false` or nothing. Both outcomes are checked and covered by tests |
| `divide-before-multiply` | 1 | False positive. `stakeUnits = stake / unit` is exact: a stake that is not a whole number of units is rejected (`BadStake`) before this line |
| `missing-zero-check` | 1 | Intended. `transferAdmin(address(0))` cancels a proposal, and `acceptAdmin` refuses address 0 |
| `assembly` | 2 | Intended. The bounded ERC-1271 call from A-04, which reads back 32 bytes only, and the module `staticcall`, which passes a fixed gas limit and reads back at most three words |

### S-1 · Info · Events were emitted after token transfers (fixed)

`fill`, `recall`, `exit`, `fundHouse`, `withdrawHouse` and `withdrawFees` emitted their event after the token call.
State was already updated before each call, so nothing could be taken twice (`ReentrancyTest`). With a token that
calls back, however, events could be logged out of order for indexers. Each now emits before the transfer.

### S-2 · Info · Admin, fee-recipient and pause events did not index their addresses (fixed)

`FeeRecipientSet`, `AdminProposed`, `AdminTransferred`, `Paused` and `Unpaused` now index their address parameters,
so monitoring can filter for them. The new `KeyChange*` events index the role.

## What the tests establish

Each line is a property the vault holds, and the tests that show it. Test files are under `test/`.

**Custody**
- A float is only ever paid to its owner: by `recall` (operator or owner) or `exit` (owner).
  `OperatorCompromiseTest.test_recallAlwaysPaysTheOwnerNotTheOperator`, `UserAttackTest.test_cannotRecallSomeoneElsesFloat`.
  The invariant `invariant_floatsOnlyToOwners` checks every token the vault ever sent, over 300,000 calls in the
  audit run.
- An open stake cannot be recalled; it leaves only by settle, void or exit.
  `UserAttackTest.test_cannotEscapeALosingCallWhileTheOperatorIsActive`.
- The admin reaches only the free house pool and the fee recipient's address.
  `AdminGuardianLimitsTest.test_adminCannotReachFloatsLockedMoneyOrRecall`.
- The vault's balance always equals floats + open stakes + house (free and locked) + fees, exactly, apart from
  tokens sent to it directly. `invariant_solvent`, `ConservationFuzzTest`.
- When the operator vanishes, everyone gets out and nothing is stuck: after all exits and the house withdrawal the
  vault holds 0. `LifecycleTest.test_fullRoundThenOperatorVanishes`.

**Authorisation**
- No call opens without a signature from a live device key of that account. The operator, another player, the oracle,
  a revoked or expired key, a malformed signature and an altered intent are all refused. Tests: `OpenTest.test_revert_noPermission`,
  `test_revert_permissionExpiredOrRevoked`, `OperatorCompromiseTest.test_cannotOpenACallNobodySigned`,
  `test_cannotMoveAnIntentToAnotherAccount`, `UserAttackTest.test_cannotOpenOnSomeoneElsesAccount`,
  `SignatureAttackTest.test_noMessageCanStandInForAnother`, `test_malformedSignaturesRecoverNobody`.
- Signatures do not cross vaults, chains or message types. `SignatureAttackTest` (5 tests). `Eip712Test` checks all
  three digests against `cast`.
- An old permission cannot be replayed after a newer one or a revoke. `AuthoriseTest.test_revert_staleNonce_replayAndOlder`,
  `RevokeTest`.
- Every role-gated function refuses every other caller (fuzzed). `AccessControlFuzzTest`.

**Payout**
- The payout is exactly the engine's rule: all 12 outcome cases and the payout cases from `rules.rs`, plus 20,000
  fuzz runs each of outcome and payout in the audit run. `RuleParityTest`.
- Value is conserved to the wei on every open and settle, the user gets exactly the rule's amount, the fee is taken
  only on decided calls, and the house never pays more than it locked. 20,000 fuzzed runs in the audit run.
  `ConservationFuzzTest.testFuzz_openSettleConserves`.
- A settle uses only the first oracle reading at or after the settle time. A skipped reading, an early or late pair,
  readings from before the call, another match's readings, an unsigned reading and a forged record (each of its nine
  fields) are all refused. `OperatorCompromiseTest.test_cannotSettleOnAnythingButTheFirstReadingAtOrAfter`,
  `test_cannotSettleWithReadingsTheOracleDidNotSign`, `test_cannotSettleAForgedRecord`. The handler's forged settles
  run in every invariant run.
- A call is opened once and settled or voided once. `test_cannotOpenTheSameIntentTwice`,
  `test_settlingTwiceIsSkipped_retrySafe`, and the handler's `replayOpen` and `replaySettle`.

**Limits**
- Fee at or under both the admin's ceiling and the user's signed maximum, after rounding.
  `OperatorCompromiseTest.test_cannotChargeMoreThanTheUserSigned`, `FeeRoundsUpLimitTest`.
- Price at or above the user's signed minimum and within 1.01 to the ceiling. `test_cannotPayLessThanTheUserSigned`,
  `BoundaryTest.test_priceFloorAndCeiling`.
- The entry reading is within `maxEntryLag` after the one the player saw, on the same match.
  `test_cannotPickAnEntryReadingOutsideTheWindow`.
- The daily loss limit always holds, open stakes included, even with a stolen low-limit key.
  `invariant_dailyLossNeverExceeded`, `UserAttackTest.test_aStolenLowLimitKeyIsBoundByItsOwnLimit`, `DailyLossTest`.
- Every limit holds exactly at its edge and refuses one past it: deadline, permission expiry, price, fee, stake,
  daily loss, float cap, silence. `BoundaryTest` (7 tests), `FillTest.test_fillUpToCapExactly`.

**Liveness**
- A compromised operator, oracle or guardian key can be replaced without redeploying, after an announced delay.
  `KeyRotationTest`.
- A pause stops only fills and new calls. Settles, voids, recalls, exits, fee sweeps and admin actions all still
  work. `PauseMatrixTest.test_matrix`.
- One player cannot stop others' opens or settles, and resent batches are safe. A-01 and A-02 above.
- A token that calls the recipient back cannot be used to take a float twice, by `recall` or `exit`.
  `ReentrancyTest` (2 tests).

## Test run

`forge test`: **203 tests, all passing**, in 31 suites:

| Suite | Tests |
|---|---|
| `test/UpDownVault.t.sol`: every function, revert and rejection | 109 |
| `test/audit/Audit.t.sol`: the attacks and edges above | 53 |
| `test/KeyRotation.t.sol` | 17 |
| `test/RuleParity.t.sol` | 7 |
| `test/Gas.t.sol` | 7 |
| `test/invariant/Invariants.t.sol`: 5 invariants and the handler self-check | 6 |
| `test/Eip712.t.sol` | 4 |

Audit campaign, run once on top of the defaults:
- Invariants at 2,000 runs × 150 calls (300,000 calls per invariant): all 5 hold.
- Every fuzz test at 20,000 runs: all pass.

The handler was checked to really reach its daily-loss limit and its grief and replay paths, so the invariants are
exercised, not merely passing.

## Before mainnet

1. An independent audit (the plan's gate).
2. A BSC testnet run with a real Kernel 0.3.1 account, signing a permission through the ZeroDev SDK, to confirm the
   ERC-1271 path end to end.
3. Decide A-05. v2 proves `late_tick` through module 1; other void reasons still rest on the operator.
4. Deploy with `keyChangeDelay` = 24 hours (chosen), and have monitoring page someone on every `KeyChangeProposed`
   (A-06). Reconsider 48 hours once the house pool and balances are large.
5. Make the chain sink and the reconciler read `OrderRejected` and `TradeSkipped` (v2's `CallRejected` and
   `CallSkipped`; A-01, A-02).
6. Optionally, a second static analyser (Aderyn) alongside Slither.
7. A line-by-line review of v2's module code (unchanged in v3): the registry, `_callModule`, `_moduleOpen`,
   `_moduleDecide`, `UpDownModule` (v2's `LineModule`).

## v2: rule modules

The vault keeps the money, the accounts and every limit. A rule module answers two questions: may this call open
(and what state to keep), and how did it come out (with a void label if void). The design is in
[RULE-MODULES.md](RULE-MODULES.md). What changed for security:

| Change | What could go wrong | What stops it | Tests |
|---|---|---|---|
| Modules are called with `staticcall` and a fixed gas limit (`moduleGasLimit`, 200,000 at deploy) | A module writes state, re-enters, burns gas or returns junk | `staticcall` makes writes and re-entry revert. Gas is capped, and the vault reverts `NotEnoughGas` if the operator sent too little to give the module its full limit. At most three words are read back, and each is range-checked. An open the module fails is rejected on its own (`ModuleFailed`); a settle it fails reverts the batch | `HostileModuleTest` (11 modules: reverting, gas-burning, short or out-of-range answers, state-writing, never deciding) |
| The admin adds modules | A bad admin adds a module that decides against players | A module is announced and takes effect only after `keyChangeDelay` (24 hours). It applies only to calls whose signed intent names its id, so existing calls and other games are untouched. Its code hash is pinned at proposal and checked on every use | `RegistryTest` |
| Admin or guardian can close a module | A module found faulty keeps taking calls | Closing stops new calls at once. Open calls still settle, void and exit. The admin reopens at once, like `unpause`, after the code is checked again (changed after the second review: with a delay, a mistaken guardian close would stop calls for 24 hours) | `RegistryTest`, `ScopeTest` |
| Void labels are free `bytes32` | A void with no reason | `voidCalls` and module answers both refuse an empty label | `HostileModuleTest`, `UpDownVault.t.sol` |
| The call's timing moved into signed terms | The operator picks timing against the player | The terms are inside the device-key signature. Module 1 caps the lateness and the entry lag | `PerGameTimingTest`, `LineModuleTest` |

The v2 invariant handler drives two modules (module 1 and a toy that returns every outcome, void included) along with
the v1 attacks. Forged settles include switching a call's module. Results: 2,000 runs × 150 calls with all 5
invariants holding (after A-15), and every fuzz test at 20,000 runs.

## v3: names only

On 5 December 2026, before any mainnet deploy, v2 was renamed to the glossary the whole system now uses (Instant
Markets; agreed 3 December 2026). Names on chain are frozen once a vault is deployed: the contract's name, the
EIP-712 domain every permission and order is signed under, and the events the chain sink reads. So the rename came
first. No check, order of checks, arithmetic, storage layout or refusal number changed.

| Kind | v2 | v3 |
|---|---|---|
| Contracts | `UpDownVault`, `LineModule`, `DeployUpDownVault` | `InstantVault`, `UpDownModule`, `DeployInstantVault` |
| EIP-712 domain | `UpDownVault`, version `2` | `InstantVault`, version `3` |
| Signed types | `CallIntent(account, module, matchId, pick, …)` | `Order(wallet, module, marketId, side, …)` |
| | `Permission(account, deviceKey, floatCap, perCallMax, …)` | `Permission(wallet, sessionKey, balanceCap, perTradeMax, …)` |
| | `Reading(matchId, seq, clock, data)` | `Reading(marketId, seq, clock, line)` |
| Structs | `OpenItem` (`intent`), `CallRecord`, `Account` (`float`) | `Fill` (`order`), `TradeRecord`, `Player` (`balance`) |
| | `SettleItem.call`, `VoidItem.call`, `VoidItem.label` | `SettleItem.trade`, `VoidItem.trade`, `VoidItem.reason` |
| Functions | `fill`, `recall`, `openCalls`, `settleCalls`, `voidCalls` | `deposit`, `withdraw`, `openTrades`, `settleTrades`, `voidTrades` |
| | `hashIntent`, `hashCall`, `floatOf`, `accounts`, `calls` | `hashOrder`, `hashTrade`, `balanceOf`, `players`, `trades` |
| Events | `Filled`, `Recalled` | `Deposited`, `Withdrawn` |
| | `CallOpened`, `CallSettled`, `CallVoided` (`label`) | `TradeOpened`, `TradeSettled`, `TradeVoided` (`reason`) |
| | `CallRejected`, `CallSkipped` | `OrderRejected`, `TradeSkipped` |
| Errors | `OverFloatCap`, `InsufficientFloat` | `OverBalanceCap`, `InsufficientBalance` |
| `Refusal` (numbers kept) | 4 `OverPerCallMax`, 8 `FloatShort`, 15 `WrongMatch` | 4 `OverPerTradeMax`, 8 `BalanceShort`, 15 `WrongMarket` |
| | 18 `UnknownCall`, 19 `StaleCall`, 22 `BadVoidLabel` | 18 `UnknownTrade`, 19 `StaleTrade`, 22 `BadVoidReason` |
| `Outcome` (numbers kept) | 3 `Level` | 3 `Tied` |
| Constants | `CALL_INTENT_TYPEHASH`, `MAX_READINGS_PER_CALL` | `ORDER_TYPEHASH`, `MAX_READINGS_PER_TRADE` |
| Module 1 | codes `BAD_PICK` (1), `BAD_DATA` (7); `readLead`, `encodeLead` | codes `BAD_SIDE` (1), `BAD_LINE` (7); `readLine`, `encodeLine` |
| | terms `(length, readingSeen, entryLag, maxLate)` | terms `(duration, quotedSeq, entryLag, maxLate)`, the same bytes |
| | `open`/`decide(matchId, pick, …)`, answer `voidLabel` | `open`/`decide(marketId, side, …)`, answer `voidReason` |

Unchanged names: `authorise`, `exit`, `revoke`, the admin, key-rotation and module functions, `Authorised`,
`Revoked`, `Exited`, every other error, `Refusal` and `Outcome` value, and the void reason `late_tick`. The rule
module's `open` and `decide` keep their selectors, since only parameter names changed.

How the rename was checked:

- **Source.** The three contracts, with comments removed, were compared token by token against v2 with the map above
  applied. Every remaining difference is a local variable name, the three type strings, the domain name or the
  version. The token counts are identical (7,630 in the vault, 1,151 in module 1, 103 in `RuleModule.sol`).
- **Tests.** All 238 pass, the same tests renamed: unit, hostile-module, key-rotation, audit, parity, fuzz and the 5
  invariants. Four test key labels changed (`aliceDevice`, `bobDevice`, `eveDevice` and the handler's `device`
  prefix became `aliceSession`, `bobSession`, `eveSession` and `session`), which only changes the derived test keys.
- **Signatures.** The `test/fixtures/` JSON was rewritten for v3 and signed again with `cast wallet sign --data`
  (alloy's EIP-712); the vault's three digests recover the signer.
- **Gas.** Per extra trade in a batch, open is 1 gas cheaper and settle 20 to 23 gas dearer. Batch totals move by
  about −540 (open) and +850 (settle), because renamed functions have new selectors and the dispatcher compares
  selectors in numeric order: `openTrades` sorts 24 places earlier than `openCalls`, `settleTrades` 40 places later
  than `settleCalls`, and the module's `decide` one place later. Figures are in the README.
- **Size.** 22,978 bytes of runtime code (v2: 23,018); module 1 3,729 bytes, as in v2.
- **A real Kernel account.** `test/fork/run.sh` deploys v3 on a local copy of BSC mainnet and runs a Kernel 0.3.1
  account (Predict's ECDSA validator) through a v3 permission, deposit, fill, a won settle, a void, a proven
  `late_tick` void and a withdrawal, with real USDT. Every check passes.

The findings above stand as written, under their v2 names. A-05 (the operator can void or hold a trade after it
knows the result) is still open.

## InstantVault v1: pools per event

On 8 December 2026 the owner decided that both chains move from one house pool to **one pool per event**, so each
event's cap is enforced by the contract and not only by the engine's loss budget. The launch vault has no upgrade
path, so this is a new contract, named **InstantVault v1** by the owner (EIP-712 version `1`). This section reviews
everything that changed against the launch vault (`84c7441`): the source diff line by line, each new path against
each party, and the tests that back each conclusion. Like the rest of this document it is an internal review, not
the independent audit.

- **Source reviewed:** `src/InstantVault.sol` at `4aa433e` ("InstantVault v1: one pool per event"), against
  `84c7441`. `src/RuleModule.sol` and `src/modules/UpDownModule.sol` are unchanged, and module 1 is reused as
  deployed (code hash `0xf1c80d2a…f639cba9` on mainnet and testnet).
- **Settings:** solc 0.8.28, `via_ir`, optimizer 800 runs (was 10,000; see V1-08).
- **Slither was not run on v1**: it is not installed on the machine that built it, and installing it was not part of
  this work. Run it (as for v1 to v3) before the mainnet deploy.

### What changed, and what stops each way it could go wrong

| Change | What could go wrong | What stops it | Tests |
|---|---|---|---|
| The house became the **treasury**; `fundHouse` and `withdrawHouse` act on it | The admin reaches pool or player money | `withdrawHouse` is bounded by the treasury alone; a pool's free money only returns to the treasury through the allocator, and locked money never moves | `AdminTest`, `test_adminCannotReachBalancesPoolsOrWithdraw`, invariant `matchesShadowLedger` |
| **Pools**, one slot each (`freeUnits`, `lockedUnits`, `feeUnits`, `openTrades`, `open`) | A trade draws on another event's money; books drift | `_open` reads only the order's pool; settle, void and stale release write only the record's pool, and the record is the hash stored at open; checked conversions (`_u64`) revert rather than wrap | `PoolIsolationTest`, invariants `booksEqualTokenBalance`, `lockedMatchesEachEventsTrades`, `closedPoolsHoldNothing` |
| The **allocator** moves free money between treasury and pools | It moves locked money, or money out of the vault, or acts as another role | Its four functions transfer no token; `sweepPool` is bounded by free money; `closePool` needs no open trade and nothing locked; `openPool` refuses an open pool (which would wipe its books) and the zero id; the role is behind the key-change delay and never the operator's or oracle's key | `PoolLifecycleTest`, `AllocatorLimitsTest` (fuzzed), `KeyRotation`, handler's `attackAllocator` |
| **Event binding**: `Order.eventId`, `EventReading`, `_gather` checks event and market | A trade opens on, or is settled with, another event's readings | The order's event is inside the session key's signature and the trade's id; every reading's event is inside the oracle's signature; `_gather` refuses any reading whose event or market is not the trade's (`WrongMarket`) | `test_revert_readingOfAnotherEvent`, `test_revert_evidenceOfAnotherEvent`, `test_revert_settleOnAnotherEventsEvidence`, handler's `attackCrossEvent` and forged settle moved to another event |
| **Exit** no longer releases house money; **`releaseStale`** (anyone) | A handed-back trade's lock is lost, released twice, or paid to someone | The record stays stored (hash) until released; release needs the matching record and a stale epoch, marks it `DONE`, and only moves money from the pool's locked to its free part; settle and void of a stale trade do the same | `test_staleAfterExitIsSkippedAndReleased`, `StalePoolsTest`, `test_releaseStaleByAnyone`, handler's `releaseStale` and `settleOrVoidStale` |
| **Fees per pool**, moved at sweep and close | Fees lost or paid twice | Fees accrue in the trade's pool and move whole at a sweep or a close; `withdrawFees` pays only the fee balance | `test_feesMoveAtSweepAndClose`, invariant `matchesShadowLedger` |
| **Refusals** 23 (reserved) and 24 `PoolClosed`, checked after `DailyLossLimit`, before `HouseShort` | Numbers drift from the engine's map or the Solana vault | Appended only; the order is fixed and shared with Solana | `test_poolChecksComeAfterDailyLossAndBeforeTheModule` |

No new external call was added: pool moves and `releaseStale` call nothing, so they add no re-entry path. Pool moves
and `releaseStale` work while paused, by design: a paused vault can still return pool money to the treasury, and the
admin can still withdraw the treasury.

### Findings

| ID | Severity | Finding | Status |
|---|---|---|---|
| V1-01 | Info (trust) | The allocator decides each event's cap: it can fund one pool with the whole treasury | By design; monitor `PoolFunded` |
| V1-02 | Low (trust) | A stolen allocator key can sweep or close every idle pool, stopping new trades until it is rotated out | Accepted, as A-06 |
| V1-03 | Info | An exit leaves its trades' locks in their pools until someone releases them | By design (owner's decision) |
| V1-04 | Info | A trade can lock nothing (99 cents at 1.01) and still needs its pool | Handled: pools count open trades |
| V1-05 | Info | The vault checks that orders and readings agree on the event, not that the event is right | Documented |
| V1-06 | Info | `TradeSkipped` carries no event id | Documented |
| V1-07 | Info | A batch's gas limit must leave the module's whole allowance at each module call | Documented (unchanged from the launch vault) |
| V1-08 | Info | 800 optimizer runs to fit the size limit: 1,548 bytes of margin, about 500 gas more per trade | Documented |
| V1-09 | Info | Fees wait in a pool until it is swept or closed | By design; `sweepPool(id, 0)` moves them |

**V1-01 · Info (trust) · The allocator decides each event's cap.** Isolation holds per pool, but the size of each
pool is the allocator's choice: it can open or fund one event's pool with the whole treasury. Alone it cannot lose
anything (it cannot fill, settle or void). Together with a misbehaving operator and oracle, a pool's size is what is
at stake, as the whole house was in the launch vault. Keep the allocator a key of its own (enforced: never the
operator's or oracle's), have the console alert on `PoolOpened` and `PoolFunded` above a threshold, and fund pools to
the engine's per-event budget, not more.

**V1-02 · Low (trust) · A stolen allocator key stops new trades.** It can sweep every pool's free money back to the
treasury and close idle pools, so new orders refuse `HouseShort` or `PoolClosed` until the admin rotates the key
(24 hours). Nothing is lost: swept money is in the treasury, which the admin can withdraw to the Safe, and locked
money stays where it is. Pausing does not stop pool moves (they are bookkeeping); it does stop fills. This is the
same window A-06 accepts for the other keys.

**V1-03 · Info · An exit leaves its trades' locks in their pools.** The owner chose this over releasing at exit (which
would need a per-player, per-event tally costing about 5,000 gas on every open and settle, or an exit that takes
every open trade's record). Until released, a pool counts the trade as open, its free money is lower by the trade's
liability, and it cannot close. Anyone can release (`releaseStale`, with the record from `TradeOpened`), and the
operator's next settle or void of the trade releases it too. Custody is never at stake: the player was paid at exit,
and the lock only moves within its own pool. On Solana the same rule means a stale slot is not reused until released.

**V1-04 · Info · A trade that locks nothing still needs its pool.** With the fee and price rounding, a stake under a
dollar at 1.01 pays back no more than its stake, so its liability is 0 and `HouseShort` cannot refuse it. It still
needs an open pool (`PoolClosed` otherwise), counts in `openTrades`, and keeps its pool from closing; its settle then
moves money only within that pool. Without the count, a pool could close under such a trade and its loss or fee would
land in a closed pool. Tested (`test_revert_closeWithAZeroLiabilityTrade`).

**V1-05 · Info · The vault checks that orders and readings agree on the event, not that the event is right.** A
trade's event is what its order says (signed by the session key) and what its readings say (signed by the oracle);
the vault refuses any disagreement. If the engine itself put a market under the wrong event, consistently for both,
its trades would draw on that event's pool. The engine must give each market one event (INTEGRATION-V1.md).

**V1-06 · Info · `TradeSkipped` carries no event id.** An already-final trade's record is no longer stored (only a
marker), so a skip cannot check the record handed back. The chain sink takes a trade's event from its `TradeOpened`;
a stale release also emits `StaleReleased` with the event id.

**V1-07 · Info · A batch's gas limit must leave the module's whole allowance at each call.** `_callModule` reverts
`NotEnoughGas` unless `moduleGasLimit` (200,000) and its 1/63 can be forwarded, so a settle sized from gas used alone
runs short on chain. The testnet rehearsal hit exactly this with forge's default estimate (130% of gas used); the end
to end uses 300%. Unchanged from the launch vault, whose operator already sizes batch gas from an estimate; noted for
the integration.

**V1-08 · Info · 800 optimizer runs.** At the launch vault's 10,000 runs v1 is 27,062 bytes, over EIP-170's 24,576. At
800 runs it is 23,028 (1,548 bytes of margin, the launch vault's was 1,598); from 900 runs the compiler inlines past
the limit. The launch vault rebuilt at 800 runs costs about 500 gas more per open and 400 per settle. A further feature
will need code moved out.

**V1-09 · Info · Fees wait in a pool until it is swept or closed.** `withdrawFees` pays only the fee balance, so fees
of a pool still open are not withdrawable until the allocator sweeps it (`sweepPool(id, 0)` moves only the fees) or
closes it. This is the shared spec (on Solana, writing the vault-wide balance every batch would serialise batches).

### How it was checked

- **Tests:** 282 pass. Every launch-vault suite was ported (unit, modules, rule parity, EIP-712, gas, key rotation,
  audit, invariant and fork) and extended; `test/Pools.t.sol` (26) is new. The EIP-712 fixtures were rewritten for
  version 1 (`Order.eventId`, `EventReading` as the primary type with `Reading` nested) and signed again with
  `cast wallet sign --data` (alloy's EIP-712); the vault's digests recover the signer.
- **Invariants:** three events with the allocator opening, topping up, sweeping and closing pools; exits handing
  trades back; releases by anyone and by settle or void; and the attacks listed in the README. All six invariants hold
  at 256 runs × 100 calls with no reverts, and at 2,000 runs × 150 calls (300,000 calls per invariant, no reverts).
  A 3,000-call sequence reaches every action (pool closes and refused closes, stale releases, closed-pool and
  short-pool refusals, cross-event and allocator attacks).
- **Fuzz:** every fuzz test at 20,000 runs, all passing, including the allocator fuzz (no token and no locked money
  moves, whatever the allocator calls) and the access-control fuzz, which now covers the four pool functions.
- **A real Kernel account:** `test/fork/run.sh` deploys v1 with the deploy script on a local copy of BSC mainnet,
  reusing the real module 1, and runs a Kernel 0.3.1 account with real USDT through two race pools at once, the pool
  refusals, voids, pool moves, an exit with a trade open and its release, and closing both pools until the vault is
  empty. Every check passes.
- **BSC testnet:** the end to end (`script/testnet-e2e.sh`) with two events open at once; see the README and
  `deployments/bsc-testnet-instant-v1.json`.

The launch vault's findings above still stand for v1 as written (A-05 is still open; A-07's fee redirection now
applies to fees once swept or closed into the fee balance).

### Before the v1 mainnet deploy

1. An independent audit, covering v1 (the plan's gate).
2. Slither on v1, triaged as for the earlier versions.
3. The engine, crisp-trading and the console speaking v1 (INTEGRATION-V1.md), and their testnet run against the v1
   testnet vault.
4. The allocator's mainnet key made in the owner's terminal, as the other role keys were; console alerts on pool
   moves (V1-01, V1-02).
5. The migration in MIGRATION-V1.md.
6. The wallet delay (below): its operator rules (W-02 to W-04) in the engine and operator, and a fresh testnet deploy
   with it and module 2.

## InstantVault v1: the wallet delay

Added on 16 December 2026, before v1's first mainnet deploy, at the owner's request: Instant Markets are to be offered
through outside apps ("builders") whose users hold their own wallets and keys. Internal review only, like the rest of
this file; no independent audit yet.

### What changed

| Change | What could go wrong | What stops it | Tests |
|---|---|---|---|
| `requestWithdrawal()` (the wallet) stamps `players[w].withdrawableAt = now + walletDelaySeconds`; the wallet's own `withdraw` needs a stamp that has passed, and clears it | The request sets money aside and so makes an accepted order fail (`BalanceShort`); the wallet withdraws early; the operator blocks or resets the request; one request serves many withdrawals | The request writes only the stamp: no balance moves. `withdraw` checks the stamp before anything else for a wallet caller and clears it (amount 0 only clears it). Only the wallet's own calls touch it; `exit` clears it | `WithdrawTest` (wait to the second, one request one withdrawal, amount 0, new request restarts, the operator cannot block or reset it, a failed transfer keeps the request, pause), `test_requestMovesNothing`, handler's `requestWithdrawal`, `attackEarlyWithdraw` and `griefBatch` |
| `revoke(key)` brings the permission's end to `now + walletDelaySeconds` (never later) instead of deleting it | The revoke makes an accepted order fail (`NoPermission`); it lengthens a permission; it resets a nonce | Only `validUntil` is lowered; the nonce map is untouched, so the revoked permission still cannot be replayed | `RevokeDelayTest`, `RevokeTest`, `test_cannotRevokeSomeoneElsesKey` |
| `walletDelaySeconds`, a constructor setting (immutable, above 0) | A zero delay switches the protection off | The constructor refuses 0 | `test_revert_badConfig` |
| `Player` gains `withdrawableAt` in its second slot; `Revoked` gains `until`; new `WithdrawalRequested(wallet, at)` and `WithdrawalNotReady(at)` | Opens or settles cost more; the off-chain readers break | The second slot is already read by every open and never written by it; measured open and settle gas is unchanged (63,318 and 36,541 per trade in batches of 50). The `players()` getter returns one more field and `Revoked` one more argument: crisp-trading's v1 ABI is not written yet (INTEGRATION-V1.md) | `test/Gas.t.sol` |

No external call was added. `requestWithdrawal` and the wallet's `withdraw` work while paused, like every other way
out.

### Findings

**W-01 · High (fixed) · A wallet could cancel an accepted order for free.** The operator accepts an order, books it
on the balance it knows, and lands it a moment later. Between the two, the wallet could withdraw its balance or revoke
the key, and the open was refused; the engine then returned the stake. A wallet holding its own key could do this
whenever the first second after its entry went against it. Fixed by the wallet delay: within `walletDelaySeconds` of a
request or a revoke, every order accepted before it still lands. `test_walletCannotUndoAnAcceptedOrder`.

**W-02 · Medium (operator rule) · A request that has waited out the delay is an instant withdrawal.** The vault cannot
know which orders the operator has accepted. The operator must accept no order from a wallet while it has a request
outstanding (from `WithdrawalRequested` until the wallet's `Withdrawn`, or a `WithdrawalRequested` with 0), read every
wallet's `withdrawableAt` from chain after a restart and once a minute, and refuse vault orders when neither the
event watcher nor that read is recent. The delay must be above the longest an accepted order may wait to land; what is
left of it (about 8 minutes) is how late the operator may learn of a request. A check in `_open` refusing orders
whose deadline reaches a pending request was considered and left out: the wallet could lift that refusal by taking its
request back once its trade was winning, and keep the refusal when it was losing.
`test_residual_aMaturedRequestCanUndoAnOrder`.

**W-03 · Medium (operator rule) · Exit after operator silence.** `exit` empties the balance at once after
`silenceSeconds` with no operator call. On BSC every operator call refreshes the clock, so the operator must call well
inside that even with nothing to do (an empty `voidTrades` changes nothing else), and accept no order while its last
call is near `silenceSeconds` old, or from a wallet whose newest open trade is (the stuck-trade exit).
`test_residual_operatorSilenceOpensExitAndAHeartbeatClosesIt`.

**W-04 · Medium (operator rule) · A newer permission replaces the old one at once.** One with smaller limits or an
earlier end makes an accepted order fail. The wallet signs it, but only the operator lands it (`authorise`), so the
operator holds a new permission back until the wallet's accepted orders have landed.
`test_residual_aNewerPermissionCanUndoAnOrder`.

**W-05 · Info · A revoked key keeps working on chain for the delay.** A thief holding a session key could still have
orders filled for up to `walletDelaySeconds` after the wallet revokes it, within the permission's limits, and the money
can only ever go to the wallet. Only the operator submits orders, and it stops taking the key's orders when it sees
`Revoked`, so in practice the key is dead at once.

**W-06 · Info · The wallet's own withdrawal now waits.** A wallet whose operator ignores it reaches its free balance
after `walletDelaySeconds` (10 minutes in the deploy script) rather than at once, and its stakes after
`silenceSeconds` through `exit`, as before. Nothing the operator does can delay or reset a request
(`test_operatorCannotBlockOrResetARequest`).

### How it was checked

- **Tests:** 303 unit, fuzz and audit tests pass (and the 8 invariant tests): 14 are new for the delay and 13 were
  changed for it. The batch-griefing test
  now uses causes a wallet still controls (an order over its balance, one signed by another key); the old version
  (Eve empties her balance before the batch) is now the attack that W-01 closes.
- **Invariants:** the handler's wallet withdrawals go through a request and the delay, a new action makes requests
  alone, and a new attack withdraws before the delay ends. All six invariants hold at 256 runs × 100 calls with no
  reverts, and a 3,000-call sequence reaches every action (38 wallet withdrawals, 101 requests, 56 early-withdrawal
  attacks, 21 griefing batches) with no attack succeeding.
- **Size:** 23,572 bytes of runtime code at 800 optimizer runs, 1,004 under EIP-170 (544 more than before).
- **Not yet run on this version:** Slither, the fork test with a real Kernel account (`test/fork/run.sh`), and a
  testnet deploy. The BSC testnet v1 (`0x7355254CE6B801F24E5521736f6D4EA9A0746721`) predates the delay and module 2 and
  needs a fresh deploy.

### Solana

The Solana vault (`crisp-instant-solana`) has the same levers and needs the same change for the two chains to stay
alike: a `request_withdrawal` stamp on the player account and a wallet `withdraw` that needs it, `revoke` lowering the
permission's end, `exit` clearing the stamp, and a `wallet_delay_seconds` in the vault's config. Its heartbeat already
covers W-03. Not done: Solana is on hold (owner, 16 December 2026), so the two vaults differ here until it is
picked up again.

## InstantVault v1: graded results and module ceilings

Added on 16 December 2026, before v1's first mainnet deploy, from the owner's decision on VAULT-DESIGN-PROPOSAL.md (D1:
a vault generic for every future module's rules; D4: a trade reads only its own market; D5: no module-scoped
permissions; D2 and D3 deferred). Internal review only, like the rest of this file.

### What changed

| Change | What could go wrong | What stops it | Tests |
|---|---|---|---|
| A module answers two shares (parts per million): the part of the stake refunded with the same part of its fee, and the share of the rest's maximum paid, with a reason | A module pays more than was locked; a share is read wrongly; rounding mints or loses a unit | The vault computes everything from the stake, fee and price in integers, rounding down at each step (`settled`, README "What it holds"); a share above 1,000,000, or a refund with no reason, is `ModuleFailed`. The pool's gain is `pay − netBack − won`, never negative, since `(net − netBack) × price / 100 + netBack ≤ pay` for prices of at least 1.00x; what moves always adds up to the stake plus the lock | `test_aGradedResultPaysItsShare`, `test_aHalfLossRefundsHalfTheStakeAndHalfItsFee`, `test_aHalfWinRefundsHalfAndPaysTheOtherHalf`, `testFuzz_settledAddsUpExactlyAndNeverMints` (50,001 runs), `test_decideFailuresRevertTheBatchButTrapNothing` (a share or a refund above the whole, a refund with no reason), the handler's graded toy results against an independently restated shadow ledger |
| A price ceiling per module, pinned at registration | A module listed with a ceiling below par; a ceiling changed later | `proposeModule` and the constructor refuse a ceiling under 1.01; the ceiling sits in the registry entry beside the address and has no setter. An unknown module's order is still refused as unknown, not on its price | `test_eachModuleHasItsOwnPriceCeiling`, `test_revert_aModuleWithNoRoomAbovePar`, `test_proposeThenAddAfterTheDelay` (the ceiling announced) |
| Witness bytes at open and settle | Oversized calldata in a batch | At most `MAX_WITNESS_BYTES` (1,024): an open is rejected `WitnessTooLong` (refusal 25), a settle reverts with it | `test_witnessReachesTheModuleWithinItsLimit`, `test_revert_settleWitnessTooLong` |
| Every module decision is reported as `TradeSettled` (its two shares, its reason, what was returned and the fee); `TradeVoided` is now only the operator's void | An off-chain reader mistakes a module's refund for a settle | The shares say it: a whole refund is (1,000,000, 0) with its reason | `test_moduleOnesTieIsARefund`, `test_lateSettleReadingIsAProvenVoid` |
| `decide` gets the trade's id and the session key that signed it; the trade record carries that key | A module trusts a player's message it should not | The key is the one the vault recovered at open, inside the hashed record. A module checks a signature against it itself; the vault still pays only a share of what was locked | `test_aCloseTheTradesOwnKeySignedPaysItsShare` |

The module interface changed, so module 1 is rebuilt and the launch vault's module 1 is not reused: its code hash is
no longer pinned in the deploy script. `Order`, `Permission` and `EventReading` did not change, so the engine's
signatures and builders' signing stand.

### Findings

**G-01 · Info · The cash-out door has no rule yet.** No module checks a player-signed close today. A future module that
does must bind the close to the trade (its id), the share and a deadline, and refuse a key that is not the record's.

**G-02 · Info · Each step rounds down to a cent.** The refunded part of the stake, of the fee, and the paid share are
each rounded down; what rounds off stays in the event's pool (or, for the fee, in the fees), as every payout's remainder
always has. A one-cent stake half refunded returns nothing. Off-chain code must restate the steps in the same order, in
integers.

**G-03 · Low · Little room is left.** The vault is 24,222 bytes, 354 under EIP-170. An audit fix that adds code may
need code moved out first.

### How it was checked

- 314 unit, fuzz and audit tests pass (11 in `test/GradedResults.t.sol`, the settlement formula fuzzed at 50,001
  runs), and the 8 invariant tests at 256 runs ×
  100 calls with no reverts. The handler's toy module now also answers graded shares: across five 3,000-call seeds,
  each but one paid at least one share, and the shadow ledger matched every time.
- Gas per trade in a batch of 50: open 64,897 (+1,579), settle 39,981 (+3,440), mostly the record's session key, the
  empty witness and the settlement arithmetic.
- Not run on this version: Slither, the Kernel fork test, a testnet deploy.
