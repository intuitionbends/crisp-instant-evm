#!/usr/bin/env bash
# Makes a vault's allocator key: a Foundry keystore at ~/.foundry/keystores/crisp-instant-<network>/allocator.json,
# beside that network's other keys. It asks for a new password once (no confirmation): keep it in the password
# manager as "CRISP Instant - BSC mainnet - allocator" (or testnet). Prints the address and adds it to addresses.txt in
# the same folder. Nothing is sent to any chain.
#   ./script/new-allocator.sh bsc-mainnet|bsc-testnet
set -euo pipefail
case "${1:-}" in bsc-mainnet | bsc-testnet) ;; *) echo "usage: ./script/new-allocator.sh bsc-mainnet|bsc-testnet"; exit 1 ;; esac
DIR="$HOME/.foundry/keystores/crisp-instant-$1"
[ -d "$DIR" ] || { echo "no keystore folder at $DIR"; exit 1; }
[ -e "$DIR/allocator.json" ] && { echo "$DIR/allocator.json already exists: nothing made"; exit 1; }
TMP=$(mktemp -d "$DIR/new.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
OUT=$(cast wallet new "$TMP")
ADDRESS=$(printf '%s\n' "$OUT" | sed -n 's/^Address: *\(0x[0-9a-fA-F]\{40\}\)$/\1/p')
FILES=("$TMP"/*)
[ -n "$ADDRESS" ] && [ "${#FILES[@]}" = 1 ] && [ -f "${FILES[0]}" ] || { echo "cast did not make one keystore"; exit 1; }
mv "${FILES[0]}" "$DIR/allocator.json"
chmod 600 "$DIR/allocator.json"
echo "allocator $ADDRESS" >> "$DIR/addresses.txt"
chmod 600 "$DIR/addresses.txt"
echo "Keystore: $DIR/allocator.json"
echo "Allocator address: $ADDRESS"
