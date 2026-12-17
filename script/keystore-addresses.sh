#!/usr/bin/env bash
# Opens each keystore of one network once, with its password, and writes the address each file holds to
# addresses.txt in the same folder (a Foundry keystore file does not record its own address). Where addresses.txt
# already names a role, the two must agree, or nothing is written. Nothing is sent to any chain, and no key is shown.
#   ./script/keystore-addresses.sh bsc-mainnet|bsc-testnet
# It asks for each keystore's password in turn: "CRISP Instant - BSC <network> - <role>" in the password manager.
set -euo pipefail
case "${1:-}" in bsc-mainnet | bsc-testnet) ;; *) echo "usage: ./script/keystore-addresses.sh bsc-mainnet|bsc-testnet"; exit 1 ;; esac
DIR="$HOME/.foundry/keystores/crisp-instant-$1"
[ -d "$DIR" ] || { echo "no keystore folder at $DIR"; exit 1; }
lower() { tr '[:upper:]' '[:lower:]'; }
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT
for file in "$DIR"/*.json; do
  role=$(basename "$file" .json)
  echo "== $role ($file)"
  address=$(cast wallet address --keystore "$file") || { echo "could not open $role: nothing written"; exit 1; }
  recorded=""
  [ -f "$DIR/addresses.txt" ] && recorded=$(sed -n "s/^$role  *\(0x[0-9a-fA-F]\{40\}\)$/\1/p" "$DIR/addresses.txt" | tail -1)
  if [ -n "$recorded" ] && [ "$(echo "$recorded" | lower)" != "$(echo "$address" | lower)" ]; then
    echo "$role holds $address, but addresses.txt says $recorded: nothing written"; exit 1
  fi
  echo "$role $address" >> "$OUT"
  echo "   $address"
done
# Roles recorded without a keystore here (none expected) are kept.
if [ -f "$DIR/addresses.txt" ]; then
  while read -r role address; do [ -n "$role" ] && ! grep -q "^$role " "$OUT" && echo "$role $address" >> "$OUT"; done < "$DIR/addresses.txt"
fi
install -m 600 "$OUT" "$DIR/addresses.txt"
echo
echo "$DIR/addresses.txt:"
cat "$DIR/addresses.txt"
