#!/usr/bin/env bash
# Deploys InstantVault v1 (one pool per event, with the wallet delay, graded results and fee-proportional refunds) to
# BSC testnet (chain 97) from the deployer keystore, on the test USDT already deployed (anyone can mint it). It deploys
# a new UpDownModule (module 1) and TimedUpDownModule (module 2) with it. The deployer is the admin, the guardian and
# the fee recipient; the operator and the oracle are the existing testnet keys; the allocator has its own key, as on
# mainnet (script/testnet-new-allocator.sh makes it).
# Run from the repository root:  ./script/deploy-testnet.sh <allocator address>
# It asks for the deployer keystore's password. Only public addresses are in this file.
set -euo pipefail
cd "$(dirname "$0")/.."
ALLOCATOR="${1:-}"
[[ "$ALLOCATOR" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "usage: ./script/deploy-testnet.sh <allocator address>"; exit 1; }

# PublicNode keeps old state. forge pins its fork block before it asks for the password, and the BNB dataseed forgets
# state after about a minute, so a slow password entry there fails the simulation (nothing is sent).
RPC=https://bsc-testnet-rpc.publicnode.com
KEYSTORE="$HOME/.foundry/keystores/crisp-instant-bsc-testnet/deployer.json"

DEPLOYER=0x599db79A2f192A14bfef857462025014305AB33c
export VAULT_ADMIN=$DEPLOYER
export VAULT_GUARDIAN=$DEPLOYER
export VAULT_FEE_RECIPIENT=$DEPLOYER
export VAULT_ALLOCATOR=$ALLOCATOR
export VAULT_OPERATOR=0xD97d8C0451FCC2ef4078cdE3628fCd3Aa12220bF
export VAULT_ORACLE=0x9596702B27dD4b8F126c21383e298363410e9487
export TEST_TOKEN=0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570

[ "$(cast chain-id --rpc-url "$RPC")" = "97" ] || { echo "not BSC testnet"; exit 1; }
echo "Deployer balance: $(cast balance "$DEPLOYER" --ether --rpc-url "$RPC") tBNB"

forge script script/DeployInstantVault.s.sol \
  --rpc-url "$RPC" \
  --keystore "$KEYSTORE" \
  --sender "$DEPLOYER" \
  --broadcast --slow

# What was deployed, from forge's own broadcast record.
python3 - <<'EOF'
import json
run = json.load(open("broadcast/DeployInstantVault.s.sol/97/run-latest.json"))
receipts = {r["transactionHash"]: r for r in run.get("receipts", [])}
for t in run["transactions"]:
    if t.get("transactionType") == "CREATE":
        r = receipts.get(t["hash"], {})
        ok = r.get("status") in ("0x1", 1, "1")
        print(f'{t["contractName"]:18} {t["contractAddress"]}  tx {t["hash"]}  {"ok" if ok else "NOT CONFIRMED"}')
EOF
# Foundry 1.0's Sourcify step fails against Sourcify's current API; publish source afterwards through Sourcify's
# v2 API, or BscScan's form, with the compiler input from `forge verify-contract --show-standard-json-input`.
