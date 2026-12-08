#!/usr/bin/env bash
# Deploys InstantVault v1 (one pool per event) to BSC testnet (chain 97) from the deployer keystore, on the test USDT
# already deployed (anyone can mint it), reusing the UpDownModule deployed for the v3 testnet vault as module 1.
# The deployer is the admin, the guardian, the fee recipient and, on testnet only, the allocator; the operator and the
# oracle are the existing testnet keys.
# Run from the repository root:  ./script/deploy-testnet.sh
# It asks for the deployer keystore's password. Only public addresses are in this file.
set -euo pipefail
cd "$(dirname "$0")/.."

RPC=https://bsc-testnet-dataseed.bnbchain.org
KEYSTORE="$HOME/.foundry/keystores/crisp-instant-bsc-testnet/deployer.json"

DEPLOYER=0x599db79A2f192A14bfef857462025014305AB33c
export VAULT_ADMIN=$DEPLOYER
export VAULT_GUARDIAN=$DEPLOYER
export VAULT_FEE_RECIPIENT=$DEPLOYER
export VAULT_ALLOCATOR=$DEPLOYER
export VAULT_OPERATOR=0xD97d8C0451FCC2ef4078cdE3628fCd3Aa12220bF
export VAULT_ORACLE=0x9596702B27dD4b8F126c21383e298363410e9487
export TEST_TOKEN=0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570
export UPDOWN_MODULE=0xDEE7738339020665231Fd8dC5Bab52aF0D21981c

[ "$(cast chain-id --rpc-url "$RPC")" = "97" ] || { echo "not BSC testnet"; exit 1; }
echo "Deployer balance: $(cast balance "$DEPLOYER" --ether --rpc-url "$RPC") tBNB"

forge script script/DeployInstantVault.s.sol \
  --rpc-url "$RPC" \
  --keystore "$KEYSTORE" \
  --sender "$DEPLOYER" \
  --broadcast --slow
# Foundry 1.0's Sourcify step fails against Sourcify's current API; publish source afterwards through Sourcify's
# v2 API, or BscScan's form, with the compiler input from `forge verify-contract --show-standard-json-input`.
