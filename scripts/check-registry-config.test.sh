#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Negative & positive tests for scripts/check-registry-config.py.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

clean_env=(env -i "PATH=$PATH" "HOME=$HOME")

clean_home="$fixture_dir/cargo-home"
mkdir -p "$clean_home"
"${clean_env[@]}" CARGO_HOME="$clean_home" \
	python3 -I -B "$root/scripts/check-registry-config.py" >/dev/null

# Command env override is refused.
expect_fail_with 'forbidden' "${clean_env[@]}" CARGO_HOME="$clean_home" RUSTFLAGS="-C opt-level=0" \
	python3 -I -B "$root/scripts/check-registry-config.py"
expect_fail_with 'forbidden' "${clean_env[@]}" CARGO_HOME="$clean_home" CARGO_REGISTRY_CREDENTIAL_PROVIDER="/bin/true" \
	python3 -I -B "$root/scripts/check-registry-config.py"
expect_fail_with 'forbidden' "${clean_env[@]}" CARGO_HOME="$clean_home" LD_LIBRARY_PATH="/tmp/synthetic" \
	python3 -I -B "$root/scripts/check-registry-config.py"

# Cargo config with [patch] or build.rustc is refused.
bad_home="$fixture_dir/bad-cargo"
mkdir -p "$bad_home"
printf '[build]\nrustc = "/bin/true"\n' >"$bad_home/config.toml"
expect_fail_with 'program or path' "${clean_env[@]}" CARGO_HOME="$bad_home" \
	python3 -I -B "$root/scripts/check-registry-config.py"

# Source root carrying .cargo/config.toml or build.rs is refused.
src="$fixture_dir/src"
mkdir -p "$src/.cargo" "$src/crates/termprims"
printf '[workspace]\nmembers = ["crates/termprims"]\n' >"$src/Cargo.toml"
printf '[package]\nname = "termprims"\nversion = "0.1.0"\n' >"$src/crates/termprims/Cargo.toml"
printf '[net]\noffline = true\n' >"$src/.cargo/config.toml"
expect_fail_with 'may not carry Cargo configuration' "${clean_env[@]}" CARGO_HOME="$clean_home" \
	python3 -I -B "$root/scripts/check-registry-config.py" --source-root "$src"

rm -rf "$src/.cargo"
printf 'fn main() {}\n' >"$src/crates/termprims/build.rs"
expect_fail_with 'build script' "${clean_env[@]}" CARGO_HOME="$clean_home" \
	python3 -I -B "$root/scripts/check-registry-config.py" --source-root "$src"

rm -f "$src/crates/termprims/build.rs"
"${clean_env[@]}" CARGO_HOME="$clean_home" python3 -I -B "$root/scripts/check-registry-config.py" --source-root "$src" >/dev/null
echo '[ok] check-registry-config'
