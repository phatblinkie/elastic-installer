#!/bin/bash
set -euo pipefail
# Encrypt an Elastic license JSON for safe storage in git.
# Usage: ./airgap/encrypt-license.sh /path/to/license.json license/license.enc
# Decrypt (manual): openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in license/license.enc -out license.json

IN="${1:?usage: $0 <license.json> <out.enc>}"
OUT="${2:?usage: $0 <license.json> <out.enc>}"
[[ -f "$IN" ]] || { echo "Input not found: $IN" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"

read -r -s -p "Encryption password: " PASS1; echo
read -r -s -p "Confirm password: " PASS2; echo
[[ "$PASS1" == "$PASS2" ]] || { echo "Passwords do not match" >&2; exit 1; }
[[ -n "$PASS1" ]] || { echo "Password cannot be empty" >&2; exit 1; }

openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -in "$IN" -out "$OUT" -pass "pass:${PASS1}"
chmod 600 "$OUT"
echo "Wrote encrypted license: $OUT"
echo "Decrypt with: openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in '$OUT' -out license.json"
