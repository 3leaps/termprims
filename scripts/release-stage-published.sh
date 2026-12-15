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

# GitHub defines targetCommitish as tag-creation input (often "main" on a
# published release); commit identity comes from the verified annotated tag.
# If targetCommitish is a 40-hex SHA, still require it to match the tag commit.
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

# Enforce complete 1-to-1 manifest coverage and directly hash every validated
# regular file in Python against both SHA256SUMS and SHA512SUMS (avoids GNU
# sha256sum stdin interpretation of "-" and works identically on macOS/Linux).
python3 -I - "$stage" "$version" <<'PY'
import hashlib
import pathlib
import re
import sys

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
    sys.exit(
        f"error: SHA256SUMS and SHA512SUMS inventory mismatch: "
        f"only_256={sorted(sha256_names - sha512_names)}, only_512={sorted(sha512_names - sha256_names)}"
    )
if sha256_names != actual_files:
    sys.exit(
        f"error: staged release files do not match signed manifests: "
        f"unlisted={sorted(actual_files - sha256_names)}, missing={sorted(sha256_names - actual_files)}"
    )
required_npm = f"3leaps-termprims-{version}.tgz"
if required_npm not in sha256_names:
    sys.exit(f"error: required npm tarball {required_npm} missing from signed manifests")

for name in sorted(actual_files):
    asset = stage / name
    if asset.is_symlink() or not asset.is_file():
        sys.exit(f"error: non-regular staged asset: {name}")
    raw = asset.read_bytes()
    if hashlib.sha256(raw).hexdigest() != sha256_map[name]:
        sys.exit(f"error: SHA256SUMS digest mismatch for {name}")
    if hashlib.sha512(raw).hexdigest() != sha512_map[name]:
        sys.exit(f"error: SHA512SUMS digest mismatch for {name}")
PY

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
