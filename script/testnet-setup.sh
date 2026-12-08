#!/usr/bin/env bash
# Readies the InstantVault v1 testnet vault for test trading, as its admin (the deployer): mints test USDT to the admin,
# funds the treasury with it up to the amount, and sets the 1% fee. Pools are opened per event by the allocator (on
# testnet, also the deployer). Testnet only; asks for the deployer keystore password once.
# Each step already done is skipped, so it can be run again after a failure.
#   ./script/testnet-setup.sh [treasury amount in tUSDT, default 1000]
set -euo pipefail
cd "$(dirname "$0")/.."
RPC=https://bsc-testnet-dataseed.bnbchain.org
KEYSTORE="$HOME/.foundry/keystores/crisp-instant-bsc-testnet/deployer.json"
ADMIN=0x599db79A2f192A14bfef857462025014305AB33c
VAULT=0x7355254CE6B801F24E5521736f6D4EA9A0746721
TUSDT=0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570
[ "$(cast chain-id --rpc-url "$RPC")" = "97" ] || { echo "not BSC testnet"; exit 1; }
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
WANT=$(cast to-wei "${1:-1000}")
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
echo
echo "Treasury:             $(cast call "$VAULT" 'treasury()(uint128)' --rpc-url "$RPC")"
echo "Fee ceiling (bps):    $(cast call "$VAULT" 'state()(uint128,uint64,uint16,bool)' --rpc-url "$RPC" | sed -n 3p)"
