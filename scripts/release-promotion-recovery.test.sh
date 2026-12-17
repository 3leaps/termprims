#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Strict PDR-0010 §2-§3 positive & negative controls for release-publish.sh:
#   - explicit latest/prerelease intent (both true refused)
#   - remote draft body / asset mismatch refused (STAGED_UNPUBLISHED)
#   - exclusive external pre-publication record (never overwritten; mismatch refused)
#   - post-publish immutable==false refused (PUBLISHED_VERIFICATION_FAILED)
#   - post-publish asset tamper refused (PUBLISHED_VERIFICATION_FAILED)
#   - post-publish gh release verify / verify-asset failure refused (PUBLISHED_VERIFICATION_FAILED)
#   - full happy path reports PUBLISHED_VERIFIED
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

decernor="$(fixture_decernor)"
repo="$fixture_dir/repo"
ver="0.1.2"
tag="v$ver"
fixture_repo "$repo" "$ver"

# Create synthetic OpenPGP + minisign keys (using throwaway passphrase-free minisign key).
read -r primary subkey < <(fixture_keys "$fixture_dir/gpg")
gpg --homedir "$fixture_dir/gpg" --batch --armor --export-options export-minimal --export "${subkey}!" \
	>"$repo/docs/security/release-signing-keys.asc"
printf '\n\n' | minisign -G -W -p "$repo/docs/security/termprims-minisign.pub" -s "$fixture_dir/ms.key" >/dev/null 2>&1
printf '%s\n' "$subkey" >"$repo/config/release/signing-subkey.txt"
fixture_commit "$repo" "add synthetic release keys"
TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-insert-anchors.sh" >/dev/null
fixture_commit "$repo" "add derived anchors"

# Create bare remote and push main, then sign tag.
remote="$fixture_dir/origin.git"
git init -q --bare "$remote"
git -C "$repo" remote set-url origin "https://github.com/3leaps/termprims.git"
git -C "$repo" config "url.$remote.insteadOf" "https://github.com/3leaps/termprims.git"
git -C "$repo" push -q origin main

msgdir="$fixture_dir/msgs/$tag"
fixture_messages "$msgdir" "$ver" "$tag"
identity="$(tr -d '\r\n' <"$repo/config/release/tagger-identity.txt")"
tname="${identity% <*}"
temail="${identity#*<}"
temail="${temail%>}"

TERMPRIMS_RELEASE_TAG="$tag" \
	TERMPRIMS_TAG_MESSAGE_DIR="$msgdir" \
	TERMPRIMS_TAGGER_NAME="$tname" \
	TERMPRIMS_TAGGER_EMAIL="$temail" \
	TERMPRIMS_PGP_KEY_ID="${subkey}!" \
	TERMPRIMS_GPG_HOMEDIR="$fixture_dir/gpg" \
	TERMPRIMS_GPG_SIGNING_FINGERPRINT="$primary" \
	TERMPRIMS_DECERNOR_BIN="$decernor" \
	"$repo/scripts/release-tag.sh" >/dev/null
git -C "$repo" push -q origin "refs/tags/$tag"

tag_obj="$(git -C "$repo" rev-parse "refs/tags/$tag")"
commit="$(git -C "$repo" rev-parse "refs/tags/$tag^{commit}")"

# External ceremony anchor.
anchor="$fixture_dir/anchor.txt"
printf 'tag=%s\nobject=%s\ncommit=%s\n' "$tag" "$tag_obj" "$commit" >"$anchor"

# Build signed dist/release directory.
dist="$repo/dist/release"
mkdir -p "$dist"
cp "$anchor" "$dist.anchor"
for name in LICENSE-APACHE LICENSE-MIT NOTICE "sbom-${ver}.cdx.json" "termprims-${ver}-src.tar.gz" "3leaps-termprims-${ver}.tgz"; do
	printf 'asset-%s\n' "$name" >"$dist/$name"
done
cp "$repo/keys/expected-fingerprints.txt" "$dist/"
cp "$repo/keys/expected-fingerprints.ndjson" "$dist/"
cp "$repo/docs/security/release-signing-keys.asc" "$dist/termprims-release-signing-key.asc"
cp "$repo/docs/security/termprims-minisign.pub" "$dist/termprims-minisign.pub"
cp "$repo/docs/releases/$tag.md" "$dist/release-notes-$tag.md"
TERMPRIMS_RELEASE_TAG="$tag" "$repo/scripts/generate-checksums.sh" "$dist" "$tag" >/dev/null
for manifest in SHA256SUMS SHA512SUMS; do
	minisign -S -s "$fixture_dir/ms.key" -m "$dist/$manifest" -x "$dist/$manifest.minisig" >/dev/null 2>&1
	gpg --homedir "$fixture_dir/gpg" --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign \
		--local-user "${subkey}!" --output "$dist/$manifest.asc" "$dist/$manifest" >/dev/null 2>&1
done

# Mock GitHub remote state + gh CLI.
mock_remote="$fixture_dir/remote-assets"
mkdir -p "$mock_remote" "$fixture_dir/bin" "$fixture_dir/state"
cp "$dist"/* "$mock_remote/"
notes_json="$(python3 -I -c 'import json, pathlib, sys; print(json.dumps(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")))' "$repo/docs/releases/$tag.md")"

cat >"$fixture_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == repo && "$2" == view ]]; then
	echo "3leaps/termprims"
	exit 0
fi
if [[ "$1" == api ]]; then
	ep="$2"
	case "$ep" in
	repos/3leaps/termprims/git/tags/*)
		printf '{"tag":"%s","object":{"type":"commit","sha":"%s"},"verification":{"verified":true,"reason":"valid"}}\n' "$MOCK_TAG" "$MOCK_COMMIT"
		;;
	'repos/3leaps/termprims/releases?per_page=100')
		cat "$MOCK_STATE/releases_list.json"
		;;
	repos/3leaps/termprims/releases/tags/*)
		cat "$MOCK_STATE/published_release.json"
		;;
	repos/3leaps/termprims/releases/latest)
		if [[ "${MOCK_LATEST_MODE:-ok}" == "404" ]]; then
			echo "gh: Not Found (HTTP 404)" >&2
			exit 1
		elif [[ "${MOCK_LATEST_MODE:-ok}" == "500" ]]; then
			echo "gh: Internal Server Error (HTTP 500)" >&2
			exit 1
		fi
		printf '{"tag_name":"%s"}\n' "${MOCK_LATEST_TAG:-$MOCK_TAG}"
		;;
	*) exit 1 ;;
	esac
	exit 0
fi
if [[ "$1" == release && "$2" == view ]]; then
	assets="$(python3 -I -c 'import json, pathlib, sys; d = pathlib.Path(sys.argv[1]); print(json.dumps([{"name": p.name} for p in sorted(d.iterdir()) if p.is_file()]))' "$MOCK_REMOTE")"
	printf '{"tagName":"%s","targetCommitish":"main","isDraft":true,"assets":%s}\n' "$MOCK_TAG" "$assets"
	exit 0
fi
if [[ "$1" == release && "$2" == download ]]; then
	out_dir=""
	while [[ $# -gt 0 ]]; do
		if [[ "$1" == --dir ]]; then
			out_dir="$2"
			shift
		fi
		shift
	done
	cp "$MOCK_REMOTE"/* "$out_dir/"
	if [[ -n "${MOCK_POST_TAMPER:-}" && -f "$MOCK_STATE/promoted" ]]; then
		printf 'corrupt' >>"$out_dir/NOTICE"
	fi
	exit 0
fi
if [[ "$1" == release && "$2" == edit ]]; then
	[[ -z "${MOCK_EDIT_FAIL:-}" ]] || exit 1
	touch "$MOCK_STATE/promoted"
	if [[ -n "${MOCK_POST_TAG_DRIFT:-}" ]]; then
		git -C "$MOCK_ORIGIN" update-ref "refs/tags/$MOCK_TAG" "$MOCK_COMMIT"
	fi
	exit 0
fi
if [[ "$1" == release && "$2" == verify ]]; then
	if [[ "${3:-}" == --help ]]; then
		[[ -z "${MOCK_NO_VERIFY_HELP:-}" ]] || exit 1
		if [[ -n "${MOCK_NO_VERIFY_JSON:-}" ]]; then
			printf 'USAGE\n  gh release verify [<tag>]\n'
		else
			printf 'USAGE\n  gh release verify [<tag>] [flags]\nFLAGS\n      --format string     Output format: {json}\n'
		fi
		exit 0
	fi
	[[ -z "${MOCK_VERIFY_FAIL:-}" ]] || exit 1
	printf '{"verificationResult":{"statement":{"predicate":{"repository":"3leaps/termprims","tag":"%s","databaseId":777}}}}\n' "$MOCK_TAG"
	exit 0
fi
if [[ "$1" == release && "$2" == verify-asset ]]; then
	if [[ "${3:-}" == --help ]]; then
		[[ -z "${MOCK_NO_VERIFY_ASSET_HELP:-}" ]] || exit 1
		printf 'USAGE\n  gh release verify-asset [<tag>] <file-path> [flags]\n'
		exit 0
	fi
	[[ -z "${MOCK_VERIFY_ASSET_FAIL:-}" ]] || exit 1
	exit 0
fi
exit 1
EOF
chmod +x "$fixture_dir/bin/gh"

reset_state() {
	rm -f "$fixture_dir/state/promoted" "$fixture_dir/verify.json"
	git -C "$remote" update-ref "refs/tags/$tag" "$tag_obj"
	cp "$dist"/* "$mock_remote/"
	printf '[{"id":777,"tag_name":"%s","target_commitish":"main","draft":true,"body":%s}]\n' \
		"$tag" "$notes_json" >"$fixture_dir/state/releases_list.json"
	printf '{"id":777,"tag_name":"%s","target_commitish":"main","draft":false,"immutable":true,"prerelease":false,"body":%s}\n' \
		"$tag" "$notes_json" >"$fixture_dir/state/published_release.json"
}

run_pub() {
	env -u GH_HOST -u GH_REPO -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
		PATH="$fixture_dir/bin:$PATH" \
		MOCK_TAG="$tag" MOCK_COMMIT="$commit" MOCK_ORIGIN="$remote" MOCK_REMOTE="$mock_remote" MOCK_STATE="$fixture_dir/state" \
		TERMPRIMS_RELEASE_TAG="$tag" \
		TERMPRIMS_GPG_SIGNING_FINGERPRINT="$primary" \
		TERMPRIMS_DECERNOR_BIN="$decernor" \
		TERMPRIMS_RELEASE_ANCHOR_FILE="$anchor" \
		TERMPRIMS_RELEASE_VERIFICATION_RECORD="$fixture_dir/verify.json" \
		"$@" "$repo/scripts/release-publish.sh" "$dist"
}

# 1. Both latest=true and prerelease=true refused.
reset_state
expect_fail_with 'cannot both be true' run_pub TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=true

# 2. Missing explicit latest/prerelease refused.
reset_state
expect_fail_with 'TERMPRIMS_RELEASE_LATEST must be explicit' run_pub

# 2b. Missing gh release verify / --format json / verify-asset support refuses BEFORE promoting draft.
reset_state
expect_fail_with 'REFUSED \(STAGED_UNPUBLISHED\): gh CLI lacks' \
	run_pub MOCK_NO_VERIFY_HELP=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
[[ ! -e "$fixture_dir/state/promoted" ]]

reset_state
expect_fail_with 'REFUSED \(STAGED_UNPUBLISHED\): gh CLI lacks' \
	run_pub MOCK_NO_VERIFY_JSON=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
[[ ! -e "$fixture_dir/state/promoted" ]]

reset_state
expect_fail_with 'REFUSED \(STAGED_UNPUBLISHED\): gh CLI lacks' \
	run_pub MOCK_NO_VERIFY_ASSET_HELP=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
[[ ! -e "$fixture_dir/state/promoted" ]]

# 3. Draft notes mismatch refused (STAGED_UNPUBLISHED).
reset_state
printf '[{"id":777,"tag_name":"%s","target_commitish":"main","draft":true,"body":"tampered notes"}]\n' \
	"$tag" >"$fixture_dir/state/releases_list.json"
expect_fail_with 'remote draft body differs' run_pub TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 4. Promotion failure reports PUBLICATION_FAILED.
reset_state
expect_fail_with 'PUBLICATION_FAILED' run_pub MOCK_EDIT_FAIL=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 5. Post-publish immutable==false reports PUBLISHED_VERIFICATION_FAILED.
reset_state
printf '{"id":777,"tag_name":"%s","target_commitish":"main","draft":false,"immutable":false,"prerelease":false,"body":%s}\n' \
	"$tag" "$notes_json" >"$fixture_dir/state/published_release.json"
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' run_pub TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 5b. Post-publish remote tag/anchor drift reports PUBLISHED_VERIFICATION_FAILED.
reset_state
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' run_pub MOCK_POST_TAG_DRIFT=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 6. Post-publish asset tamper reports PUBLISHED_VERIFICATION_FAILED.
reset_state
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' run_pub MOCK_POST_TAMPER=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 7. Post-publish gh release verify failure reports PUBLISHED_VERIFICATION_FAILED.
reset_state
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' run_pub MOCK_VERIFY_FAIL=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 8. Post-publish gh release verify-asset failure reports PUBLISHED_VERIFICATION_FAILED.
reset_state
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' run_pub MOCK_VERIFY_ASSET_FAIL=1 TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 9. Happy path succeeds and creates the external pre-publication record; mismatched record refuses re-run.
reset_state
out="$(run_pub TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false)"
grep -q 'PUBLISHED_VERIFIED' <<<"$out"
[[ -f "$fixture_dir/verify.json" ]]

# Mutating existing pre-pub record refuses (never silently refreshed).
sed 's/"release_id": 777/"release_id": 999/' "$fixture_dir/verify.json" >"$fixture_dir/verify.tmp"
mv "$fixture_dir/verify.tmp" "$fixture_dir/verify.json"
expect_fail_with 'differs from pre-publication verification record' run_pub TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false

# 10. latest=false controls: another tag OK, 404 OK, same tag rejected, HTTP 500 rejected.
reset_state
out="$(run_pub MOCK_LATEST_TAG=v0.1.1 TERMPRIMS_RELEASE_LATEST=false TERMPRIMS_RELEASE_PRERELEASE=false)"
grep -q 'PUBLISHED_VERIFIED' <<<"$out"

reset_state
out="$(run_pub MOCK_LATEST_MODE=404 TERMPRIMS_RELEASE_LATEST=false TERMPRIMS_RELEASE_PRERELEASE=false)"
grep -q 'PUBLISHED_VERIFIED' <<<"$out"

reset_state
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' \
	run_pub MOCK_LATEST_TAG="$tag" TERMPRIMS_RELEASE_LATEST=false TERMPRIMS_RELEASE_PRERELEASE=false

reset_state
expect_fail_with 'PUBLISHED_VERIFICATION_FAILED' \
	run_pub MOCK_LATEST_MODE=500 TERMPRIMS_RELEASE_LATEST=false TERMPRIMS_RELEASE_PRERELEASE=false

# 11. Ceremony-record isolation rejects linked worktree, git metadata dir, case aliases, and git discovery errors.
wt_dir="$fixture_dir/linked-wt"
git -C "$repo" worktree add -q -b wt-branch "$wt_dir" HEAD
cp "$anchor" "$wt_dir/anchor.txt"
cp "$root/scripts/release-record-anchor.sh" "$repo/scripts/"
expect_fail_with 'outside the repository and its worktrees' \
	env TERMPRIMS_RELEASE_TAG="$tag" TERMPRIMS_RELEASE_ANCHOR_FILE="$wt_dir/new-anchor.txt" \
	TERMPRIMS_EXPECTED_TAG_OBJECT="$tag_obj" TERMPRIMS_EXPECTED_COMMIT="$commit" \
	"$repo/scripts/release-record-anchor.sh"
expect_fail_with 'outside the repository and its worktrees' \
	run_pub TERMPRIMS_RELEASE_ANCHOR_FILE="$wt_dir/anchor.txt" \
	TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
expect_fail_with 'outside the repository and its worktrees' \
	run_pub TERMPRIMS_RELEASE_VERIFICATION_RECORD="$wt_dir/verify.json" \
	TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
git_dir="$(git -C "$repo" rev-parse --path-format=absolute --git-dir)"
cp "$anchor" "$git_dir/anchor.txt"
expect_fail_with 'outside the repository and its worktrees' \
	run_pub TERMPRIMS_RELEASE_ANCHOR_FILE="$git_dir/anchor.txt" \
	TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
expect_fail_with 'outside the repository and its worktrees' \
	run_pub TERMPRIMS_RELEASE_VERIFICATION_RECORD="$git_dir/verify.json" \
	TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
# Case-insensitive filesystem alias check (when repo path upper-case resolves to same inode).
upper_repo="$(python3 -I -c 'import os, sys; p = sys.argv[1]; u = p.upper(); print(u if os.path.exists(u) and os.path.samefile(p, u) else "")' "$repo")"
if [[ -n "$upper_repo" ]]; then
	expect_fail_with 'outside the repository and its worktrees' \
		run_pub TERMPRIMS_RELEASE_VERIFICATION_RECORD="$upper_repo/verify.json" \
		TERMPRIMS_RELEASE_LATEST=true TERMPRIMS_RELEASE_PRERELEASE=false
fi
# Fail-closed when git discovery fails.
no_git_bin="$fixture_dir/no-git-bin"
mkdir -p "$no_git_bin"
ln -s "$(command -v python3)" "$no_git_bin/python3"
expect_fail_with 'failed to enumerate repository worktrees' \
	bash -c 'source "$1/scripts/release-common.sh"; PATH="$2" release_assert_outside_repo "test record" "$3" "$1"' \
	_ "$repo" "$no_git_bin" "$fixture_dir/outside.txt"
git -C "$repo" worktree remove -f "$wt_dir" >/dev/null 2>&1 || true

echo '[ok] release-promotion-recovery'
