#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic tests for release asset inventory, checksums, npm redirector, and README sync.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

# 1. Root README.md and crates/termprims/README.md stay byte-identical.
cmp -s "$root/README.md" "$root/crates/termprims/README.md" || {
	echo 'error: crates/termprims/README.md differs from root README.md' >&2
	exit 1
}

# 2. pack-npm-redirector.sh produces exact archive metadata.
bash "$root/scripts/pack-npm-redirector.sh" "$fixture_dir/redir" "0.1.2" >/dev/null
python3 -I - "$fixture_dir/redir/termprims-0.1.2.tgz" <<'PY'
import json, sys, tarfile
with tarfile.open(sys.argv[1], "r:gz") as tf:
    pkg = json.loads(tf.extractfile("package/package.json").read().decode("utf-8"))
assert pkg["name"] == "termprims", pkg
assert pkg["version"] == "0.1.2", pkg
assert pkg["dependencies"] == {"@3leaps/termprims": "^0.1.2"}, pkg
PY

# 3. Exact signable inventory, checksum generation, and tamper rejection.
stage="$fixture_dir/stage"
mkdir -p "$stage"
tag="v0.1.2"
ver="0.1.2"
for name in LICENSE-APACHE LICENSE-MIT NOTICE "sbom-${ver}.cdx.json" "termprims-${ver}-src.tar.gz" "3leaps-termprims-${ver}.tgz" \
	"release-notes-${tag}.md" expected-fingerprints.txt expected-fingerprints.ndjson; do
	printf 'synthetic-%s\n' "$name" >"$stage/$name"
done
cp "$root/docs/security/termprims-minisign.pub" "$stage/termprims-minisign.pub"
cp "$root/docs/security/release-signing-keys.asc" "$stage/termprims-release-signing-key.asc"

TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/validate-release-assets.sh" "$stage" signable >/dev/null
TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/generate-checksums.sh" "$stage" "$tag" >/dev/null
TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/validate-release-assets.sh" "$stage" checksummed >/dev/null

# Refuses overwrite on re-run.
expect_fail_with 'inventory mismatch|already exists' \
	env TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/generate-checksums.sh" "$stage" "$tag"

# Extra asset fails exact inventory.
printf 'extra\n' >"$stage/unlisted.txt"
expect_fail_with 'inventory mismatch' \
	env TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/validate-release-assets.sh" "$stage" checksummed
rm -f "$stage/unlisted.txt"

# Tampered asset fails verify-checksums.sh.
printf 'tampered\n' >>"$stage/NOTICE"
expect_fail_with 'checksum mismatch' \
	env TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-checksums.sh" "$stage"

echo '[ok] release-assets'
