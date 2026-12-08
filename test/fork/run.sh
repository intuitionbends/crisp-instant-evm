#!/bin/bash
# Mainnet-copy check: deploys InstantVault v1 (one pool per event) on a local fork of BSC mainnet, reusing the real
# module 1 deployed for the launch vault, and runs a real Kernel 0.3.1 account (Predict's ECDSA validator) through
# permission, deposit, fills and settles on two race pools at once, the pool refusals, void, late void, pool moves,
# an exit with a trade open and its release, and closing both pools, with real USDT.
# Uses only anvil's public test keys; nothing is sent to BSC. Needs crisp-trading checked out beside this repo with
# its node_modules installed (for viem and the ZeroDev SDK), or CRISP_TRADING_DIR pointing at it.
#   test/fork/run.sh            BSC_RPC=... to fork from another RPC
set -euo pipefail
export LC_ALL=C
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RPC="${BSC_RPC:-https://bsc-rpc.publicnode.com}"
PORT=8556
anvil --fork-url "$RPC" --chain-id 56 --port $PORT --silent > /dev/null 2>&1 &
ANVIL=$!
trap 'kill $ANVIL 2>/dev/null' EXIT
for i in $(seq 1 60); do cast chain-id --rpc-url http://127.0.0.1:$PORT >/dev/null 2>&1 && break; sleep 0.5; done
cd "$REPO"
VAULT=$(VAULT_ADMIN=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 VAULT_OPERATOR=0x70997970C51812dc3A010C7d01b50e0d17dc79C8 \
  VAULT_ORACLE=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC VAULT_GUARDIAN=0x90F79bf6EB2c4f870365E785982E1f101E93b906 \
  VAULT_FEE_RECIPIENT=0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65 VAULT_ALLOCATOR=0x14dC79964da2C08b23698B3D3cc7Ca32193d9955 \
  UPDOWN_MODULE=0x7c13573ADEef58Db7330981B811aF05644E25920 \
  forge script script/DeployInstantVault.s.sol --rpc-url http://127.0.0.1:$PORT --broadcast \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 2>&1 | sed -nE 's/.*InstantVault deployed at (0x[0-9a-fA-F]{40}).*/\1/p')
[ -n "$VAULT" ] || { echo "deploy failed"; exit 1; }
node test/fork/kernel-flow.cjs "$VAULT"
