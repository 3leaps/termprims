#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify that published registries (npm and/or crates.io) serve the exact
# signed release bytes staged from the published GitHub release and verified
# CI crate records.
#
# Usage:
#   scripts/release-verify-registries.sh [--expect-provenance | --bootstrap-no-provenance] \
#       [--crate-dir DIR] [stage-dir] [npm|crates|all]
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

prov_flag="--expect-provenance"
saw_expect=0
saw_bootstrap=0
crate_dir="${TERMPRIMS_CRATE_RECORDS:-dist/crates}"
positional=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--expect-provenance)
		saw_expect=1
		prov_flag="$1"
		;;
	--bootstrap-no-provenance)
		saw_bootstrap=1
		prov_flag="$1"
		;;
	--crate-dir)
		[[ $# -ge 2 ]] || die '--crate-dir requires a directory path'
		crate_dir="$2"
		shift
		;;
	-*) die "unknown option $1" ;;
	*) positional+=("$1") ;;
	esac
	shift
done
if ((saw_expect && saw_bootstrap)); then
	die 'cannot combine --expect-provenance and --bootstrap-no-provenance'
fi
if ((saw_bootstrap)) && [[ "${GITHUB_ACTIONS:-}" == "true" || "${CI:-}" == "true" || -n "${GITHUB_ACTIONS:-}" ]]; then
	die '--bootstrap-no-provenance is not accepted in CI'
fi

tag="$(release_tag)"
version="${tag#v}"
((${#positional[@]} <= 2)) || die "usage: release-verify-registries.sh [--expect-provenance | --bootstrap-no-provenance] [--crate-dir DIR] [stage-dir] [npm|crates|all]"
stage_dir="${positional[0]:-dist/published}"
target="${positional[1]:-npm}"
case "$target" in
npm | crates | all) ;;
*) die "unknown registry target: $target" ;;
esac

resolve_release_decernor || die 'the checker is required to verify the published release'
export RELEASE_DECERNOR_BIN

if [[ -n "${TERMPRIMS_GPG_SIGNING_FINGERPRINT:-}" ]]; then
	if [[ -n "${TERMPRIMS_RELEASE_ANCHOR_FILE:-}" ]]; then
		load_ceremony_anchor
	fi
	TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/release-verify-published-tag.sh"
fi
TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-pinned-tag.sh" --published

tag_object="$(git rev-parse "refs/tags/${tag}")"
commit="$(git rev-parse "refs/tags/${tag}^{commit}")"

if [[ "$target" == "npm" || "$target" == "all" ]]; then
	TERMPRIMS_RELEASE_TAG="$tag" assert_exact_directory_inventory "$stage_dir" release_signed_assets
	scratch="$(mktemp -d "${TMPDIR:-/tmp}/termprims-verify-reg.XXXXXX")"
	trap 'rc=$?; rm -rf "$scratch"; exit "$rc"' EXIT
	compare_blob() {
		local path="$1" file="$2" mode
		mode="$(git ls-tree "$commit" -- "$path" | awk '{print $1}')"
		[[ "$mode" == 100644 || "$mode" == 100755 ]] || die "committed public file missing: $path"
		git cat-file blob "$commit:$path" >"$scratch/blob"
		if [[ ! -s "$scratch/blob" || ! -f "$file" || -L "$file" ]] || ! cmp -s "$scratch/blob" "$file"; then
			die "published release public material differs from verified commit ($path)"
		fi
	}
	for ext in txt ndjson; do
		compare_blob "keys/expected-fingerprints.$ext" "$stage_dir/expected-fingerprints.$ext"
	done
	compare_blob docs/security/release-signing-keys.asc "$stage_dir/termprims-release-signing-key.asc"
	compare_blob docs/security/termprims-minisign.pub "$stage_dir/termprims-minisign.pub"
	compare_blob "docs/releases/$tag.md" "$stage_dir/release-notes-$tag.md"
	"$root/scripts/verify-public-keys.sh" "$stage_dir"
	"$root/scripts/verify-signatures.sh" "$stage_dir"
	TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-checksums.sh" "$stage_dir"
fi

crate_args=()
if [[ "$target" == "crates" || "$target" == "all" ]]; then
	[[ -d "$crate_dir" && ! -L "$crate_dir" ]] || die "crate records directory missing or unsafe: $crate_dir"
	python3 -I -B "$root/scripts/release-crate-record.py" check \
		"$crate_dir/termprims.identity.json" "$crate_dir/termprims-$version.crate" \
		--tag "$tag" --object "$tag_object" --commit "$commit" \
		--crate termprims --version "$version" --registry "${TERMPRIMS_CRATES_REGISTRY:-crates-io}" >/dev/null ||
		die 'verified crate record check failed'
	crate_args=(--crate-dir "$crate_dir")
fi

python3 -I -B "$root/scripts/release-verify-registries.py" "$prov_flag" \
	--expected-commit "$commit" ${crate_args[@]+"${crate_args[@]}"} \
	"$stage_dir" "$version" "$target"
