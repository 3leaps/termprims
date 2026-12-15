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

# 4. release-verify-registries.py requires staged .crate and checks DSSE SLSA bindings.
python3 -I -B - "$work" <<'PY'
import base64
import importlib.util
import json
import pathlib
import subprocess
import sys

work = pathlib.Path(sys.argv[1])
empty_stage = work / "empty-stage"
empty_stage.mkdir()

res = subprocess.run(
    ["python3", "-I", "-B", "scripts/release-verify-registries.py", str(empty_stage), "0.1.0", "crates"],
    capture_output=True,
    text=True,
)
assert res.returncode != 0 and "staged crate archive not found" in res.stderr, res.stderr

spec = importlib.util.spec_from_file_location("rvr", "scripts/release-verify-registries.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

sha512_hex = "a" * 128
commit = "b" * 40
stmt = {
    "_type": "https://in-toto.io/Statement/v1",
    "predicateType": "https://slsa.dev/provenance/v1",
    "subject": [{"name": "pkg:npm/%403leaps/termprims@0.1.0", "digest": {"sha512": sha512_hex}}],
    "predicate": {
        "buildDefinition": {
            "externalParameters": {
                "workflow": {
                    "repository": "https://github.com/3leaps/termprims",
                    "path": ".github/workflows/registry-publish.yml",
                }
            },
            "resolvedDependencies": [{
                "uri": "git+https://github.com/3leaps/termprims@refs/tags/v0.1.0",
                "digest": {"gitCommit": commit},
            }],
        }
    },
}
good_doc = {
    "attestations": [{
        "predicateType": "https://slsa.dev/provenance/v1",
        "bundle": {
            "dsseEnvelope": {
                "payloadType": "application/vnd.in-toto+json",
                "payload": base64.b64encode(json.dumps(stmt).encode()).decode(),
                "signatures": [{"sig": "dummy"}],
            }
        },
    }]
}
mod.verify_slsa_statement(good_doc, "0.1.0", sha512_hex, commit)

# Predicate-only object without DSSE payload, empty sig, or noncanonical dependency URIs must fail.
def make_doc(uri: str, sig: str = "dummy") -> dict:
    s = json.loads(json.dumps(stmt))
    s["predicate"]["buildDefinition"]["resolvedDependencies"][0]["uri"] = uri
    return {
        "attestations": [{
            "predicateType": "https://slsa.dev/provenance/v1",
            "bundle": {"dsseEnvelope": {
                "payloadType": "application/vnd.in-toto+json",
                "payload": base64.b64encode(json.dumps(s).encode()).decode(),
                "signatures": [{"sig": sig}],
            }},
        }]
    }

mod.verify_slsa_statement(make_doc("git+https://github.com/3leaps/termprims.git@refs/tags/v0.1.0"), "0.1.0", sha512_hex, commit)

for bad_doc in (
    {"attestations": [{"predicateType": "https://slsa.dev/provenance/v1"}]},
    make_doc("git+https://github.com/3leaps/termprims@refs/tags/v0.1.0", sig=""),
    make_doc("git+https://github.com/3leaps/termprims.git-other@refs/tags/v0.1.0"),
    make_doc("git+https://github.com/3leaps/termprims.github@refs/tags/v0.1.0"),
    make_doc("git+https://github.com/3leaps/termprims-other@refs/tags/v0.1.0"),
):
    try:
        mod.verify_slsa_statement(bad_doc, "0.1.0", sha512_hex, commit)
    except SystemExit:
        pass
    else:
        raise AssertionError(f"invalid attestation should have been rejected: {bad_doc}")
PY
echo "[ok] test: release-verify-registries"

# 5. Root README.md and crates/termprims/README.md must remain byte-identical.
cmp -s README.md crates/termprims/README.md || {
	echo "fail: crates/termprims/README.md differs from root README.md" >&2
	exit 1
}
echo "[ok] test: crate-readme-sync"

# 6. release-stage-published.sh targetCommitish rule: accepts branch name (e.g. "main")
# and matching 40-hex SHA, rejects mismatched 40-hex SHA or draft release.
python3 -I -B - <<'PY'
import re
import subprocess

script = open("scripts/release-stage-published.sh", encoding="utf-8").read()
assert 'release_target="$(jq -r \'.targetCommitish // empty\' "$state")"' in script
assert '[[ "$release_target" =~ ^[0-9a-f]{40}$ && "$release_target" != "$commit" ]]' in script

# Exercise the exact bash predicate against branch-valued, matching-SHA, mismatched-SHA, and draft states.
snippet = r'''
set -euo pipefail
tag="v0.1.0"
commit="8d226de018a209f242cf8d5712987a11d1c8e7cd"
check_state() {
  local state="$1"
  local release_target
  release_target="$(jq -r '.targetCommitish // empty' <<<"$state")"
  if [[ "$(jq -r .tagName <<<"$state")" != "$tag" || "$(jq -r .isDraft <<<"$state")" != "false" ]]; then
    return 1
  fi
  if [[ "$release_target" =~ ^[0-9a-f]{40}$ && "$release_target" != "$commit" ]]; then
    return 1
  fi
  return 0
}
check_state '{"tagName":"v0.1.0","targetCommitish":"main","isDraft":false}'
check_state '{"tagName":"v0.1.0","targetCommitish":"8d226de018a209f242cf8d5712987a11d1c8e7cd","isDraft":false}'
! check_state '{"tagName":"v0.1.0","targetCommitish":"0000000000000000000000000000000000000000","isDraft":false}'
! check_state '{"tagName":"v0.1.0","targetCommitish":"main","isDraft":true}'
'''
subprocess.run(["bash", "-c", snippet], check=True)
PY
echo "[ok] test: stage-published-target-commitish"

echo "[ok] release-tooling.test.sh passed"
