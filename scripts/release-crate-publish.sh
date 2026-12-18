#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Publish the termprims crate to crates.io without compiling release code on
# this machine (uses release-cargo-provider.py + isolated Cargo home).
#
# Usage: release-crate-publish.sh [--publish] [CRATE]
# Inputs: TERMPRIMS_RELEASE_TAG, TERMPRIMS_RELEASE_ANCHOR_FILE,
#   TERMPRIMS_CRATE_RECORDS (directory from release-crates-fetch.sh), and for
#   --publish TERMPRIMS_CARGO_TOKEN_FILE (CARGO_REGISTRY_TOKEN must be unset).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
# shellcheck source=scripts/release-common.sh
source "$root/scripts/release-common.sh"
die() {
	echo "error: $*" >&2
	exit 1
}
publish=0
index_url="https://github.com/rust-lang/crates.io-index"
crates_io_index="$index_url"
registry_name=crates-io
download="https://static.crates.io/crates"
positional=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--publish) publish=1 ;;
	--registry-index)
		index_url="$2"
		registry_name=testreg
		shift
		;;
	--registry-dl)
		download="$2"
		shift
		;;
	-*) die "unknown option $1" ;;
	*) positional+=("$1") ;;
	esac
	shift
done
((${#positional[@]} <= 1)) || die 'usage: release-crate-publish.sh [--publish] [CRATE]'
crate="${positional[0]:-termprims}"

trusted_path=
IFS=: read -r -a path_entries <<<"$PATH"
for entry in ${path_entries[@]+"${path_entries[@]}"}; do
	[[ "$entry" == /* && -d "$entry" ]] || continue
	resolved="$(cd "$entry" && pwd -P)"
	case "$resolved" in "$root" | "$root"/*) continue ;; esac
	trusted_path="${trusted_path:+$trusted_path:}$resolved"
done
[[ -n "$trusted_path" ]] || die 'no absolute PATH entry'
PATH="$trusted_path"
export PATH
for tool in cargo python3 git; do
	command -v "$tool" >/dev/null || die "$tool not found on the trusted PATH"
done
python_bin="$(command -v python3)"
[[ "$python_bin" == /* ]] || die 'python3 must resolve to an absolute path'
grep -Fxq "$crate" "$root/config/release/publishable-crates.txt" || die 'one published crate required'
[[ -z "${CARGO_REGISTRY_TOKEN+x}${CARGO_REGISTRIES_CRATES_IO_TOKEN+x}" ]] ||
	die 'unset CARGO_REGISTRY_TOKEN: the token reaches Cargo only through the release provider'
[[ -z "$(git status --porcelain --untracked-files=all)" ]] || die 'clean trusted operator checkout required'
msrv="$(sed -n 's/^rust-version = "\(.*\)"/\1/p' "$root/Cargo.toml" | head -1)"
[[ "$msrv" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'workspace rust-version is required'

sha256_file() {
	python3 -I -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$1"
}

# 1. Bind.
load_ceremony_anchor
commit="$TERMPRIMS_EXPECTED_COMMIT"
python3 -I -B "$root/scripts/check-registry-config.py"
"$root/scripts/release-verify-published-tag.sh"
records="${TERMPRIMS_CRATE_RECORDS:-}"
[[ "$records" == /* && -d "$records" && ! -L "$records" ]] || die 'TERMPRIMS_CRATE_RECORDS must name the fetched verification records'
scratch="$(mktemp -d "${TMPDIR:-/tmp}/termprims-publish.XXXXXX")"
source_tree="$scratch/source"
cleanup() {
	git -C "$root" worktree remove --force "$source_tree" >/dev/null 2>&1 || true
	rm -rf "$scratch"
}
trap cleanup EXIT
python3 -I -B "$root/scripts/release-source-check.py" "$commit" --repo "$root"
git -C "$root" worktree add --quiet --detach "$source_tree" "$commit"
python3 -I -B "$root/scripts/release-source-check.py" "$commit" --repo "$root" --worktree "$source_tree"
python3 -I -B "$root/scripts/check-registry-config.py" --source-root "$source_tree"
version="$(tr -d ' \t\r\n' <"$source_tree/VERSION")"
[[ "$(release_tag)" == "v$version" ]] || die 'verified source version differs from the ceremony tag'

fresh_home() {
	mktemp -d "$scratch/cargo-home.XXXXXX"
}
registry_args=()
if [[ "$index_url" != "$crates_io_index" ]]; then
	registry_args=(--registry testreg)
	registry_config() { printf '[registries.testreg]\nindex = "%s"\n' "$index_url"; }
	sparse_index="$index_url"
else
	registry_config() { :; }
	sparse_index="https://index.crates.io/"
fi
index_cksum() {
	python3 -I -B "$root/scripts/release-index-entry.py" "$sparse_index" "$1" "$version"
}
indexed() {
	local rc=0
	index_cksum "$1" >/dev/null 2>&1 || rc=$?
	[[ "$rc" != 3 ]] || die "$1@$version is yanked on the index"
	[[ "$rc" -le 1 ]] || die "could not read the index entry for $1"
	return "$rc"
}
if indexed "$crate"; then
	die "$crate@$version is already on the index"
fi
verified="$(python3 -I -B "$root/scripts/release-crate-record.py" check "$records/$crate.identity.json" "$records/$crate-$version.crate" \
	--tag "$(release_tag)" --object "$TERMPRIMS_EXPECTED_TAG_OBJECT" \
	--commit "$commit" \
	--crate "$crate" --version "$version" --registry "$registry_name")" || die "the CI verification record for $crate does not match this release"

# 2. Package without compiling; it must reproduce the CI-verified archive byte for byte.
home="$(fresh_home)"
registry_config >"$home/config.toml"
(cd "$source_tree" && env -i PATH="$PATH" HOME="$home" CARGO_HOME="$home" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" \
	RUSTUP_TOOLCHAIN="$msrv" cargo package --no-verify --locked -p "$crate" >/dev/null)
archive="$source_tree/target/package/$crate-$version.crate"
[[ "$(sha256_file "$archive")" == "$verified" ]] ||
	die "$crate package differs from the CI-verified archive"
[[ -z "$(git -C "$source_tree" status --porcelain --untracked-files=all)" ]] || die 'packaging changed the release source'
if [[ "$publish" == 0 ]]; then
	echo "[ok] $crate $version packages to the CI-verified archive ($verified); nothing uploaded"
	exit 0
fi

# 3. Upload through the release provider only.
token_file="${TERMPRIMS_CARGO_TOKEN_FILE:-}"
[[ "$token_file" == /* && -f "$token_file" && -s "$token_file" && ! -L "$token_file" ]] ||
	die 'TERMPRIMS_CARGO_TOKEN_FILE must name a file holding the registry token'
if [[ -t 0 ]]; then
	printf 'Publish %s %s (sha256 %s)? Type the crate name to continue: ' "$crate" "$version" "$verified"
	read -r answer
	[[ "$answer" == "$crate" ]] || die "publication of $crate not confirmed"
else
	[[ "${TERMPRIMS_CRATE_PUBLISH_CONFIRM:-}" == "$crate@$version:$verified" ]] ||
		die "publication of $crate not confirmed: no terminal, and TERMPRIMS_CRATE_PUBLISH_CONFIRM is not $crate@$version:<verified sha256>"
fi
upload_home="$(fresh_home)"
printf '#!/bin/bash\nexec %q -I -B %q "$@"\n' "$python_bin" "$root/scripts/release-cargo-provider.py" >"$upload_home/provider"
chmod 0700 "$upload_home/provider"
python3 -I - "$upload_home/approval.json" "$index_url" "$crate" "$version" "$verified" <<'PY'
import json, sys
json.dump({"index-url": sys.argv[2], "name": sys.argv[3], "vers": sys.argv[4], "cksum": sys.argv[5]}, open(sys.argv[1], "w", encoding="utf-8"))
PY
{
	registry_config
	printf '[registry]\nglobal-credential-providers = ["%s"]\n' "$upload_home/provider"
} >"$upload_home/config.toml"

python3 -I -B "$root/scripts/check-registry-config.py" --source-root "$source_tree"
(cd "$source_tree" && env -i PATH="$PATH" HOME="$upload_home" CARGO_HOME="$upload_home" \
	RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" RUSTUP_TOOLCHAIN="$msrv" \
	CARGO_REGISTRY_CREDENTIAL_PROVIDER="$upload_home/provider" \
	CARGO_REGISTRIES_TESTREG_CREDENTIAL_PROVIDER="$upload_home/provider" \
	TERMPRIMS_CARGO_APPROVAL="$upload_home/approval.json" TERMPRIMS_CARGO_TOKEN_FILE="$token_file" \
	TERMPRIMS_CARGO_PROVIDER_LOG="${TERMPRIMS_CARGO_PROVIDER_LOG:-$upload_home/provider.log}" \
	cargo publish --no-verify --locked ${registry_args[@]+"${registry_args[@]}"} -p "$crate")
for _ in $(seq 1 "${TERMPRIMS_INDEX_WAIT_TRIES:-60}"); do
	indexed "$crate" && break
	sleep "${TERMPRIMS_INDEX_WAIT_SECONDS:-10}"
done
indexed "$crate" || die "$crate@$version did not appear on the index; stop and investigate"
[[ "$(index_cksum "$crate")" == "$verified" ]] || die "the index checksum for $crate differs from the verified archive"
archive_bytes="$(python3 -I -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$archive")"
python3 -I -B "$root/scripts/release_http.py" \
	--url "$download/$crate/$crate-$version.crate" \
	--output "$scratch/published.crate" \
	--max-bytes "$archive_bytes" \
	--timeout "${TERMPRIMS_CRATE_DOWNLOAD_TIMEOUT:-60}" \
	--attempts "${TERMPRIMS_CRATE_DOWNLOAD_ATTEMPTS:-4}" \
	--sleep "${TERMPRIMS_CRATE_DOWNLOAD_SLEEP:-5}" \
	--label "published $crate archive" || die "could not download the published $crate archive"
[[ "$(sha256_file "$scratch/published.crate")" == "$verified" ]] ||
	die "the published $crate archive differs from the verified one"
echo "[ok] $crate $version published and verified ($verified)"
