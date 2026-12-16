#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify that exported keys contain only public material (no secrets).
# Usage: verify-public-keys.sh [dir]
set -euo pipefail

DIR=${1:-dist/release}

if [[ ! -d "$DIR" ]]; then
	echo "error: directory $DIR does not exist" >&2
	exit 1
fi

cd "$DIR"
ERRORS=0

if [[ -f "termprims-minisign.pub" && ! -L "termprims-minisign.pub" ]]; then
	if grep -qi "secret" "termprims-minisign.pub"; then
		echo "[!!] DANGER: termprims-minisign.pub may contain secret key material!" >&2
		ERRORS=$((ERRORS + 1))
	elif grep -q "^untrusted comment:" "termprims-minisign.pub"; then
		echo "[ok] termprims-minisign.pub appears to be a valid public key"
	else
		echo "[!!] termprims-minisign.pub has unexpected format" >&2
		ERRORS=$((ERRORS + 1))
	fi
else
	echo "[!!] termprims-minisign.pub not found" >&2
	ERRORS=$((ERRORS + 1))
fi

if [[ -f "termprims-release-signing-key.asc" && ! -L "termprims-release-signing-key.asc" ]]; then
	if grep -q "PRIVATE KEY BLOCK" "termprims-release-signing-key.asc"; then
		echo "[!!] DANGER: termprims-release-signing-key.asc contains PRIVATE KEY!" >&2
		ERRORS=$((ERRORS + 1))
	elif grep -q "PUBLIC KEY BLOCK" "termprims-release-signing-key.asc"; then
		echo "[ok] termprims-release-signing-key.asc is a public key"
		GNUPGHOME="$(mktemp -d)"
		export GNUPGHOME
		trap 'gpgconf --homedir "$GNUPGHOME" --kill all >/dev/null 2>&1 || true; rm -rf "$GNUPGHOME"' EXIT
		if ! gpg --batch --quiet --import termprims-release-signing-key.asc 2>/dev/null; then
			echo "[!!] termprims-release-signing-key.asc does not import" >&2
			ERRORS=$((ERRORS + 1))
		fi
	else
		echo "[!!] termprims-release-signing-key.asc has unexpected format" >&2
		ERRORS=$((ERRORS + 1))
	fi
else
	echo "[!!] termprims-release-signing-key.asc not found" >&2
	ERRORS=$((ERRORS + 1))
fi

if [[ $ERRORS -eq 0 ]]; then
	echo "[ok] Public key verification passed"
	exit 0
else
	echo "[!!] CRITICAL: $ERRORS public key check(s) failed!" >&2
	exit 1
fi
