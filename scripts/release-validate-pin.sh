#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Validate committed public signing pins and anchors from git blobs at
# TERMPRIMS_ANCHOR_COMMIT (default HEAD), without opening any operator keyring.
# Requires TERMPRIMS_DECERNOR_BIN (absolute path to decernor >= 0.1.8).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"

stop() {
	echo "STOP: $1" >&2
	exit 1
}

: "${TERMPRIMS_DECERNOR_BIN:?set TERMPRIMS_DECERNOR_BIN to the absolute path of decernor}"
[[ "$TERMPRIMS_DECERNOR_BIN" == /* && -f "$TERMPRIMS_DECERNOR_BIN" && -x "$TERMPRIMS_DECERNOR_BIN" ]] ||
	stop "TERMPRIMS_DECERNOR_BIN must be an executable absolute path: $TERMPRIMS_DECERNOR_BIN"

commit="$(git rev-parse --verify "${TERMPRIMS_ANCHOR_COMMIT:-HEAD}^{commit}")"
scratch="$(mktemp -d)"
trap 'gpgconf --homedir "$scratch/gpg" --kill all >/dev/null 2>&1 || true; rm -rf "$scratch"' EXIT
mkdir -m 700 "$scratch/gpg"

blob() {
	local path="$1" out="$2"
	[[ "$(git ls-tree "$commit" -- "$path" | awk '{print $1}')" == 100644 ]] ||
		stop "$path must be a committed regular file at $commit"
	git cat-file blob "$commit:$path" >"$out"
	[[ -s "$out" ]] || stop "$path is empty"
}

blob docs/security/release-signing-keys.asc "$scratch/keys.asc"
blob docs/security/termprims-minisign.pub "$scratch/minisign.pub"
blob config/release/signing-subkey.txt "$scratch/subkey.txt"
blob keys/expected-fingerprints.txt "$scratch/anchors.txt"
blob keys/expected-fingerprints.ndjson "$scratch/anchors.ndjson"

if grep -q -e 'PRIVATE KEY BLOCK' -e 'secret key' "$scratch/keys.asc" "$scratch/minisign.pub"; then
	stop 'private material in a public pin'
fi

python3 -I - "$scratch/minisign.pub" <<'PY' || stop 'minisign pin is not exactly one public key'
import base64
import binascii
import sys
lines = open(sys.argv[1], 'rb').read().split(b'\n')
if lines[-1] == b'':
    lines.pop()
if len(lines) != 2 or not lines[0].startswith(b'untrusted comment: '):
    raise SystemExit(1)
try:
    blob = base64.b64decode(lines[1], validate=True)
except (binascii.Error, ValueError):
    raise SystemExit(1)
if len(blob) != 42 or blob[:2] != b'Ed':
    raise SystemExit(1)
PY

records="$("$TERMPRIMS_DECERNOR_BIN" fingerprint "$scratch/minisign.pub" --class public --kind minisign --fail-on-empty \
	--format ndjson --path-mode none 2>/dev/null)" || stop 'minisign pin is not exactly one public key'
[[ "$(grep -c '"fingerprint_scheme":"minisign-public-blob-sha256-v1"' <<<"$records")" == 1 ]] ||
	stop 'minisign pin is not exactly one public key'

subkey="$(tr -d '\r\n' <"$scratch/subkey.txt")"
[[ "$subkey" =~ ^[0-9A-F]{40}$ ]] || stop 'signing-subkey.txt must be one uppercase 40-hex fingerprint'

shown="$(gpg --homedir "$scratch/gpg" --batch --with-colons --show-keys "$scratch/keys.asc" 2>/dev/null)" ||
	stop 'OpenPGP pin is not a readable public export'
[[ "$(awk -F: '$1=="sec" || $1=="ssb" {n++} END {print n+0}' <<<"$shown")" == 0 ]] ||
	stop 'private material in the OpenPGP pin'

layout="$(awk -F: '$1=="pub" || $1=="sub" {kind=$1; cap=$12; want=1; next}
	want && $1=="fpr" {print kind, $10, cap; want=0}' <<<"$shown")"
[[ "$(awk '{print $1}' <<<"$layout" | paste -sd, -)" == pub,sub ]] ||
	stop 'OpenPGP pin must hold exactly one primary and one subkey'
read -r _ pin_subkey pin_cap < <(sed -n 2p <<<"$layout")
[[ "$pin_subkey" == "$subkey" && "$pin_cap" == *[sS]* ]] ||
	stop 'OpenPGP pin subkey differs from config/release/signing-subkey.txt or cannot sign'

"$root/scripts/validate-release-anchors.sh" "$scratch/anchors.txt" "$scratch/anchors.ndjson" \
	"$scratch/keys.asc" "$scratch/minisign.pub" >/dev/null

echo "[ok] public pins validated at $commit"
