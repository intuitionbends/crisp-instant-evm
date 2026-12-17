#!/usr/bin/env bash
# Deploys InstantVault v1 (one pool per event, with the wallet delay, graded results and fee-proportional refunds) to
# BSC mainnet (chain 56) on BSC USDT, from the mainnet deployer keystore. It deploys a new UpDownModule (module 1) and
# TimedUpDownModule (module 2) with it, both open; either can be closed at once by the admin or the guardian.
#
# Roles (public addresses; deployments/bsc-mainnet.json and the keystores' addresses.txt):
#   admin          the owner's Safe 0xDc95Dc3021A82C0635d9AB6A55aF41c80A20C380
#   operator       0x7B5775945BcAf2F84Bd7bc333B6C8312e56dfEEb (the launch vault's)
#   oracle         0x61A2d2c933A9d83BA359F7865D9190460521Dff5 (the launch vault's)
#   guardian       0xBBA88c958C2cd3f712E23c5c42B5caA0D4b1addE
#   fee recipient  0x7798b861a4bB778E940BB62F10A4AeeDDce61033
#   allocator      the argument: its own key (script/new-allocator.sh bsc-mainnet), never the admin's
#
#   ./script/deploy-mainnet.sh <allocator address>
#
# It checks every role, runs the deploy as a simulation against mainnet (nothing sent), then asks you to type DEPLOY
# before it broadcasts with the deployer keystore (which asks for its password). test/fork/run.sh is the same deploy
# on a copy of mainnet, with a real Kernel account through the whole flow.
set -euo pipefail
cd "$(dirname "$0")/.."
ALLOCATOR="${1:-}"
[[ "$ALLOCATOR" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "usage: ./script/deploy-mainnet.sh <allocator address>"; exit 1; }

# PublicNode keeps old state: forge pins its fork block before it asks for the password, and the BNB dataseed forgets
# state quickly, so a slow password entry there fails the simulation (nothing is sent).
RPC="${BSC_RPC:-https://bsc-rpc.publicnode.com}"
KEYS="$HOME/.foundry/keystores/crisp-instant-bsc-mainnet"
DEPLOYER_KEYSTORE="$KEYS/deployer.json"
DEPLOYER=0x1C0d1082ebcF10DC47030EbD7789cb3167a3f3E6
export VAULT_ADMIN=0xDc95Dc3021A82C0635d9AB6A55aF41c80A20C380
export VAULT_OPERATOR=0x7B5775945BcAf2F84Bd7bc333B6C8312e56dfEEb
export VAULT_ORACLE=0x61A2d2c933A9d83BA359F7865D9190460521Dff5
export VAULT_GUARDIAN=0xBBA88c958C2cd3f712E23c5c42B5caA0D4b1addE
export VAULT_FEE_RECIPIENT=0x7798b861a4bB778E940BB62F10A4AeeDDce61033
export VAULT_ALLOCATOR=$ALLOCATOR
unset TEST_TOKEN

lower() { tr '[:upper:]' '[:lower:]'; }
[ "$(cast chain-id --rpc-url "$RPC")" = "56" ] || { echo "$RPC is not BSC mainnet"; exit 1; }
[ -f "$DEPLOYER_KEYSTORE" ] || { echo "no keystore at $DEPLOYER_KEYSTORE"; exit 1; }
# The keystore folder's own record of each role, where it has one.
for role in operator oracle guardian deployer allocator; do
  recorded=$(sed -n "s/^$role  *\(0x[0-9a-fA-F]\{40\}\)$/\1/p" "$KEYS/addresses.txt" 2>/dev/null | tail -1 | lower)
  case $role in operator) want=$VAULT_OPERATOR ;; oracle) want=$VAULT_ORACLE ;; guardian) want=$VAULT_GUARDIAN ;; deployer) want=$DEPLOYER ;; allocator) want=$ALLOCATOR ;; esac
  [ -z "$recorded" ] && { echo "note: no $role in $KEYS/addresses.txt"; continue; }
  [ "$recorded" = "$(echo "$want" | lower)" ] || { echo "the $role here is $want; $KEYS/addresses.txt says $recorded"; exit 1; }
done
[ "$(cast code "$VAULT_ADMIN" --rpc-url "$RPC")" != "0x" ] || { echo "the admin $VAULT_ADMIN has no code: it must be the Safe"; exit 1; }
for a in "$VAULT_OPERATOR" "$VAULT_ORACLE" "$VAULT_GUARDIAN" "$VAULT_FEE_RECIPIENT" "$ALLOCATOR"; do
  [ "$(echo "$a" | lower)" != "$(echo "$VAULT_ADMIN" | lower)" ] || { echo "$a is the admin: every hot role has its own key"; exit 1; }
done
echo "Deployer $DEPLOYER: $(cast balance "$DEPLOYER" --ether --rpc-url "$RPC") BNB"
echo "Allocator $ALLOCATOR: $(cast balance "$ALLOCATOR" --ether --rpc-url "$RPC") BNB (it needs some before it can open pools)"
echo
echo "== Simulation against mainnet (nothing is sent)"
forge script script/DeployInstantVault.s.sol --rpc-url "$RPC" --sender "$DEPLOYER"
echo
read -r -p "Type DEPLOY to broadcast InstantVault v1 to BSC mainnet: " answer
[ "$answer" = "DEPLOY" ] || { echo "Nothing sent."; exit 1; }
forge script script/DeployInstantVault.s.sol --rpc-url "$RPC" --keystore "$DEPLOYER_KEYSTORE" --sender "$DEPLOYER" --broadcast --slow

# What was deployed, from forge's own broadcast record.
python3 - <<'PY'
import json
run = json.load(open("broadcast/DeployInstantVault.s.sol/56/run-latest.json"))
receipts = {r["transactionHash"]: r for r in run.get("receipts", [])}
for t in run["transactions"]:
    if t.get("transactionType") == "CREATE":
        ok = receipts.get(t["hash"], {}).get("status") in ("0x1", 1, "1")
        print(f'{t["contractName"]:18} {t["contractAddress"]}  tx {t["hash"]}  {"ok" if ok else "NOT CONFIRMED"}')
PY
echo
echo "Next: verify the source on BscScan, then the Safe sets the fee and funds the treasury (fundHouse) when CRISP"
echo "moves to the venue; pools are opened by the allocator."
