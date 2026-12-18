#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic release-tooling controls: throwaway keys, local fixtures, and mocked
# remote state only, no operator keyring and no credentials.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
export PYTHONDONTWRITEBYTECODE=1

for name in $(compgen -e); do
	case "$name" in
	TERMPRIMS_DECERNOR_BIN | TERMPRIMS_LIMENSAFE_BIN) ;;
	TERMPRIMS_* | LIMENSAFE_*) unset "$name" ;;
	esac
done
cd "$root"

tmp_parent="${TMPDIR:-/tmp}"
run_tmp="$(cd "$(mktemp -d "${tmp_parent%/}/termprims-tooling.XXXXXX")" && pwd -P)"
trap 'rm -rf "$run_tmp" || true' EXIT
export TMPDIR="$run_tmp"

suites=()
while IFS= read -r -d '' file; do suites+=("$file"); done < <(find "$root/scripts" -maxdepth 1 -name '*.test.sh' -print0 | LC_ALL=C sort -z)
found="$(for file in ${suites[@]+"${suites[@]}"}; do basename "$file" .test.sh; done | LC_ALL=C sort)"
[[ "$found" == "$(cat "$root/config/release/tooling-suites.txt")" ]] || {
	echo 'error: release tooling suites differ from config/release/tooling-suites.txt' >&2
	diff <(cat "$root/config/release/tooling-suites.txt") <(printf '%s\n' "$found") >&2 || true
	exit 1
}
for suite in ${suites[@]+"${suites[@]}"}; do
	echo "== $(basename "$suite" .test.sh)"
	status=0
	"$suite" || status=$?
	[[ "$status" -eq 0 ]] || {
		echo "error: release tooling suite $(basename "$suite" .test.sh) failed (exit $status)" >&2
		exit 1
	}
done
stray="$(find "$root/scripts" -name __pycache__ -o -name '*.pyc')"
[[ -z "$stray" ]] || {
	echo "error: Python bytecode written into the source tree: $stray" >&2
	exit 1
}
echo '[ok] release tooling controls passed'
