#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Maintainer promotion of a verified, exact draft release (PDR-0010 §2-§3).
#
# Required environment:
#   TERMPRIMS_RELEASE_TAG          canonical vX.Y.Z
#   TERMPRIMS_RELEASE_ANCHOR_FILE  external ceremony anchor record
#   TERMPRIMS_RELEASE_LATEST       explicit "true" or "false"
#   TERMPRIMS_RELEASE_PRERELEASE   explicit "true" or "false" (both true refused)
#
# Optional environment:
#   TERMPRIMS_RELEASE_VERIFICATION_RECORD  external pre-pub record JSON path
#                                          (defaults to "${TERMPRIMS_RELEASE_ANCHOR_FILE}.verify.json")
#
# Outcomes reported on stdout/stderr:
#   REFUSED (STAGED_UNPUBLISHED)   - pre-publish check failed; release remains draft
#   PUBLICATION_FAILED             - promotion failed; release remains draft
#   PUBLISHED_VERIFICATION_FAILED  - release promoted, but post-publish checks
#                                    (immutable==true, asset bytes, or attestation) failed
#   PUBLISHED_VERIFIED             - promoted and independently verified
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
# shellcheck source=scripts/release-common.sh
source "$root/scripts/release-common.sh"

directory="${1:-dist/release}"
tag="$(release_tag)"

latest="${TERMPRIMS_RELEASE_LATEST:-}"
prerelease="${TERMPRIMS_RELEASE_PRERELEASE:-}"
if [[ "$latest" != "true" && "$latest" != "false" ]]; then
	echo "error: REFUSED (STAGED_UNPUBLISHED): TERMPRIMS_RELEASE_LATEST must be explicit 'true' or 'false'" >&2
	exit 1
fi
if [[ "$prerelease" != "true" && "$prerelease" != "false" ]]; then
	echo "error: REFUSED (STAGED_UNPUBLISHED): TERMPRIMS_RELEASE_PRERELEASE must be explicit 'true' or 'false'" >&2
	exit 1
fi
if [[ "$latest" == "true" && "$prerelease" == "true" ]]; then
	echo "error: REFUSED (STAGED_UNPUBLISHED): TERMPRIMS_RELEASE_LATEST and TERMPRIMS_RELEASE_PRERELEASE cannot both be true" >&2
	exit 1
fi

# Verify local gh CLI supports immutable-release verification and JSON output
# before promoting the draft to immutable (requires gh >= 2.81.0).
if ! verify_help="$(release_gh release verify --help 2>&1)" ||
	! grep -Fq -- '--format' <<<"$verify_help" ||
	! grep -Fq 'json' <<<"$verify_help"; then
	echo "error: REFUSED (STAGED_UNPUBLISHED): gh CLI lacks 'gh release verify --format json' support (upgrade to gh >= 2.81.0)" >&2
	exit 1
fi
if ! release_gh release verify-asset --help >/dev/null 2>&1; then
	echo "error: REFUSED (STAGED_UNPUBLISHED): gh CLI lacks 'gh release verify-asset' support (upgrade to gh >= 2.81.0)" >&2
	exit 1
fi

# 1. Pre-publication local & remote draft verification (PDR-0010 §2).
"$root/scripts/validate-release-assets.sh" "$directory" signed
"$root/scripts/verify-checksums.sh" "$directory"
"$root/scripts/verify-staged-public.sh" "$directory"
"$root/scripts/verify-signatures.sh" "$directory"
verify_remote_release_bytes "$directory"
require_published_anchor "$directory"

load_ceremony_anchor
tag_object="$TERMPRIMS_EXPECTED_TAG_OBJECT"
commit="$TERMPRIMS_EXPECTED_COMMIT"

record_path="${TERMPRIMS_RELEASE_VERIFICATION_RECORD:-${TERMPRIMS_RELEASE_ANCHOR_FILE}.verify.json}"
release_assert_outside_repo 'REFUSED (STAGED_UNPUBLISHED): verification record' "$record_path" "$root"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/termprims-publish.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

# Read back the remote draft metadata (id, draft, notes, tag, commit).
release_gh api "repos/$TERMPRIMS_REPOSITORY/releases?per_page=100" >"$scratch/releases.json"
draft_json="$(jq -c --arg tag "$tag" '[.[] | select(.tag_name == $tag and .draft == true)] | if length == 1 then .[0] else empty end' "$scratch/releases.json")"
if [[ -z "$draft_json" ]]; then
	echo "error: REFUSED (STAGED_UNPUBLISHED): expected exactly one draft release for $tag" >&2
	exit 1
fi
release_id="$(jq -r '.id' <<<"$draft_json")"
[[ "$release_id" =~ ^[1-9][0-9]*$ ]] || {
	echo "error: REFUSED (STAGED_UNPUBLISHED): invalid draft release id" >&2
	exit 1
}

# Verify remote draft notes match committed release notes and persist/compare
# the exclusive external pre-publication verification record (O_EXCL / O_NOFOLLOW).
assets_list=()
while IFS= read -r name; do assets_list+=("$name"); done < <(release_signed_assets | LC_ALL=C sort)

python3 -I - "$root" "$directory" "$record_path" "$tag" "$tag_object" "$commit" \
	"$release_id" "$latest" "$prerelease" "$draft_json" ${assets_list[@]+"${assets_list[@]}"} <<'PY'
import hashlib
import json
import os
import pathlib
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
directory = pathlib.Path(sys.argv[2])
record_path = pathlib.Path(sys.argv[3])
tag, tag_object, commit, release_id_s, latest_s, prerelease_s, draft_raw = sys.argv[4:11]
asset_names = sys.argv[11:]

if not record_path.is_absolute() or ".." in record_path.parts or record_path.is_symlink():
    sys.exit("error: REFUSED (STAGED_UNPUBLISHED): verification record must be an absolute non-symlink path")
parent_resolved = record_path.parent.resolve()
if parent_resolved == root or root in parent_resolved.parents:
    sys.exit("error: REFUSED (STAGED_UNPUBLISHED): verification record must live outside the repository")

draft = json.loads(draft_raw)
if draft.get("tag_name") != tag or draft.get("draft") is not True:
    sys.exit("error: REFUSED (STAGED_UNPUBLISHED): remote release is not a matching draft")

notes_bytes = (directory / f"release-notes-{tag}.md").read_bytes()
notes_sha256 = hashlib.sha256(notes_bytes).hexdigest()
remote_body = (draft.get("body") or "").replace("\r\n", "\n")
if hashlib.sha256(remote_body.encode("utf-8")).hexdigest() != notes_sha256 and hashlib.sha256((remote_body.rstrip("\n") + "\n").encode("utf-8")).hexdigest() != notes_sha256:
    sys.exit("error: REFUSED (STAGED_UNPUBLISHED): remote draft body differs from committed release notes")

assets = {}
for name in sorted(asset_names):
    p = directory / name
    if p.is_symlink() or not p.is_file():
        sys.exit(f"error: REFUSED (STAGED_UNPUBLISHED): unsafe asset {name}")
    raw = p.read_bytes()
    assets[name] = {"size": len(raw), "sha256": hashlib.sha256(raw).hexdigest()}

expected_record = {
    "schema_version": "1",
    "profile": "PDR-0010",
    "repository": "3leaps/termprims",
    "tag": tag,
    "tag_object": tag_object,
    "commit": commit,
    "release_id": int(release_id_s),
    "intent": {"latest": latest_s == "true", "prerelease": prerelease_s == "true"},
    "notes_sha256": notes_sha256,
    "assets": assets,
}

# Exclusive create or strict compare against existing record (never overwrite).
flags_create = os.O_CREAT | os.O_EXCL | os.O_WRONLY
if hasattr(os, "O_NOFOLLOW"):
    flags_create |= os.O_NOFOLLOW
try:
    fd = os.open(record_path, flags_create, 0o600)
except FileExistsError:
    flags_read = os.O_RDONLY | (os.O_NOFOLLOW if hasattr(os, "O_NOFOLLOW") else 0)
    try:
        rfd = os.open(record_path, flags_read)
    except OSError as exc:
        sys.exit(f"error: REFUSED (STAGED_UNPUBLISHED): cannot read existing verification record: {exc}")
    with os.fdopen(rfd, "rb") as fh:
        st = os.fstat(fh.fileno())
        if not stat.S_ISREG(st.st_mode):
            sys.exit("error: REFUSED (STAGED_UNPUBLISHED): verification record is not a regular file")
        existing = json.loads(fh.read().decode("utf-8"))
    if existing != expected_record:
        sys.exit("error: REFUSED (STAGED_UNPUBLISHED): staged release differs from pre-publication verification record")
else:
    with os.fdopen(fd, "wb") as fh:
        fh.write((json.dumps(expected_record, indent=2, sort_keys=True) + "\n").encode("utf-8"))
        fh.flush()
        os.fsync(fh.fileno())
PY

# 2. Promote the verified draft release.
edit_args=(--draft=false "--prerelease=$prerelease")
if [[ "$latest" == "true" ]]; then
	edit_args+=(--latest)
else
	edit_args+=(--latest=false)
fi
if ! release_gh release edit "$tag" --repo "$TERMPRIMS_REPOSITORY" "${edit_args[@]}"; then
	echo "error: PUBLICATION_FAILED: gh release edit failed for $tag" >&2
	exit 1
fi

# 3. Post-publication independent verification (PDR-0010 §3).
post_fail() {
	echo "error: PUBLISHED_VERIFICATION_FAILED: $*" >&2
	exit 1
}

require_published_anchor "$directory" || post_fail "remote tag no longer matches ceremony anchor"

# Tag-object and peeled-commit identity were just re-verified via
# require_published_anchor above; do not require GitHub's target_commitish
# field to equal the peeled SHA (GitHub returns branch names such as "main"
# for releases bound to an existing tag).
pub_json="$(release_gh api "repos/$TERMPRIMS_REPOSITORY/releases/tags/$tag" 2>/dev/null)" ||
	post_fail "could not read published release $tag"
jq -e --arg tag "$tag" --argjson id "$release_id" --argjson want_pre "$prerelease" '
	.id == $id and
	.tag_name == $tag and
	.draft == false and
	.immutable == true and
	.prerelease == $want_pre
' >/dev/null <<<"$pub_json" ||
	post_fail "published release $tag failed id/tag/draft/immutable/prerelease verification"

# Check releases/latest matches declared latest intent (fail closed on API errors;
# only authoritative HTTP 404 counts as "no latest release" when latest==false).
latest_err="$scratch/latest.err"
if latest_json="$(release_gh api "repos/$TERMPRIMS_REPOSITORY/releases/latest" 2>"$latest_err")"; then
	latest_tag="$(jq -r 'if (.tag_name | type) == "string" and (.tag_name | length) > 0 then .tag_name else empty end' <<<"$latest_json")"
	[[ -n "$latest_tag" ]] || post_fail "releases/latest response missing valid tag_name"
	if [[ "$latest" == "true" && "$latest_tag" != "$tag" ]]; then
		post_fail "releases/latest is '$latest_tag', expected '$tag'"
	elif [[ "$latest" == "false" && "$latest_tag" == "$tag" ]]; then
		post_fail "releases/latest unexpectedly points to '$tag' (TERMPRIMS_RELEASE_LATEST=false)"
	fi
elif [[ "$latest" == "false" ]] && grep -q 'HTTP 404' "$latest_err"; then
	: # Authoritative 404: no latest release exists, consistent with latest=false.
else
	post_fail "could not verify releases/latest status: $(head -n 1 "$latest_err" 2>/dev/null || echo 'unknown error')"
fi

# Re-download published assets and verify exact byte match against the pre-publication record.
pub_dir="$scratch/published"
mkdir -p "$pub_dir"
release_gh release download "$tag" --repo "$TERMPRIMS_REPOSITORY" --pattern '*' --dir "$pub_dir" ||
	post_fail "could not download published release assets for $tag"
assert_exact_directory_inventory "$pub_dir" release_signed_assets ||
	post_fail "published release asset inventory differs from signed release set"

python3 -I - "$record_path" "$pub_dir" "$pub_json" <<'PY' || post_fail "published assets or notes differ from pre-publication verification record"
import hashlib
import json
import pathlib
import sys

record = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
pub_dir = pathlib.Path(sys.argv[2])
pub = json.loads(sys.argv[3])

remote_body = (pub.get("body") or "").replace("\r\n", "\n")
want_notes = record["notes_sha256"]
if hashlib.sha256(remote_body.encode("utf-8")).hexdigest() != want_notes and hashlib.sha256((remote_body.rstrip("\n") + "\n").encode("utf-8")).hexdigest() != want_notes:
    sys.exit("published release notes differ from pre-publication record")

expected_assets = record["assets"]
actual_names = sorted(p.name for p in pub_dir.iterdir() if p.is_file() and not p.is_symlink())
if actual_names != sorted(expected_assets):
    sys.exit("published asset list differs from pre-publication record")
for name, meta in expected_assets.items():
    raw = (pub_dir / name).read_bytes()
    if len(raw) != meta["size"] or hashlib.sha256(raw).hexdigest() != meta["sha256"]:
        sys.exit(f"published asset {name} differs from pre-publication record")
PY

# Verify GitHub immutable release attestation (`gh release verify` + `gh release verify-asset`).
verify_out="$scratch/verify.json"
if ! release_gh release verify "$tag" --repo "github.com/$TERMPRIMS_REPOSITORY" --format json >"$verify_out" 2>"$scratch/verify.err"; then
	cat "$scratch/verify.err" >&2 || true
	post_fail "gh release verify failed for $tag"
fi
python3 -I - "$verify_out" "$tag" "$release_id" "$tag_object" <<'PY' || post_fail "GitHub release attestation statement mismatch"
import json
import pathlib
import sys

doc = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
tag, release_id_s, tag_object = sys.argv[2:5]
stmt = (doc.get("verificationResult") or {}).get("statement")
if not isinstance(stmt, dict):
    sys.exit("missing verificationResult.statement")
pred = stmt.get("predicate") or {}
if pred.get("repository") != "3leaps/termprims" or pred.get("tag") != tag:
    sys.exit("attestation predicate repository/tag mismatch")
if str(pred.get("databaseId", "")) != release_id_s:
    sys.exit("attestation predicate databaseId mismatch")
PY

for manifest in SHA256SUMS SHA512SUMS; do
	if ! release_gh release verify-asset "$tag" "$pub_dir/$manifest" --repo "github.com/$TERMPRIMS_REPOSITORY" >/dev/null 2>"$scratch/verify-asset.err"; then
		cat "$scratch/verify-asset.err" >&2 || true
		post_fail "gh release verify-asset failed for $manifest"
	fi
done

echo "[ok] PUBLISHED_VERIFIED: $tag (id=$release_id, immutable=true, assets=exact, attestation=verified)"
