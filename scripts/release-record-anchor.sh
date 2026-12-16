#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Record the independently approved original tag identity without overwriting.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
# shellcheck source=scripts/release-common.sh
source "$root/scripts/release-common.sh"
file="${TERMPRIMS_RELEASE_ANCHOR_FILE:?approved external anchor destination required}"
[[ "$file" == /* && ! -e "$file" && ! -L "$file" ]] || {
	echo 'error: absent absolute ceremony anchor destination required' >&2
	exit 1
}
release_assert_outside_repo 'ceremony anchor' "$file" "$root"
[[ "${TERMPRIMS_EXPECTED_TAG_OBJECT:-}" =~ ^[0-9a-f]{40}$ && "${TERMPRIMS_EXPECTED_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] || {
	echo 'error: original approved tag object and commit required' >&2
	exit 1
}
scratch="$(mktemp)"
trap 'rm -f "$scratch"' EXIT
TERMPRIMS_ANCHOR_OUT="$scratch" "$root/scripts/release-verify-published-tag.sh"
set -C
cat "$scratch" >"$file"
echo '[ok] original approved ceremony anchor recorded; retain it across operations'
