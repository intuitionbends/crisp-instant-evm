#!/usr/bin/env bash
# Deploys InstantVault v1 (one pool per event) to BSC mainnet (chain 56), on BSC USDT, from a Foundry keystore,
# reusing the UpDownModule deployed for the launch vault as module 1 (UPDOWN_MODULE; its code hash is pinned in the
# deploy script). For the migration in MIGRATION-V1.md only. Nothing here holds a key: role addresses come from the
# environment, and the keystore asks for its password.
#
#   VAULT_ADMIN=0x<Safe> VAULT_GUARDIAN=0x... VAULT_OPERATOR=0x... VAULT_ORACLE=0x... VAULT_ALLOCATOR=0x... \
#   VAULT_FEE_RECIPIENT=0x... UPDOWN_MODULE=0x7c13573ADEef58Db7330981B811aF05644E25920 \
#   DEPLOYER_KEYSTORE=~/.foundry/keystores/<path> DEPLOYER=0x... ./script/deploy-mainnet.sh
#
# It first runs the deploy as a simulation against mainnet (nothing sent) and prints what it would deploy, then asks
# you to type DEPLOY before it broadcasts. Run test/fork/run.sh first: it is the same deploy on a copy of mainnet.
set -euo pipefail
cd "$(dirname "$0")/.."

RPC="${BSC_RPC:-https://bsc-dataseed.bnbchain.org}"
for name in VAULT_ADMIN VAULT_GUARDIAN VAULT_OPERATOR VAULT_ORACLE VAULT_ALLOCATOR VAULT_FEE_RECIPIENT UPDOWN_MODULE DEPLOYER_KEYSTORE DEPLOYER; do
  [ -n "${!name:-}" ] || { echo "set $name"; exit 1; }
done
export VAULT_ADMIN VAULT_GUARDIAN VAULT_OPERATOR VAULT_ORACLE VAULT_ALLOCATOR VAULT_FEE_RECIPIENT UPDOWN_MODULE
[ "$(cast chain-id --rpc-url "$RPC")" = "56" ] || { echo "$RPC is not BSC mainnet"; exit 1; }
[ -f "${DEPLOYER_KEYSTORE/#\~/$HOME}" ] || { echo "no keystore at $DEPLOYER_KEYSTORE"; exit 1; }

echo "Deployer $DEPLOYER: $(cast balance "$DEPLOYER" --ether --rpc-url "$RPC") BNB"
echo "Admin $VAULT_ADMIN has $( [ "$(cast code "$VAULT_ADMIN" --rpc-url "$RPC")" = "0x" ] && echo "no code (a plain wallet, not a Safe)" || echo "code (a contract, as a Safe should)")"
echo
echo "== Simulation against mainnet (nothing is sent)"
forge script script/DeployInstantVault.s.sol --rpc-url "$RPC" --sender "$DEPLOYER"
echo
read -r -p "Type DEPLOY to broadcast InstantVault v1 to BSC mainnet: " answer
[ "$answer" = "DEPLOY" ] || { echo "Nothing sent."; exit 1; }
forge script script/DeployInstantVault.s.sol --rpc-url "$RPC" --keystore "${DEPLOYER_KEYSTORE/#\~/$HOME}" --sender "$DEPLOYER" --broadcast --slow
echo
echo "Deployed. The record is in broadcast/DeployInstantVault.s.sol/56/run-latest.json."
echo "Next: verify the source on BscScan (Standard-JSON-Input, v0.8.28+commit.7893614a, 800 runs), then follow"
echo "MIGRATION-V1.md: the treasury is funded from the Safe (fundHouse) and pools are opened by the allocator."
