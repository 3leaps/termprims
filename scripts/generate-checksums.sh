#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Generate SHA256SUMS and SHA512SUMS only after complete public material is staged.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-common.sh
source "$root/scripts/release-common.sh"
directory="${1:-dist/release}"
export TERMPRIMS_RELEASE_TAG="${2:-${TERMPRIMS_RELEASE_TAG:-}}"
"$root/scripts/validate-release-assets.sh" "$directory" signable
"$root/scripts/verify-public-keys.sh" "$directory"
files=()
while IFS= read -r name; do files+=("$name"); done < <(release_signable_assets | LC_ALL=C sort)
(
	cd "$directory"
	for manifest in SHA256SUMS SHA512SUMS; do
		[[ ! -e "$manifest" && ! -L "$manifest" ]] || {
			echo "error: $manifest already exists" >&2
			exit 1
		}
	done
	python3 -I - ${files[@]+"${files[@]}"} <<'PY'
import hashlib
import pathlib
import sys

names = sys.argv[1:]
lines256 = []
lines512 = []
for name in names:
    p = pathlib.Path(name)
    if p.is_symlink() or not p.is_file():
        raise SystemExit(f"error: non-regular file {name}")
    data = p.read_bytes()
    lines256.append(f"{hashlib.sha256(data).hexdigest()}  {name}\n")
    lines512.append(f"{hashlib.sha512(data).hexdigest()}  {name}\n")
pathlib.Path("SHA256SUMS").write_text("".join(lines256), encoding="utf-8")
pathlib.Path("SHA512SUMS").write_text("".join(lines512), encoding="utf-8")
PY
)
"$root/scripts/verify-checksums.sh" "$directory"
