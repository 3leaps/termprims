#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Hermetic tests for scripts/doctor.sh and scripts/doctor.py.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
python="$(command -v python3)"
mkdir -p "$scratch/py" "$scratch/stubs"
ln -s "$python" "$scratch/py/python3"
config="$root/.goneat/tools.yaml"
patterns="$root/config/doctor-versions.txt"

tools_stubbed='git gh jq gpg minisign decernor cargo node npm uv goneat yamlfmt yamllint actionlint shfmt checkmake'
good() {
	case "$1" in
	git) echo 'git version 2.54.0 (Apple Git-157)' ;;
	gh) echo 'gh version 2.104.0 (2026-10-01)' ;;
	jq) echo 'jq-1.7.1' ;;
	gpg) echo 'gpg (GnuPG) 2.2.0' ;;
	minisign) echo 'minisign 0.12' ;;
	decernor) echo 'decernor 0.1.9' ;;
	cargo) echo 'cargo 1.88.0 (deadbeef 2025-06-26)' ;;
	node) echo 'v22.23.4' ;;
	npm) echo '11.19.0' ;;
	uv) echo 'uv 0.8.22 (ade2bdbd2 2025-09-23)' ;;
	goneat) echo 'goneat v0.6.12' ;;
	yamlfmt) echo 'yamlfmt 0.21.0 (Homebrew)' ;;
	yamllint) echo 'yamllint 1.38.0' ;;
	actionlint) echo '1.7.12' ;;
	shfmt) echo 'v3.15.0' ;;
	checkmake) echo 'checkmake v0.3.2' ;;
	esac
}
old() {
	case "$1" in
	git) echo 'git version 2.37.9' ;;
	gh) echo 'gh version 2.80.0 (2025-10-01)' ;;
	jq) echo 'jq-1.6' ;;
	gpg) echo 'gpg (GnuPG) 2.1.23' ;;
	minisign) echo 'minisign 0.10' ;;
	decernor) echo 'decernor 0.1.7' ;;
	cargo) echo 'cargo 1.87.0 (deadbeef 2025-05-01)' ;;
	node) echo 'v18.20.0' ;;
	npm) echo '9.9.4' ;;
	uv) echo 'uv 0.4.30' ;;
	goneat) echo 'goneat v0.6.10' ;;
	yamlfmt) echo 'yamlfmt 0.19.0' ;;
	yamllint) echo 'yamllint 1.34.0' ;;
	actionlint) echo '1.6.27' ;;
	shfmt) echo 'v3.9.0' ;;
	checkmake) echo 'checkmake v0.2.1' ;;
	esac
}
stub() {
	printf '#!/bin/sh\necho "%s"\nexit %s\n' "$2" "${3:-0}" >"$scratch/stubs/$1"
	chmod +x "$scratch/stubs/$1"
}
reset_stubs() {
	rm -f "$scratch/stubs/"*
	local tool
	for tool in $tools_stubbed; do stub "$tool" "$(good "$tool")"; done
}
doctor() {
	local scope="$1"
	(cd "$root" && env -i PATH="$scratch/stubs:$scratch/py" HOME="$scratch" \
		python3 -I -B "$root/scripts/doctor.py" "$config" "$patterns" "$scope") >"$scratch/out" 2>&1
}
passes() {
	doctor "$1" || {
		echo "error: refused scope $1" >&2
		cat "$scratch/out" >&2
		exit 1
	}
	grep -q "^\[ok\] doctor ($1)" "$scratch/out"
}
refused() {
	local scope="$1" reason="$2"
	if doctor "$scope"; then
		echo "error: accepted, expected: $reason" >&2
		cat "$scratch/out" >&2
		exit 1
	fi
	grep -Eq -- "$reason" "$scratch/out" || {
		echo "error: refused for another reason than '$reason'" >&2
		cat "$scratch/out" >&2
		exit 1
	}
	if grep -q '^\[ok\] doctor' "$scratch/out"; then
		echo 'error: printed [ok] summary after failure' >&2
		exit 1
	fi
}

reset_stubs
passes release
passes dev
passes dx

for tool in git gh jq gpg minisign decernor cargo node npm uv; do
	reset_stubs
	stub "$tool" "$(old "$tool")"
	refused release "$tool .* is below the recommended minimum"
done

for tool in gpg minisign decernor; do
	reset_stubs
	rm -f "$scratch/stubs/$tool"
	refused dev "$tool is missing"
done

# TERMPRIMS_DECERNOR_BIN resolves decernor even when absent from PATH.
reset_stubs
mv "$scratch/stubs/decernor" "$scratch/ext-decernor"
(cd "$root" && env -i PATH="$scratch/stubs:$scratch/py" HOME="$scratch" \
	TERMPRIMS_DECERNOR_BIN="$scratch/ext-decernor" \
	python3 -I -B "$root/scripts/doctor.py" "$config" "$patterns" dev) >"$scratch/out" 2>&1
grep -q '^\[ok\] decernor 0.1.9' "$scratch/out"

for tool in goneat yamlfmt yamllint actionlint shfmt checkmake; do
	reset_stubs
	stub "$tool" "$(old "$tool")"
	refused dx "$tool .* is below the recommended minimum"
done

reset_stubs
stub jq 'jq (development build)'
refused dev 'jq: cannot read a version'

reset_stubs
stub gpg 'gpg (GnuPG) 2.5.22' 3
refused release 'gpg: cannot read a version'

reset_stubs
rm -f "$scratch/stubs/minisign"
refused release 'minisign is missing'

if "$root/scripts/doctor.sh" bogus >"$scratch/out" 2>&1; then
	echo 'error: accepted unknown scope' >&2
	exit 1
fi
grep -q 'unknown scope bogus' "$scratch/out"
echo '[ok] doctor'
