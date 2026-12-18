#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify both required signatures on both checksum manifests.
# Usage: verify-signatures.sh [dir]
set -euo pipefail

DIR=${1:-dist/release}

if [[ ! -d "$DIR" ]]; then
	echo "error: directory $DIR does not exist" >&2
	exit 1
fi

for manifest in SHA256SUMS SHA512SUMS; do
	[[ -s "$DIR/$manifest" && -s "$DIR/$manifest.minisig" && ! -L "$DIR/$manifest" && ! -L "$DIR/$manifest.minisig" ]] || {
		echo 'error: required signature or manifest missing' >&2
		exit 1
	}
done
cd "$DIR"

ERRORS=0

if [[ -f "termprims-minisign.pub" && ! -L "termprims-minisign.pub" ]]; then
	for manifest in SHA256SUMS SHA512SUMS; do
		if [[ -f "$manifest" && -f "${manifest}.minisig" ]]; then
			if minisign -Vm "$manifest" -p termprims-minisign.pub >/dev/null 2>&1; then
				echo "[ok] $manifest minisign signature valid"
			else
				echo "[!!] $manifest minisign signature INVALID" >&2
				ERRORS=$((ERRORS + 1))
			fi
		else
			echo "[!!] Missing signature: ${manifest}.minisig" >&2
			ERRORS=$((ERRORS + 1))
		fi
	done
else
	echo "[!!] termprims-minisign.pub not found" >&2
	ERRORS=$((ERRORS + 1))
fi

if [[ -f "termprims-release-signing-key.asc" && ! -L "termprims-release-signing-key.asc" && -f expected-fingerprints.txt && ! -L expected-fingerprints.txt ]]; then
	GNUPGHOME="$(mktemp -d)"
	export GNUPGHOME
	trap 'gpgconf --homedir "$GNUPGHOME" --kill all >/dev/null 2>&1 || true; rm -rf "$GNUPGHOME"' EXIT
	gpg --batch --quiet --import termprims-release-signing-key.asc 2>/dev/null
	primary="$(awk '$1=="gpg" {print $2}' expected-fingerprints.txt)"
	listing="$(gpg --batch --with-colons --with-subkey-fingerprint --list-keys 2>/dev/null)"
	subkey="$(awk -F: '$1=="sub" && $12 ~ /s/ {s=1; next} s && $1=="fpr" {print $10; s=0}' <<<"$listing")"
	if [[ ! "$primary" =~ ^[0-9A-F]{40}$ || ! "$subkey" =~ ^[0-9A-F]{40}$ || "$(wc -l <<<"$subkey" | tr -d ' ')" != 1 ]]; then
		echo "[!!] staged public export does not hold exactly one signing subkey of the anchored primary" >&2
		ERRORS=$((ERRORS + 1))
	else
		for manifest in SHA256SUMS SHA512SUMS; do
			if [[ ! -f "${manifest}.asc" || -L "${manifest}.asc" ]]; then
				echo "[!!] Missing signature: ${manifest}.asc" >&2
				ERRORS=$((ERRORS + 1))
				continue
			fi
			if gpg --batch --status-fd 1 --verify "${manifest}.asc" "$manifest" 2>/dev/null |
				awk -v primary="$primary" -v subkey="$subkey" '
					$1=="[GNUPG:]" && $2=="VALIDSIG" {valid++; signer=$3; signer_primary=$NF}
					$1=="[GNUPG:]" && $2=="GOODSIG" {good++}
					$1=="[GNUPG:]" && $2 ~ /^(EXPKEYSIG|EXPSIG|REVKEYSIG|KEYREVOKED|BADSIG|ERRSIG)$/ {bad++}
					END {exit !(valid == 1 && good == 1 && !bad && signer == subkey && signer_primary == primary)}'; then
				echo "[ok] $manifest PGP signature valid (signing subkey $subkey)"
			else
				echo "[!!] $manifest PGP signature INVALID or not by the committed signing subkey" >&2
				ERRORS=$((ERRORS + 1))
			fi
		done
	fi
else
	echo "[!!] termprims-release-signing-key.asc and expected-fingerprints.txt are required" >&2
	ERRORS=$((ERRORS + 1))
fi

if [[ $ERRORS -eq 0 ]]; then
	echo "[ok] All signatures verified"
	exit 0
else
	echo "[!!] $ERRORS signature verification errors" >&2
	exit 1
fi
