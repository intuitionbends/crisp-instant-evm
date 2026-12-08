#!/usr/bin/env bash
# End to end on InstantVault v1 with two events' pools open at once (script/TestnetE2E.s.sol).
#
#   ./script/testnet-e2e.sh rehearse     on a local fork of BSC testnet: deploys v1 there with anvil's public test
#                                        keys as every role, then runs the whole flow. No real key, nothing sent.
#   ./script/testnet-e2e.sh 0x<vault>    on BSC testnet, against the v1 vault deployed by ./script/deploy-testnet.sh.
#                                        Asks for three keystore passwords, in this order: deployer (admin and
#                                        allocator), operator, oracle.
# Run from the repository root. The test players' keys are drawn at random in memory for each run and never stored.
# A rehearsal also writes forge's broadcast logs under broadcast/*/97/ (git-ignored), beside the real runs': the real
# deploy and end to end are recorded in deployments/bsc-testnet-instant-v1.json.
# Gas limits are 3x forge's estimate: the vault refuses to call a module unless the module's whole gas allowance
# (200,000) is left, which gas used alone does not show, so a settle sized from gas used runs short on chain.
set -euo pipefail
cd "$(dirname "$0")/.."
# PublicNode, not the BNB dataseed: forge pins a block before it asks for the passwords and simulates against that
# block's state afterwards, and the dataseed serves only about a minute of past state (it answered "missing trie node"
# once the passwords took longer). PublicNode serves at least 3,000 blocks (~20 minutes) back.
TESTNET_RPC=https://bsc-testnet-rpc.publicnode.com

if [ "${1:-}" = "rehearse" ]; then
  PORT=8557
  anvil --fork-url "$TESTNET_RPC" --chain-id 97 --port $PORT --block-time 1 --silent > /dev/null 2>&1 &
  ANVIL=$!
  trap 'kill $ANVIL 2>/dev/null' EXIT
  for i in $(seq 1 60); do cast chain-id --rpc-url http://127.0.0.1:$PORT >/dev/null 2>&1 && break; sleep 0.5; done
  RPC=http://127.0.0.1:$PORT
  # anvil's public keys 0 (admin, guardian, fee recipient, allocator), 1 (operator), 2 (oracle)
  K0=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
  K1=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d
  K2=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
  export ADMIN=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 OPERATOR=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
  export ORACLE=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
  VAULT=$(VAULT_ADMIN=$ADMIN VAULT_GUARDIAN=$ADMIN VAULT_FEE_RECIPIENT=$ADMIN VAULT_ALLOCATOR=$ADMIN \
    VAULT_OPERATOR=$OPERATOR VAULT_ORACLE=$ORACLE TEST_TOKEN=0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570 \
    UPDOWN_MODULE=0xDEE7738339020665231Fd8dC5Bab52aF0D21981c \
    forge script script/DeployInstantVault.s.sol --rpc-url $RPC --broadcast --private-key $K0 2>&1 \
    | sed -nE 's/.*InstantVault deployed at (0x[0-9a-fA-F]{40}).*/\1/p')
  [ -n "$VAULT" ] || { echo "deploy failed"; exit 1; }
  echo "Rehearsal vault: $VAULT (local fork of BSC testnet)"
  VAULT=$VAULT forge script script/TestnetE2E.s.sol --rpc-url $RPC --broadcast --slow --gas-estimate-multiplier 300 \
    --private-keys $K0 --private-keys $K1 --private-keys $K2
  exit 0
fi

VAULT="${1:?usage: ./script/testnet-e2e.sh rehearse | 0x<vault address>}"
KEYS="$HOME/.foundry/keystores/crisp-instant-bsc-testnet"
export ADMIN=0x599db79A2f192A14bfef857462025014305AB33c
export OPERATOR=0xD97d8C0451FCC2ef4078cdE3628fCd3Aa12220bF
export ORACLE=0x9596702B27dD4b8F126c21383e298363410e9487
[ "$(cast chain-id --rpc-url "$TESTNET_RPC")" = "97" ] || { echo "not BSC testnet"; exit 1; }
echo "Admin $ADMIN: $(cast balance $ADMIN --ether --rpc-url "$TESTNET_RPC") tBNB; operator $OPERATOR: $(cast balance $OPERATOR --ether --rpc-url "$TESTNET_RPC") tBNB"
echo "Three keystore passwords follow, in this order: deployer, operator, oracle."
VAULT=$VAULT forge script script/TestnetE2E.s.sol --rpc-url "$TESTNET_RPC" --broadcast --slow --gas-estimate-multiplier 300 \
  --keystores "$KEYS/deployer.json" --keystores "$KEYS/operator.json" --keystores "$KEYS/oracle.json"
