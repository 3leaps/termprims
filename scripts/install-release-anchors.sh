#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Install a reviewed public anchor pair atomically under an exclusive directory
# lock. Existing anchors are never overwritten, and rollback removes only files
# created by this invocation.
# Usage: install-release-anchors.sh <staging-dir> <dest-dir> [verify command...]
set -euo pipefail
staging="${1:?staging directory required}"
dest="${2:?destination required}"
shift 2
names=(expected-fingerprints.txt expected-fingerprints.ndjson)
for name in ${names[@]+"${names[@]}"}; do
	[[ -s "$staging/$name" && ! -L "$staging/$name" ]] || {
		echo 'error: incomplete anchor pair' >&2
		exit 1
	}
done
[[ ! -L "$dest" && (! -e "$dest" || -d "$dest") ]] || {
	echo 'error: unsafe anchor directory' >&2
	exit 1
}
mkdir -p "$dest"

lock_dir="$dest/.install-anchors.lock"
lock_owned=0
created_temps=()
installed_finals=()

cleanup_lock() {
	if [[ "$lock_owned" -eq 1 ]]; then
		rmdir "$lock_dir" 2>/dev/null || true
		lock_owned=0
	fi
}

rollback() {
	trap - EXIT INT TERM HUP
	local p
	for p in ${created_temps[@]+"${created_temps[@]}"}; do
		rm -f "$p"
	done
	for p in ${installed_finals[@]+"${installed_finals[@]}"}; do
		rm -f "$p"
	done
	cleanup_lock
}

if ! mkdir "$lock_dir" 2>/dev/null; then
	echo "error: anchor installation already in progress ($lock_dir exists)" >&2
	exit 1
fi
lock_owned=1
trap rollback EXIT
trap 'rollback; exit 130' INT
trap 'rollback; exit 143' TERM
trap 'rollback; exit 129' HUP

for name in ${names[@]+"${names[@]}"}; do
	[[ ! -e "$dest/$name" && ! -L "$dest/$name" ]] || {
		echo "error: $dest/$name exists; anchors are never overwritten" >&2
		exit 1
	}
done

for name in ${names[@]+"${names[@]}"}; do
	tmp="$dest/.tmp.$$.$name"
	(set -C && cat "$staging/$name" >"$tmp")
	created_temps+=("$tmp")
done

for name in ${names[@]+"${names[@]}"}; do
	tmp="$dest/.tmp.$$.$name"
	if ! ln "$tmp" "$dest/$name" 2>/dev/null; then
		echo "error: $dest/$name appeared during installation" >&2
		exit 1
	fi
	installed_finals+=("$dest/$name")
	rm -f "$tmp"
done
created_temps=()

if [[ "$#" -gt 0 ]]; then
	"$@"
fi

trap - EXIT INT TERM HUP
cleanup_lock
