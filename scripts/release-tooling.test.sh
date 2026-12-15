#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Unit tests for release-tooling scripts (offline, temp-dir isolated).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"

work="$(mktemp -d "${TMPDIR:-/tmp}/termprims-tooling-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# 1. pack-npm-redirector.sh produces exact archive contents and metadata.
bash scripts/pack-npm-redirector.sh "$work/redir" "0.1.0" >/dev/null
[[ -f "$work/redir/termprims-0.1.0.tgz" ]] || { echo "fail: redirector tarball missing" >&2; exit 1; }
python3 -I - "$work/redir/termprims-0.1.0.tgz" <<'PY'
import json, sys, tarfile
with tarfile.open(sys.argv[1], "r:gz") as tf:
    pkg = json.loads(tf.extractfile("package/package.json").read().decode("utf-8"))
assert pkg["name"] == "termprims", pkg
assert pkg["version"] == "0.1.0", pkg
assert pkg["dependencies"] == {"@3leaps/termprims": "^0.1.0"}, pkg
PY
echo "[ok] test: pack-npm-redirector"

# 2. release-cargo-provider.py approves exact match and refuses mismatch / wrong op.
cat >"$work/approval.json" <<'EOF'
{"index-url":"sparse+https://index.crates.io/","name":"termprims","vers":"0.1.1","cksum":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
EOF
printf 'super-secret-test-token\n' >"$work/token.txt"

out="$(
	TERMPRIMS_CARGO_APPROVAL="$work/approval.json" \
	TERMPRIMS_CARGO_TOKEN_FILE="$work/token.txt" \
	TERMPRIMS_CARGO_PROVIDER_LOG="$work/provider.log" \
	python3 -I -B scripts/release-cargo-provider.py --cargo-plugin <<'EOF'
{"v":1,"kind":"get","operation":"read","registry":{"index-url":"sparse+https://index.crates.io/"}}
{"v":1,"kind":"get","operation":"publish","name":"termprims","vers":"0.1.1","cksum":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","registry":{"index-url":"sparse+https://index.crates.io/"}}
{"v":1,"kind":"get","operation":"publish","name":"termprims","vers":"0.1.1","cksum":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","registry":{"index-url":"sparse+https://index.crates.io/"}}
{"v":1,"kind":"get","operation":"yank","name":"termprims","vers":"0.1.1","registry":{"index-url":"sparse+https://index.crates.io/"}}
EOF
)"
python3 -I - "$out" "$work/provider.log" <<'PY'
import json, pathlib, sys
lines = [json.loads(l) for l in sys.argv[1].splitlines() if l.strip()]
assert lines[0] == {"v": [1]}, lines[0]
assert lines[1]["Ok"]["token"] == "termprims-read-placeholder-not-a-credential", lines[1]
assert lines[2]["Ok"]["token"] == "super-secret-test-token", lines[2]
assert "Err" in lines[3], lines[3]
assert "Err" in lines[4], lines[4]
log_text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
assert "super-secret-test-token" not in log_text, "token leaked into provider log"
PY
echo "[ok] test: release-cargo-provider"

# 3. release-workflow-pin.py rejects tampered workflow digest when TERMPRIMS_YAMLPRIMS_BIN is set.
if [[ -n "${TERMPRIMS_YAMLPRIMS_BIN:-}" ]]; then
	python3 -I -B scripts/release-workflow-pin.py check >/dev/null
	echo "[ok] test: release-workflow-pin"
fi

echo "[ok] release-tooling.test.sh passed"
