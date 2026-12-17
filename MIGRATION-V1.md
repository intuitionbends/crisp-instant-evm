# Migration plan: the launch vault to InstantVault v1 on BSC mainnet

Planned 8 December 2026; **not executed**. Every step that moves money or deploys is the owner's to start, with the
owner typing every keystore password and signing every Safe transaction. Nothing here names a player, a key or an RPC
key: the player list is built at migration time from the engine's database and the launch vault's events, and stays
out of this repository.

- **From:** the launch vault `0x032133F278A04203935358f1C810190BB9Cb19Da` (source `84c7441`, EIP-712 version `3`), admin
  the owner's Safe, module 1 `0x7c13573ADEef58Db7330981B811aF05644E25920`.
- **To:** a new InstantVault v1 (one pool per event), admin the same Safe, module 1 the same contract (reused; its code
  hash is pinned in `script/DeployInstantVault.s.sol`).

The launch vault cannot be upgraded or emptied by anyone but the paths it already has, so the migration is: stop new
trades on it, let every open trade finish, then move each balance by the vault's own exits (the operator's `withdraw`
to each player's own wallet, the Safe's `withdrawHouse`, anyone's `withdrawFees`), and deposit again into v1. No
contract can move a player's money to v1 directly, by design: a balance only ever leaves to its owner.

## 0. Before anything moves

1. The gates in AUDIT.md, "Before the v1 mainnet deploy": an independent audit covering v1; Slither on v1; the
   integration built (INTEGRATION-V1.md) and its full testnet run against the v1 testnet vault, with two events open.
2. **Keys.** (Superseded by crisp-instant `docs/venue-design.md`, if the owner agrees: v1 gets fresh operator and
   oracle keys, because the old operator keeps draining the launch vault while the new one runs v1, and one address with
   two senders would collide on nonces.) As first planned: v1 keeps the launch vault's operator, oracle and guardian keys (the same addresses, so crisp-trading's
   key handling does not change) and its fee recipient. The **allocator** is a new key, made in the owner's terminal
   as the other role keys were, never the operator's or the oracle's (the vault refuses that).
3. **Rehearsal on a copy of mainnet.** Run the whole migration below on `anvil --fork-url <BSC mainnet>` first, with
   the real launch vault's state and the real player set (impersonating the Safe, the operator and the players'
   accounts, as `test/fork/run.sh` impersonates a Kernel account): every player's v1 balance must equal what they had,
   the launch vault must end empty, and v1's books must equal its token balance. Keep the rehearsal's report with the
   migration record.
4. **Tell players** when trading pauses and for how long (money stays theirs throughout; a player can always withdraw
   from either vault to their own wallet).

## 1. Deploy v1

```bash
VAULT_ADMIN=<the Safe> VAULT_GUARDIAN=<guardian> VAULT_OPERATOR=<operator> VAULT_ORACLE=<oracle> \
VAULT_ALLOCATOR=<new allocator> VAULT_FEE_RECIPIENT=<fee recipient> \
UPDOWN_MODULE=0x7c13573ADEef58Db7330981B811aF05644E25920 \
DEPLOYER_KEYSTORE=~/.foundry/keystores/crisp-instant-bsc-mainnet/deployer.json DEPLOYER=<deployer> \
./script/deploy-mainnet.sh
```

The script simulates against mainnet first, checks the module's code hash and caps, and broadcasts only after the
owner types `DEPLOY`. Then **verify on BscScan** (exact match): Standard-JSON-Input from
`forge verify-contract --show-standard-json-input <vault> src/InstantVault.sol:InstantVault` (solc v0.8.28, `via_ir`,
**800 optimizer runs**, EVM `cancun`, "No License"), and the encoded constructor arguments
(`cast abi-encode "constructor((address,address,address,address,address,address,address,uint256,uint16,bool,uint32,uint32,uint16,uint32,uint32),address[])" ...`).
Read back from the chain: every role, the settings, module 1 = `0x7c13…5920` open, treasury 0, fee 0, not paused,
`admin()` = the Safe. Record it in `deployments/bsc-mainnet-instant-v1.json` (contract addresses and hashes only).

## 2. Stop new trades on the launch vault, and let every open trade finish

1. Switch every race and market off for the vault in the console (the engine stops booking BSC trades).
2. The guardian calls `pause()` on the launch vault: it stops `deposit` and `openTrades` only. Settles, voids,
   withdrawals, exits and fee sweeps keep working while paused.
3. The operator settles or voids every open trade as usual. Done when every player's `openStakeUnits` is 0 and
   `house().locked` is 0 (read them; the engine's mirror must agree). A trade that cannot be settled is voided with its
   engine reason, which returns the whole stake.
4. The operator must keep acting on the launch vault through all of this (settles, withdrawals), so its silence clock
   never opens `exit` there mid-migration; a player who exits anyway simply receives their balance, as always.

## 3. Move every player's balance

For each player with a balance on the launch vault (from the engine's `vault_accounts` and the launch vault's
`Deposited` / `Withdrawn` / `Exited` events, reconciled):

1. The operator calls `withdraw(wallet, type(uint256).max)` on the launch vault: the whole balance goes to the
   player's own account (their Predict Kernel account), and nowhere else.
2. crisp-trading's account setup runs against v1 (`VaultAccounts.setup`, idempotent): the sponsored user operation
   that lets **v1** take USDT from the account, a new `Permission` signed by the account under v1's domain (version
   `1`), and the operator's `authorise` on v1. The session key can stay the same.
3. The operator calls `deposit(wallet, sessionKey, amount)` on v1 for exactly what step 1 sent.
4. The engine's books are reconciled per player: the v1 balance equals the launch-vault balance moved, and the
   engine's reconciliation shows no alarm.

Do players in batches (for example 20 at a time) and check each batch before the next. A player whose account cannot
sign (a broken Kernel, a missing owner key) keeps the USDT in their own account; their next Fund In deposits it into
v1. Nothing is ever stuck in the launch vault: a player can withdraw from it to their own wallet, and the operator
can do it for them, at any time.

## 4. Move the house and the fees

1. Anyone calls `withdrawFees()` on the launch vault: the fee balance goes to the fee recipient.
2. The Safe calls `withdrawHouse(<the Safe>, house().free)` on the launch vault (all of it: nothing is locked by now).
3. The Safe approves v1 and calls `fundHouse(amount)` on v1: the money is in v1's **treasury**, backing nothing yet.
4. The Safe sets v1's fee ceiling to the launch vault's (`setFeeBps`).
5. The allocator opens a pool for each event that should trade, at that event's budget (`openPool(eventId, amount)`,
   whole cents), as the console asks. Nothing can trade on v1 before a pool is open.

## 5. Switch the system to v1

1. crisp-trading: `INSTANT_VAULT_ADDRESS` = v1, `INSTANT_VAULT_VERSION` = `1`, the allocator process started with its
   key; operator and oracle restarted onto v1 (one at a time, readiness checked, as their deploys do).
2. The engine on its v1 shapes (event ids in orders and readings, per-event pool readings).
3. The console shows pools per event; switch races back on for the vault.
4. The first trade on v1 is watched end to end: open, settle, the pool's books, the engine's mirror.

## 6. Verify

- v1 on BscScan, exact match, admin the Safe, every role as intended, module 1 the reused contract.
- v1's USDT balance = treasury + every pool (free, locked, fees) + every player's balance and open stakes + the fee
  balance (the invariant the tests prove; check it on chain with a read-only script).
- Every migrated player's v1 balance equals the balance they had on the launch vault; the count of players moved
  equals the count with a balance.
- The launch vault: paused, every balance 0, `house()` 0 and 0, fees 0; its USDT balance 0 apart from tokens anyone sent
  it directly. It stays deployed and paused for the record; the Safe keeps its admin role.

## Rollback

- **Before any balance moves** (steps 1 and 2): unpause the launch vault (the Safe) and switch races back on. v1 is
  simply left unused.
- **After some balances moved:** the same paths in reverse. Each player's v1 balance goes back to their own account
  (`withdraw`) and into the launch vault (`deposit`, after unpausing it); the Safe withdraws v1's treasury
  (`withdrawHouse`, after the allocator sweeps and closes every pool) and funds the launch vault's house. At no point
  does any contract hold money that only it can release.

## What can go wrong, and what stops it

| Risk | What stops it |
|---|---|
| A trade still open when balances move | Step 2 ends only when every open stake and the house's locked money are 0; the launch vault stays paused, so nothing new opens |
| A balance sent somewhere other than its owner | Neither vault can: `withdraw` pays only `wallet` itself |
| A player re-deposited twice, or not at all | Step 3 deposits exactly what step 1 sent, per player, checked against the engine's books batch by batch |
| The house sent to the wrong address | The Safe signs `withdrawHouse` to itself, then funds v1's treasury; both are Safe transactions the owner reviews |
| A wrong role on v1 | The deploy script refuses an allocator equal to the operator or oracle, checks every role after deploy, and the owner reads them back before step 2 |
| v1 misbehaves after the switch | The guardian pauses v1 (fills and deposits stop; withdrawals, exits and pool moves keep working); the rollback above |
