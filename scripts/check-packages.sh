#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify publishable crate archive (single-crate termprims) without publishing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
VERSION_FILE="$PROJECT_ROOT/VERSION"

python3 -I -B "$SCRIPT_DIR/check-registry-config.py"
version="$(tr -d '[:space:]' <"$VERSION_FILE")"
crates=()
while IFS= read -r line; do
	[[ -n "$line" ]] && crates+=("$line")
done <"$PROJECT_ROOT/config/release/publishable-crates.txt"
[[ "${#crates[@]}" -eq 1 && "${crates[0]}" == "termprims" ]] || {
	echo 'error: config/release/publishable-crates.txt must list exactly termprims' >&2
	exit 1
}

temp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
package_target="$(mktemp -d "$temp_root/termprims-package.XXXXXX")"
cargo_home=""
trap 'rc=$?; rm -rf "$package_target" ${cargo_home:+"$cargo_home"}; exit "$rc"' EXIT
export CARGO_TARGET_DIR="$package_target"

cd "$PROJECT_ROOT"
msrv="$(sed -n 's/^rust-version = "\(.*\)"/\1/p' "$PROJECT_ROOT/Cargo.toml" | head -1)"
[[ "$msrv" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
	echo 'error: workspace rust-version is required' >&2
	exit 1
}

verify_args=()
if [[ "${CI:-}" != true ]]; then
	verify_args=(--no-verify)
	cargo_home="$(mktemp -d "$temp_root/termprims-cargo-home.XXXXXX")"
	export CARGO_HOME="$cargo_home"
fi

cargo "+$msrv" package -p termprims ${verify_args[@]+"${verify_args[@]}"} --locked

archive="$CARGO_TARGET_DIR/package/termprims-$version.crate"
[[ -f "$archive" ]] || {
	echo "error: expected archive $archive missing" >&2
	exit 1
}

python3 -I - "$archive" "termprims-$version/Cargo.toml" <<'PY'
import sys
import tarfile
import tomllib

archive, manifest_path = sys.argv[1:]
with tarfile.open(archive) as packaged:
    manifest = tomllib.loads(packaged.extractfile(manifest_path).read().decode("utf-8"))
assert "patch" not in manifest, "local patches leaked into archive"
assert not manifest.get("dependencies"), f"leaf crate must have zero runtime dependencies: {manifest.get('dependencies')}"
PY

printf '[ok] Verified package archive: termprims-%s.crate\n' "$version"
