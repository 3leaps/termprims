#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Tests for surface-scan hygiene helpers and release-stage-published.sh targetCommitish rule.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

# 1. Verify release-stage-published.sh targetCommitish rule (accepts branch or matching SHA, rejects mismatched SHA or draft).
python3 -I -B - "$root/scripts/release-stage-published.sh" <<'PY'
import subprocess
import sys

script = open(sys.argv[1], encoding="utf-8").read()
assert 'release_target="$(jq -r \'.targetCommitish // empty\' "$state")"' in script
assert '[[ "$release_target" =~ ^[0-9a-f]{40}$ && "$release_target" != "$commit" ]]' in script
assert 'release_gh release view' in script

snippet = r'''
set -euo pipefail
tag="v0.1.2"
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
check_state '{"tagName":"v0.1.2","targetCommitish":"main","isDraft":false}'
check_state '{"tagName":"v0.1.2","targetCommitish":"8d226de018a209f242cf8d5712987a11d1c8e7cd","isDraft":false}'
! check_state '{"tagName":"v0.1.2","targetCommitish":"0000000000000000000000000000000000000000","isDraft":false}'
! check_state '{"tagName":"v0.1.2","targetCommitish":"main","isDraft":true}'
'''
subprocess.run(["bash", "-c", snippet], check=True)
PY

echo '[ok] surface-scan'
