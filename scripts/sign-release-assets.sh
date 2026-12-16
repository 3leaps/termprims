#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Sign both release checksum manifests with minisign and with OpenPGP, then
# verify signatures immediately in an isolated keyring.
# Usage: sign-release-assets.sh <tag> [dir]
#
# Environment variables (all required):
#   TERMPRIMS_MINISIGN_KEY  - Path to the minisign signing key file
#   TERMPRIMS_PGP_KEY_ID    - The committed signing subkey followed by !
#   TERMPRIMS_GPG_HOMEDIR   - GPG home outside the repository
set -euo pipefail

TAG=${1:?"usage: sign-release-assets.sh <tag> [dir]"}
DIR=${2:-dist/release}
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
# shellcheck source=scripts/release-common.sh
source "$root/scripts/release-common.sh"
export TERMPRIMS_RELEASE_TAG="$TAG"
require_published_anchor "$DIR"
"$root/scripts/validate-release-assets.sh" "$DIR" checksummed
"$root/scripts/verify-checksums.sh" "$DIR"
"$root/scripts/verify-staged-public.sh" "$DIR"

[[ -n "${TERMPRIMS_PGP_KEY_ID:-}" && -n "${TERMPRIMS_GPG_HOMEDIR:-}" ]] || {
	echo 'error: TERMPRIMS_PGP_KEY_ID and TERMPRIMS_GPG_HOMEDIR are required' >&2
	exit 1
}
"$root/scripts/release-post-tag-selector.sh" "$DIR"

if [[ ! -d "$DIR" ]]; then
	echo "error: directory $DIR does not exist" >&2
	exit 1
fi

if [[ -z "${TERMPRIMS_MINISIGN_KEY:-}" ]]; then
	echo "error: TERMPRIMS_MINISIGN_KEY environment variable not set" >&2
	exit 1
fi

if [[ ! -f "$TERMPRIMS_MINISIGN_KEY" ]]; then
	echo "error: configured minisign key is not a readable file" >&2
	exit 1
fi

(
	cd "$DIR"
	for manifest in SHA256SUMS SHA512SUMS; do
		for signature in "$manifest.minisig" "$manifest.asc"; do
			if [[ -e "$signature" || -L "$signature" ]]; then
				echo "error: $signature already exists" >&2
				exit 1
			fi
		done
	done

	for manifest in SHA256SUMS SHA512SUMS; do
		[[ -f "$manifest" ]] || {
			echo "error: $manifest not found in $DIR (run make release-checksums first)" >&2
			exit 1
		}
	done

	echo "Signing release $TAG..."
	for manifest in SHA256SUMS SHA512SUMS; do
		echo "Signing $manifest with minisign..."
		minisign -S -s "$TERMPRIMS_MINISIGN_KEY" \
			-m "$manifest" \
			-t "termprims $TAG - $(date -u +%Y-%m-%dT%H:%M:%SZ)" \
			-x "${manifest}.minisig"
		echo "[ok] Created ${manifest}.minisig"
	done

	for manifest in SHA256SUMS SHA512SUMS; do
		echo "Signing $manifest with PGP..."
		gpg --homedir "$TERMPRIMS_GPG_HOMEDIR" \
			--armor \
			--detach-sign \
			--local-user "$TERMPRIMS_PGP_KEY_ID" \
			--output "${manifest}.asc" \
			"$manifest"
		echo "[ok] Created ${manifest}.asc"
	done
)

"$root/scripts/verify-signatures.sh" "$DIR"
echo "[ok] Signing complete and verified"
