#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Tests for scripts/release-gh.sh host/repo override refusals.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

mkdir -p "$fixture_dir/bin"
cat >"$fixture_dir/bin/gh" <<'EOF'
#!/bin/sh
printf 'GH_HOST=%s ARGS=%s\n' "${GH_HOST:-}" "$*"
EOF
chmod +x "$fixture_dir/bin/gh"

out="$(PATH="$fixture_dir/bin:$PATH" bash -c 'source "$1/scripts/release-gh.sh" && release_gh api repos/3leaps/termprims' _ "$root")"
[[ "$out" == "GH_HOST=github.com ARGS=api repos/3leaps/termprims --hostname github.com" ]]

for var in GH_HOST GH_REPO GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN; do
	expect_fail_with "$var is set" \
		env PATH="$fixture_dir/bin:$PATH" "$var=evil.example" \
		bash -c 'source "$1/scripts/release-gh.sh" && release_gh api repos/3leaps/termprims' _ "$root"
done
echo '[ok] release-gh'
