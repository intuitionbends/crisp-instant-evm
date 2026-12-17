#!/usr/bin/env bash
# Readies an InstantVault v1 testnet vault for test trading, as its admin (the deployer): mints test USDT to the admin,
# funds the treasury with it up to the amount, sets the 1% fee, and gives the allocator gas (0.02 tBNB when it holds
# under 0.01). Pools are opened per event by the allocator. Testnet only; asks for the deployer keystore password once.
# Each step already done is skipped, so it can be run again after a failure.
#   ./script/testnet-setup.sh <vault address> <allocator address> [treasury amount in tUSDT, default 1000]
set -euo pipefail
cd "$(dirname "$0")/.."
VAULT="${1:-}"; ALLOCATOR="${2:-}"
[[ "$VAULT" =~ ^0x[0-9a-fA-F]{40}$ && "$ALLOCATOR" =~ ^0x[0-9a-fA-F]{40}$ ]] || { echo "usage: ./script/testnet-setup.sh <vault address> <allocator address> [tUSDT]"; exit 1; }
RPC=https://bsc-testnet-rpc.publicnode.com
KEYSTORE="$HOME/.foundry/keystores/crisp-instant-bsc-testnet/deployer.json"
ADMIN=0x599db79A2f192A14bfef857462025014305AB33c
TUSDT=0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570
[ "$(cast chain-id --rpc-url "$RPC")" = "97" ] || { echo "not BSC testnet"; exit 1; }
[ "$(cast call "$VAULT" 'admin()(address)' --rpc-url "$RPC" | tr 'A-F' 'a-f')" = "$(echo "$ADMIN" | tr 'A-F' 'a-f')" ] || { echo "$VAULT is not a vault the deployer administers"; exit 1; }
[ "$(cast call "$VAULT" 'allocator()(address)' --rpc-url "$RPC" | tr 'A-F' 'a-f')" = "$(echo "$ALLOCATOR" | tr 'A-F' 'a-f')" ] || { echo "$ALLOCATOR is not this vault's allocator"; exit 1; }
read -r -s -p "Deployer keystore password: " PASSWORD; echo
PWFILE=$(mktemp); chmod 600 "$PWFILE"; trap 'rm -f "$PWFILE"' EXIT; printf '%s' "$PASSWORD" > "$PWFILE"; unset PASSWORD
# The public RPC is several nodes behind a balancer: one may not have seen the last transaction yet. So the next
# transaction number is counted here, and each step is skipped if it is already done (the script can be run again).
NONCE=$(for i in 1 2 3 4 5; do cast nonce "$ADMIN" --block pending --rpc-url "$RPC"; done | sort -n | tail -1)
send() {
  local out
  out=$(cast send "$@" --rpc-url "$RPC" --keystore "$KEYSTORE" --password-file "$PWFILE" --nonce "$NONCE" --json 2>&1) || { echo "   FAILED: $out"; exit 1; }
  echo "$out" | python3 -c "import json,sys; r=json.load(sys.stdin); print('  ', 'ok' if r['status'] in ('0x1', 1, '1') else 'FAILED', r['transactionHash'])"
  NONCE=$((NONCE + 1))
}
WANT=$(cast to-wei "${3:-1000}")
have() { cast call "$@" --rpc-url "$RPC" | awk '{print $1}' | head -1; }
FREE=$(have "$VAULT" 'treasury()(uint128)')
if python3 -c "import sys; sys.exit(0 if $FREE >= $WANT else 1)"; then
  echo "The treasury already holds $(cast from-wei "$FREE") tUSDT: nothing to fund"
else
  NEED=$(python3 -c "print($WANT - $FREE)")
  if python3 -c "import sys; sys.exit(0 if $(have "$TUSDT" 'balanceOf(address)(uint256)' "$ADMIN") >= $NEED else 1)"; then echo "Admin already holds the tUSDT"; else echo "Mint tUSDT to the admin"; send "$TUSDT" "mint(address,uint256)" "$ADMIN" "$NEED"; fi
  if python3 -c "import sys; sys.exit(0 if $(have "$TUSDT" 'allowance(address,address)(uint256)' "$ADMIN" "$VAULT") >= $NEED else 1)"; then echo "The vault may already take it"; else echo "Let the vault take it"; send "$TUSDT" "approve(address,uint256)" "$VAULT" "$NEED"; fi
  echo "Fund the treasury"; send "$VAULT" "fundHouse(uint256)" "$NEED"
fi
FEE=$(cast call "$VAULT" 'state()(uint128,uint64,uint16,bool)' --rpc-url "$RPC" | sed -n 3p | awk '{print $1}')
if [ "$FEE" = "100" ]; then echo "Fee already 1%"; else echo "Set the fee to 1%"; send "$VAULT" "setFeeBps(uint16)" 100; fi
GAS=$(cast balance "$ALLOCATOR" --rpc-url "$RPC")
if python3 -c "import sys; sys.exit(0 if $GAS >= 10**16 else 1)"; then echo "The allocator has gas"; else echo "Give the allocator 0.02 tBNB"; send "$ALLOCATOR" --value 0.02ether; fi
echo
echo "Treasury:             $(cast call "$VAULT" 'treasury()(uint128)' --rpc-url "$RPC")"
echo "Fee ceiling (bps):    $(cast call "$VAULT" 'state()(uint128,uint64,uint16,bool)' --rpc-url "$RPC" | sed -n 3p)"
echo "Allocator gas:        $(cast balance "$ALLOCATOR" --ether --rpc-url "$RPC") tBNB"
