#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Download the published (non-draft) GitHub release for TERMPRIMS_RELEASE_TAG
# into a clean directory, verify that the tag and release point at the same
# commit, verify committed public keys/anchors/release-notes match the tagged
# commit, verify both minisign and OpenPGP subkey signatures on SHA256SUMS and
# SHA512SUMS, verify every asset checksum, and verify the embedded metadata of
# the @3leaps/termprims npm tarball before moving the directory into place.
#
# Usage: scripts/release-stage-published.sh <tag> <out-dir>
set -euo pipefail

die() {
	echo "error: $*" >&2
	exit 1
}

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"

tag="${1:-${TERMPRIMS_RELEASE_TAG:-}}"
out_dir="${2:-dist/published}"
repo="${TERMPRIMS_REPOSITORY:-3leaps/termprims}"
[[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die 'canonical release tag vX.Y.Z required'
version="${tag#v}"
[[ ! -e "$out_dir" && ! -L "$out_dir" ]] || die "$out_dir already exists; clean explicitly first"

TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-pinned-tag.sh" --published
commit="$(git rev-parse "refs/tags/${tag}^{commit}")"
object="$(git rev-parse "refs/tags/${tag}")"

[[ "$(gh repo view "$repo" --json nameWithOwner --jq .nameWithOwner)" == "$repo" ]] ||
	die 'GitHub repository identity mismatch'

scratch="$(mktemp -d "${TMPDIR:-/tmp}/termprims-published.XXXXXX")"
trap 'gpgconf --homedir "$scratch/gpg" --kill all >/dev/null 2>&1 || true; rm -rf "$scratch"' EXIT

state="$scratch/state.json"
gh release view "$tag" --repo "$repo" --json tagName,targetCommitish,isDraft,assets >"$state"

if [[ "$(jq -r .tagName "$state")" != "$tag" ||
	"$(jq -r .targetCommitish "$state")" != "$commit" ||
	"$(jq -r .isDraft "$state")" != "false" ]]; then
	die 'GitHub release must be published (non-draft) at the verified tagged commit'
fi

stage="$scratch/stage"
mkdir -p "$stage"
gh release download "$tag" --repo "$repo" --pattern '*' --dir "$stage"

compare_blob() {
	local path="$1" file="$2" mode
	mode="$(git ls-tree "$commit" -- "$path" | awk '{print $1}')"
	[[ "$mode" == 100644 || "$mode" == 100755 ]] || die "committed public file missing: $path"
	git cat-file blob "$commit:$path" >"$scratch/blob"
	if [[ ! -s "$scratch/blob" || ! -f "$file" || -L "$file" ]] || ! cmp -s "$scratch/blob" "$file"; then
		die "published release public material differs from verified commit ($path)"
	fi
}

compare_blob keys/expected-fingerprints.txt "$stage/expected-fingerprints.txt"
compare_blob keys/expected-fingerprints.ndjson "$stage/expected-fingerprints.ndjson"
compare_blob docs/security/release-signing-keys.asc "$stage/termprims-release-signing-key.asc"
compare_blob docs/security/termprims-minisign.pub "$stage/termprims-minisign.pub"
compare_blob "docs/releases/$tag.md" "$stage/release-notes-$tag.md"

"$root/scripts/validate-release-anchors.sh" \
	"$stage/expected-fingerprints.txt" \
	"$stage/expected-fingerprints.ndjson" \
	"$stage/termprims-release-signing-key.asc" \
	"$stage/termprims-minisign.pub" >/dev/null

# Verify minisign and OpenPGP signatures on SHA256SUMS and SHA512SUMS.
primary="$(awk '$1=="gpg" {print $2}' "$stage/expected-fingerprints.txt")"
permitted="$(git cat-file blob "$commit:config/release/signing-subkey.txt" | tr -d '\r\n')"
mkdir -m 700 "$scratch/gpg"
GNUPGHOME="$scratch/gpg" gpg --batch --quiet --import "$stage/termprims-release-signing-key.asc"

for manifest in SHA256SUMS SHA512SUMS; do
	[[ -f "$stage/$manifest" && -f "$stage/$manifest.minisig" && -f "$stage/$manifest.asc" ]] ||
		die "missing signed manifest or signature for $manifest"
	minisign -V -q -p "$stage/termprims-minisign.pub" -m "$stage/$manifest" -x "$stage/$manifest.minisig" ||
		die "minisign verification failed for $manifest"
	GNUPGHOME="$scratch/gpg" gpg --batch --status-fd 1 --verify "$stage/$manifest.asc" "$stage/$manifest" >"$scratch/gpg.status" 2>&1 ||
		die "OpenPGP verification failed for $manifest"
	awk -v primary="$primary" -v permitted="$permitted" '
		$1=="[GNUPG:]" && $2=="VALIDSIG" {valid++; subkey=$3; signer_primary=$NF}
		$1=="[GNUPG:]" && $2=="GOODSIG" {good++}
		$1=="[GNUPG:]" && $2 ~ /^(EXPKEYSIG|EXPSIG|REVKEYSIG|KEYREVOKED|BADSIG|ERRSIG)$/ {bad++}
		END {if (bad || good != 1 || valid != 1 || signer_primary != primary || subkey != permitted) exit 1}
	' "$scratch/gpg.status" || die "$manifest OpenPGP signature not from committed signing subkey"
done

(cd "$stage" && sha256sum --check SHA256SUMS && sha512sum --check SHA512SUMS)

python3 -I - "$stage" "$version" <<'PY'
import json
import pathlib
import sys
import tarfile

stage = pathlib.Path(sys.argv[1])
version = sys.argv[2]
tgz = stage / f"3leaps-termprims-{version}.tgz"
if not tgz.is_file() or tgz.is_symlink():
    sys.exit(f"error: missing {tgz.name} in staged release")
with tarfile.open(tgz, "r:gz") as tf:
    member = tf.extractfile("package/package.json")
    if member is None:
        sys.exit(f"error: {tgz.name} missing package/package.json")
    pkg = json.loads(member.read().decode("utf-8"))
repo_url = (pkg.get("repository") or {}).get("url")
if (
    pkg.get("name") != "@3leaps/termprims"
    or pkg.get("version") != version
    or repo_url != "git+https://github.com/3leaps/termprims.git"
):
    sys.exit(f"error: {tgz.name} package.json mismatch: {pkg}")
PY

printf 'tag=%s\nobject=%s\ncommit=%s\n' "$tag" "$object" "$commit" >"$stage.anchor"
mkdir -p "$(dirname "$out_dir")"
mv "$stage" "$out_dir"
mv "$stage.anchor" "$out_dir.anchor"
echo "[ok] verified published release $tag staged in $out_dir"
