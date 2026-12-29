#!/bin/bash
set -euo pipefail
# Encrypt an Elastic license JSON for storage in git (AES-256-CBC + PBKDF2, 600000 iterations).
# Usage: ./airgap/encrypt-license.sh <license.json> [out.enc] [password]
#   out.enc   default: license/license.enc
#   password  default: $LICENSE_PASS or default_PASSWORD_8675309
# Interactive prompt mode: ./airgap/encrypt-license.sh --prompt <license.json> <out.enc>
# Decrypt manually:
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in license/license.enc -pass pass:"${LICENSE_PASS:-default_PASSWORD_8675309}"

DEFAULT_PASS="default_PASSWORD_8675309"

if [[ "${1:-}" == "--prompt" ]]; then
  IN="${2:?usage: $0 --prompt <license.json> <out.enc>}"
  OUT="${3:?usage: $0 --prompt <license.json> <out.enc>}"
  [[ -f "$IN" ]] || { echo "Input not found: $IN" >&2; exit 1; }
  read -r -s -p "Encryption password: " PASS1; echo
  read -r -s -p "Confirm password: " PASS2; echo
  [[ "$PASS1" == "$PASS2" ]] || { echo "Passwords do not match" >&2; exit 1; }
  [[ -n "$PASS1" ]] || { echo "Password cannot be empty" >&2; exit 1; }
  PASS="$PASS1"
else
  IN="${1:-}"
  OUT="${2:-license/license.enc}"
  PASS="${3:-${LICENSE_PASS:-$DEFAULT_PASS}}"
  if [[ -z "$IN" || ! -f "$IN" ]]; then
    echo "Usage: $0 <license.json> [out.enc] [password]   (or --prompt <in> <out>)" >&2
    exit 1
  fi
  [[ -n "$PASS" ]] || { echo "Password cannot be empty" >&2; exit 1; }
fi

mkdir -p "$(dirname "$OUT")"
tmp_out="${OUT}.tmp.$$"
trap 'rm -f "$tmp_out"' EXIT
openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -in "$IN" -out "$tmp_out" -pass "pass:${PASS}"
mv -f "$tmp_out" "$OUT"
trap - EXIT
chmod 600 "$OUT"
echo "Wrote encrypted license: $OUT"
echo "Decrypt with: openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in '$OUT' -pass pass:\"\${LICENSE_PASS:-$DEFAULT_PASS}\""
