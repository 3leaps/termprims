#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify that the committed release trust anchors are well-formed, match the
# committed public signing keys via decernor, and that the repository contains
# no risky private key material.
#
# Requires TERMPRIMS_DECERNOR_BIN to be set to an absolute path to decernor >= 0.1.8.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
txt="${1:-$root/keys/expected-fingerprints.txt}"
ndjson="${2:-$root/keys/expected-fingerprints.ndjson}"
asc="${3:-$root/docs/security/release-signing-keys.asc}"
pub="${4:-$root/docs/security/termprims-minisign.pub}"

: "${TERMPRIMS_DECERNOR_BIN:?set TERMPRIMS_DECERNOR_BIN to the absolute path of decernor}"
[[ "$TERMPRIMS_DECERNOR_BIN" == /* && -f "$TERMPRIMS_DECERNOR_BIN" && -x "$TERMPRIMS_DECERNOR_BIN" ]] || {
	echo "error: TERMPRIMS_DECERNOR_BIN must be an executable absolute path: $TERMPRIMS_DECERNOR_BIN" >&2
	exit 1
}

for file in "$txt" "$ndjson" "$asc" "$pub"; do
	[[ -s "$file" && ! -L "$file" ]] || {
		echo "error: anchor validation input missing, empty, or a symlink: $file" >&2
		exit 1
	}
done

if grep -q -e 'PRIVATE KEY BLOCK' -e 'secret key' "$asc" "$pub"; then
	echo 'error: private material in a public export' >&2
	exit 1
fi

python3 -I - "$txt" "$ndjson" <<'PY'
import json
import pathlib
import re
import sys

txt, ndjson = (pathlib.Path(p) for p in sys.argv[1:])
lines = txt.read_text(encoding="utf-8").splitlines()
raw = ndjson.read_text(encoding="utf-8").splitlines()
if len(lines) != 2 or len(raw) != 2 or any(not line for line in raw):
    raise SystemExit("error: anchors must be exactly two lines and two records")
g, m = (json.loads(line) for line in raw)
if g.get("fingerprint_scheme") != "openpgp-fingerprint-v1" or g.get("key_role") != "primary":
    raise SystemExit("error: first record must be the primary OpenPGP fingerprint")
if m.get("fingerprint_scheme") != "minisign-public-blob-sha256-v1":
    raise SystemExit("error: second record must be the minisign public-blob fingerprint")
if not re.fullmatch("[0-9A-F]{40}", g.get("fingerprint", "")) or not re.fullmatch("[0-9a-f]{64}", m.get("fingerprint", "")):
    raise SystemExit("error: malformed fingerprint")
if lines != ["gpg " + g["fingerprint"], "minisign " + m["fingerprint"]]:
    raise SystemExit("error: anchor text and records differ")
PY

verify_out="$(mktemp)"
trap 'rm -f "$verify_out"' EXIT
"$TERMPRIMS_DECERNOR_BIN" fingerprint verify --anchors "$txt" --anchors-ndjson "$ndjson" \
	--gpg "$asc" --minisign "$pub" >"$verify_out" || {
	cat "$verify_out" >&2
	echo 'error: decernor does not verify the public exports against the anchors' >&2
	exit 1
}

"$TERMPRIMS_DECERNOR_BIN" scan "$root" >/dev/null || {
	echo 'error: decernor scan detected risky key material in repository' >&2
	exit 1
}

echo '[ok] anchors-check (public exports verified against committed anchors + decernor scan clean)'
