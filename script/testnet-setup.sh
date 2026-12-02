#!/usr/bin/env bash
# Readies the v2 testnet vault for test trading, as its admin (the deployer): mints test USDT to the admin, funds the
# house pool with it, and sets the 1% fee. Testnet only; asks for the deployer keystore password once.
#   ./script/testnet-setup.sh [house amount in tUSDT, default 1000]
set -euo pipefail
cd "$(dirname "$0")/.."
RPC=https://bsc-testnet-dataseed.bnbchain.org
KEYSTORE="$HOME/.foundry/keystores/crisp-updown-testnet/deployer/551a7f1e-a4c8-4d12-a8c0-2f57158928d3"
ADMIN=0x599db79A2f192A14bfef857462025014305AB33c
VAULT=0xAed0C5B61005039BF60b98c86A84B961822c6E92
TUSDT=0x6e1A88AD2cD18f3dA0f79FF14D20D939f8b74570
AMOUNT="${1:-1000}e18"
[ "$(cast chain-id --rpc-url "$RPC")" = "97" ] || { echo "not BSC testnet"; exit 1; }
read -r -s -p "Deployer keystore password: " PASSWORD; echo
PWFILE=$(mktemp); chmod 600 "$PWFILE"; trap 'rm -f "$PWFILE"' EXIT; printf '%s' "$PASSWORD" > "$PWFILE"; unset PASSWORD
send() { cast send "$@" --rpc-url "$RPC" --keystore "$KEYSTORE" --password-file "$PWFILE" --json | python3 -c "import json,sys; r=json.load(sys.stdin); print('  ', 'ok' if r['status'] in ('0x1', 1, '1') else 'FAILED', r['transactionHash'])"; }
echo "Mint $AMOUNT tUSDT to the admin";  send "$TUSDT" "mint(address,uint256)" "$ADMIN" "$AMOUNT"
echo "Let the vault take it";            send "$TUSDT" "approve(address,uint256)" "$VAULT" "$AMOUNT"
echo "Fund the house pool";              send "$VAULT" "fundHouse(uint256)" "$AMOUNT"
echo "Set the fee to 1%";                send "$VAULT" "setFeeBps(uint16)" 100
echo
echo "House (free, locked): $(cast call "$VAULT" 'house()(uint256,uint256)' --rpc-url "$RPC" | tr '\n' ' ')"
echo "Fee ceiling (bps):    $(cast call "$VAULT" 'state()(uint128,uint64,uint16,bool)' --rpc-url "$RPC" | sed -n 3p)"
