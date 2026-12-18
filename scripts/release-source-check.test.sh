#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic positive & negative tests for scripts/release-source-check.py.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

# Clean HEAD passes.
python3 -I -B "$root/scripts/release-source-check.py" HEAD >/dev/null

# Synthetic repo with build.rs fails.
repo="$fixture_dir/repo"
fixture_repo "$repo" "0.1.2"
fixture_commit "$repo" "clean"
python3 -I -B "$repo/scripts/release-source-check.py" HEAD --repo "$repo" >/dev/null

printf 'fn main() {}\n' >"$repo/crates/termprims/build.rs"
fixture_commit "$repo" "add build.rs"
expect_fail_with 'build script' python3 -I -B "$repo/scripts/release-source-check.py" HEAD --repo "$repo"

echo '[ok] release-source-check'
