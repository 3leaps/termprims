#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify the release tag (TERMPRIMS_RELEASE_TAG) against the public pin
# committed in the tagged commit, in an isolated keyring.
#
# Usage: verify-pinned-tag.sh [--published] [--staged-prefix PREFIX]
#   --published  the tagged commit need not be HEAD (post-release checks)
#
# Requires TERMPRIMS_RELEASE_TAG and TERMPRIMS_DECERNOR_BIN (resolved via
# release-decernor.sh if RELEASE_DECERNOR_BIN is not already exported).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
# shellcheck source=scripts/release-tag-common.sh
source "$root/scripts/release-tag-common.sh"
# shellcheck source=scripts/release-decernor.sh
source "$root/scripts/release-decernor.sh"

die() {
	echo "error: $*" >&2
	exit 1
}

published=0
staged_prefix=
while [[ $# -gt 0 ]]; do
	case "$1" in
	--published) published=1 ;;
	--staged-prefix)
		[[ $# -ge 2 ]] || die 'usage: verify-pinned-tag.sh [--published] [--staged-prefix PREFIX]'
		staged_prefix="$2"
		shift
		;;
	*) die 'usage: verify-pinned-tag.sh [--published] [--staged-prefix PREFIX]' ;;
	esac
	shift
done

resolve_release_decernor || die 'resolve the checker before verifying tags'
export RELEASE_DECERNOR_BIN

[[ "${TERMPRIMS_RELEASE_TAG:-}" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
	die 'TERMPRIMS_RELEASE_TAG must be a canonical vX.Y.Z tag'

[[ "$staged_prefix" == "" || "$staged_prefix" =~ ^refs/termprims-verify/[0-9]+\.[0-9]+/tags/$ ]] ||
	die 'invalid --staged-prefix'
ref_prefix="${staged_prefix:-refs/tags/}"

canonical="$(git rev-parse --verify --quiet "$ref_prefix$TERMPRIMS_RELEASE_TAG")" || die "$TERMPRIMS_RELEASE_TAG is absent"
[[ "$(git cat-file -t "$canonical")" == tag ]] || die "$TERMPRIMS_RELEASE_TAG must be an annotated tag"
target="$(git rev-parse "${canonical}^{commit}")"
[[ "$published" == 1 || "$target" == "$(git rev-parse HEAD)" ]] ||
	die 'the release tag must point at HEAD'
[[ "$TERMPRIMS_RELEASE_TAG" == "v$(git cat-file blob "$target:VERSION" 2>/dev/null | tr -d ' \t\r\n')" ]] ||
	die 'TERMPRIMS_RELEASE_TAG does not match VERSION in the tagged commit'

python3 -I -B "$root/scripts/release-workflow-pin.py" verify-commit "$target" >/dev/null || exit 1

keyring="$(mktemp -d)"
trap 'gpgconf --homedir "$keyring/home" --kill all >/dev/null 2>&1 || true; rm -rf "$keyring"' EXIT
chmod 700 "$keyring"

committed() {
	local path="$1" out="$2" mode
	mode="$(git ls-tree "$target" -- "$path" | awk '{print $1}')"
	[[ "$mode" == 100644 ]] || die "committed $path is required in the tagged commit"
	git cat-file blob "$target:$path" >"$out"
	[[ -s "$out" ]] || die "committed $path is empty"
}

committed docs/security/release-signing-keys.asc "$keyring/keys.asc"
committed docs/security/termprims-minisign.pub "$keyring/minisign.pub"
committed keys/expected-fingerprints.txt "$keyring/anchors.txt"
committed keys/expected-fingerprints.ndjson "$keyring/anchors.ndjson"
committed config/release/tagger-identity.txt "$keyring/tagger-identity.txt"
committed config/release/signing-subkey.txt "$keyring/signing-subkey.txt"

"$root/scripts/validate-release-anchors.sh" "$keyring/anchors.txt" "$keyring/anchors.ndjson" \
	"$keyring/keys.asc" "$keyring/minisign.pub" >/dev/null || die 'committed pin and anchors disagree'

primary="$(awk '$1=="gpg" {print $2}' "$keyring/anchors.txt")"
permitted="$(tr -d '\r\n' <"$keyring/signing-subkey.txt")"
[[ "$primary" =~ ^[0-9A-F]{40}$ && "$permitted" =~ ^[0-9A-F]{40}$ && "$permitted" != "$primary" ]] ||
	die 'committed primary or signing subkey is malformed'

mkdir -m 700 "$keyring/home"
GNUPGHOME="$keyring/home" gpg --batch --quiet --import "$keyring/keys.asc" || die 'pin import failed'
[[ "$(GNUPGHOME="$keyring/home" gpg --batch --with-colons --list-keys | awk -F: '$1=="pub" {n++} END {print n+0}')" == 1 ]] ||
	die 'the pin must hold exactly one primary key'

count=0
tag_load_set --tagged
[[ "${#tag_names[@]}" -eq 1 ]] || die 'a release is exactly one signed tag'
for tag in ${tag_names[@]+"${tag_names[@]}"}; do
	object="$(git rev-parse --verify --quiet "$ref_prefix$tag")" || die "$tag is absent"
	[[ "$(git cat-file -t "$object")" == tag ]] || die "$tag must be an annotated tag"
	[[ "$(git cat-file tag "$object" | sed -n 's/^tag //p' | head -1)" == "$tag" ]] ||
		die "$tag object names a different tag"
	[[ "$(git rev-parse "${object}^{commit}")" == "$target" ]] ||
		die "$tag does not point at the release commit $target"
	tagger="$(git cat-file tag "$object" | sed -n 's/^tagger \(.*\) [0-9][0-9]* [+-][0-9][0-9][0-9][0-9]$/\1/p' | head -1)"
	[[ "$tagger" == "$(tr -d '\r\n' <"$keyring/tagger-identity.txt")" ]] ||
		die "$tag tagger differs from the committed identity"

	GNUPGHOME="$keyring/home" git -c gpg.format=openpgp -c gpg.program=gpg -c gpg.openpgp.program=gpg \
		verify-tag --raw "$object" >"$keyring/status" 2>&1 || {
			awk '$1=="[GNUPG:]" {print "signature status:", $2}' "$keyring/status" >&2
			die "$tag signature is invalid under the pin"
		}
	awk -v primary="$primary" -v permitted="$permitted" '
		$1=="[GNUPG:]" && $2=="VALIDSIG" {valid++; subkey=$3; signer_primary=$NF}
		$1=="[GNUPG:]" && $2=="GOODSIG" {good++}
		$1=="[GNUPG:]" && $2 ~ /^(EXPKEYSIG|EXPSIG|REVKEYSIG|KEYREVOKED|BADSIG|ERRSIG)$/ {bad++}
		END {if (bad || good != 1 || valid != 1 || signer_primary != primary || subkey != permitted) exit 1}
	' "$keyring/status" || die "$tag is not signed by the committed signing subkey, or the key is expired or revoked"
	count=$((count + 1))
done
[[ "$count" -eq 1 && "${#tag_names[@]}" -eq 1 ]] || die 'a release is exactly one signed tag'

echo "[ok] $count signed tag(s) verified at $target against the pin committed in that commit"
