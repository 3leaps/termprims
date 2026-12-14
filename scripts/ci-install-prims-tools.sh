#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# CI-only installer for pinned yamlprims and canonprims host CLIs.
# Downloads each runner archive pinned in config/{yamlprims,canonprims}-cli.txt,
# verifies its SHA-256 digest, extracts only the binary under RUNNER_TEMP, and
# exports TERMPRIMS_YAMLPRIMS_BIN and TERMPRIMS_CANONPRIMS_BIN to GITHUB_ENV.
# Maintainers set those absolute paths themselves locally.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
die() {
	echo "error: $*" >&2
	exit 1
}

[[ -n "${RUNNER_TEMP:-}" && -n "${GITHUB_ENV:-}" ]] || die 'RUNNER_TEMP and GITHUB_ENV are required (CI only)'

case "${RUNNER_OS:-}/${RUNNER_ARCH:-}" in
Linux/X64) platform=linux-amd64 ext=tar.gz exe="" ;;
Linux/ARM64) platform=linux-arm64 ext=tar.gz exe="" ;;
macOS/ARM64) platform=darwin-arm64 ext=tar.gz exe="" ;;
Windows/X64) platform=windows-amd64 ext=zip exe=".exe" ;;
Windows/ARM64) platform=windows-arm64 ext=zip exe=".exe" ;;
*) die "unsupported runner ${RUNNER_OS:-?}/${RUNNER_ARCH:-?}" ;;
esac

sha256_file() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | cut -c1-64
	else
		shasum -a 256 "$1" | cut -c1-64
	fi
}

install_tool() {
	local tool="$1"
	local env_var="$2"
	local config="$root/config/${tool}-cli.txt"

	local version
	version="$(sed -n 's/^release \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' "$config")"
	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "missing release version in $config"

	local archive="${tool}-${version}-${platform}.${ext}"
	local want
	want="$(awk -v a="$archive" 'NF == 2 && $2 == a {print $1}' "$config")"
	[[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "missing sha256 for $archive in $config"

	local tmp
	tmp="$(cygpath -u "$RUNNER_TEMP" 2>/dev/null || echo "$RUNNER_TEMP")"
	local dir
	dir="$(mktemp -d "$tmp/${tool}.XXXXXX")"

	curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 --retry-all-errors \
		--output "$dir/$archive" \
		"https://github.com/3leaps/${tool}/releases/download/v${version}/${archive}"

	local got
	got="$(sha256_file "$dir/$archive")"
	[[ "$got" == "$want" ]] || die "$archive checksum $got != $want"

	local bin="$dir/${tool}${exe}"
	if [[ "$ext" == "tar.gz" ]]; then
		tar -xzf "$dir/$archive" -C "$dir"
	else
		unzip -q "$dir/$archive" -d "$dir"
	fi
	rm -f "$dir/$archive"

	if [[ ! -f "$bin" ]]; then
		local found
		found="$(find "$dir" -type f -name "${tool}${exe}" | head -n 1)"
		[[ -n "$found" ]] || die "binary ${tool}${exe} not found in $archive"
		mv "$found" "$bin"
	fi
	chmod 0700 "$bin"
	"$bin" --version
	echo "${env_var}=${bin}" >>"$GITHUB_ENV"
}

install_tool yamlprims TERMPRIMS_YAMLPRIMS_BIN
install_tool canonprims TERMPRIMS_CANONPRIMS_BIN
