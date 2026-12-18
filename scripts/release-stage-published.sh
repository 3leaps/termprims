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
# shellcheck source=scripts/release-common.sh
source "$root/scripts/release-common.sh"
# shellcheck source=scripts/release-decernor.sh
source "$root/scripts/release-decernor.sh"

export TERMPRIMS_RELEASE_TAG="${1:-${TERMPRIMS_RELEASE_TAG:-}}"
out_dir="${2:-dist/published}"
tag="$(release_tag)"
version="${tag#v}"
[[ ! -e "$out_dir" && ! -L "$out_dir" ]] || die "$out_dir already exists; clean explicitly first"

resolve_release_decernor || die 'the checker is required to stage a published release'
export RELEASE_DECERNOR_BIN

TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-pinned-tag.sh" --published
commit="$(git rev-parse "refs/tags/${tag}^{commit}")"
object="$(git rev-parse "refs/tags/${tag}")"

[[ "$(release_gh repo view "$TERMPRIMS_REPOSITORY" --json nameWithOwner --jq .nameWithOwner)" == "$TERMPRIMS_REPOSITORY" ]] ||
	die 'GitHub repository identity mismatch'

scratch="$(mktemp -d "${TMPDIR:-/tmp}/termprims-published.XXXXXX")"
trap 'gpgconf --homedir "$scratch/gpg" --kill all >/dev/null 2>&1 || true; rm -rf "$scratch"' EXIT

state="$scratch/state.json"
release_gh release view "$tag" --repo "$TERMPRIMS_REPOSITORY" --json tagName,targetCommitish,isDraft,assets >"$state"

release_target="$(jq -r '.targetCommitish // empty' "$state")"
if [[ "$(jq -r .tagName "$state")" != "$tag" ||
	"$(jq -r .isDraft "$state")" != "false" ]]; then
	die 'GitHub release must be published (non-draft) for the verified tag'
fi
if [[ "$release_target" =~ ^[0-9a-f]{40}$ && "$release_target" != "$commit" ]]; then
	die "GitHub release targetCommitish ($release_target) differs from verified tag commit ($commit)"
fi

stage="$scratch/stage"
mkdir -p "$stage"
release_gh release download "$tag" --repo "$TERMPRIMS_REPOSITORY" --pattern '*' --dir "$stage"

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

"$root/scripts/verify-public-keys.sh" "$stage"
"$root/scripts/verify-signatures.sh" "$stage"

python3 -I - "$stage" "$version" <<'PY'
import hashlib
import json
import pathlib
import re
import sys
import tarfile

stage = pathlib.Path(sys.argv[1])
version = sys.argv[2]
exempt = {
    "SHA256SUMS",
    "SHA256SUMS.asc",
    "SHA256SUMS.minisig",
    "SHA512SUMS",
    "SHA512SUMS.asc",
    "SHA512SUMS.minisig",
}

def read_manifest(path: pathlib.Path, width: int) -> dict[str, str]:
    entries: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        digest, sep, name = line.partition("  ")
        if not sep or not re.fullmatch(f"[0-9a-f]{{{width}}}", digest):
            sys.exit(f"error: malformed entry in {path.name}: {line!r}")
        if (
            "/" in name
            or "\\" in name
            or name in ("", ".", "..", "-")
            or name.startswith("-")
            or name in entries
        ):
            sys.exit(f"error: invalid or duplicate asset name in {path.name}: {name!r}")
        entries[name] = digest
    return entries

actual_files: set[str] = set()
for entry in stage.iterdir():
    if entry.is_symlink() or not entry.is_file():
        sys.exit(f"error: unexpected non-regular entry in staged release: {entry.name}")
    if entry.name not in exempt:
        if entry.name == "-" or entry.name.startswith("-"):
            sys.exit(f"error: invalid asset filename in staged release: {entry.name!r}")
        actual_files.add(entry.name)

sha256_map = read_manifest(stage / "SHA256SUMS", 64)
sha512_map = read_manifest(stage / "SHA512SUMS", 128)
sha256_names = set(sha256_map)
sha512_names = set(sha512_map)

if sha256_names != sha512_names:
    sys.exit("error: SHA256SUMS and SHA512SUMS inventory mismatch")
if sha256_names != actual_files:
    sys.exit("error: staged release files do not match signed manifests")
required_npm = f"3leaps-termprims-{version}.tgz"
if required_npm not in sha256_names:
    sys.exit(f"error: required npm tarball {required_npm} missing from signed manifests")

for name in sorted(actual_files):
    asset = stage / name
    raw = asset.read_bytes()
    if hashlib.sha256(raw).hexdigest() != sha256_map[name]:
        sys.exit(f"error: SHA256SUMS digest mismatch for {name}")
    if hashlib.sha512(raw).hexdigest() != sha512_map[name]:
        sys.exit(f"error: SHA512SUMS digest mismatch for {name}")

tgz = stage / required_npm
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
