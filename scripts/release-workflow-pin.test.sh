#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic positive & negative mutation tests for scripts/release-workflow-pin.py.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

# 1. Real working tree passes.
(cd "$root" && python3 -I -B "$root/scripts/release-workflow-pin.py" check >/dev/null)

# 2. Negative mutation tests against release-workflow-pin.py.
python3 -I -B - "$root/scripts/release-workflow-pin.py" <<'PY'
import hashlib
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("rwp", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def pin_for(files: dict[str, bytes]) -> str:
    return "\n".join(f"{hashlib.sha256(v).hexdigest()}  {k}" for k, v in sorted(files.items())) + "\n"


good_ci = (
    b'name: CI\n'
    b'"on":\n'
    b'  push:\n'
    b'    branches: [main]\n'
    b'permissions:\n'
    b'  contents: read\n'
    b'jobs:\n'
    b'  test:\n'
    b'    runs-on: ubuntu-latest\n'
)
good_oidc = (
    b'name: Registry publish\n'
    b'"on":\n'
    b'  workflow_dispatch:\n'
    b'permissions:\n'
    b'  contents: read\n'
    b'jobs:\n'
    b'  publish-npm:\n'
    b'    environment: publish-npm\n'
    b'    permissions:\n'
    b'      contents: read\n'
    b'      id-token: write\n'
)
base = {
    ".github/workflows/ci.yml": good_ci,
    ".github/workflows/registry-publish.yml": good_oidc,
}
mod.verify(base, pin_for(base))


def expect_fail(files: dict[str, bytes], pin: str | None = None, label: str = "") -> None:
    try:
        mod.verify(files, pin if pin is not None else pin_for(files))
    except ValueError:
        return
    raise AssertionError(f"expected failure for case: {label}")


# Unpinned workflow
expect_fail(base, f"{hashlib.sha256(good_ci).hexdigest()}  .github/workflows/ci.yml\n", "unpinned")
# Tampered digest
expect_fail(base, pin_for(base).replace(hashlib.sha256(good_ci).hexdigest(), "0" * 64), "tampered digest")
# Missing pinned workflow
expect_fail({".github/workflows/ci.yml": good_ci}, pin_for(base), "missing workflow")
# Top-level write-all / contents: write
expect_fail({".github/workflows/ci.yml": good_ci.replace(b"contents: read", b"contents: write")}, label="contents write")
expect_fail({".github/workflows/ci.yml": good_ci.replace(b"permissions:\n  contents: read", b"permissions: write-all")}, label="write-all")
# Job permission widening
expect_fail({".github/workflows/ci.yml": good_ci + b"    permissions:\n      packages: write\n"}, label="job widening")
# Flow mapping
expect_fail({".github/workflows/ci.yml": good_ci.replace(b"permissions:\n  contents: read", b"permissions: {contents: read}")}, label="flow mapping")
# Tab character
expect_fail({".github/workflows/ci.yml": good_ci + b"\tsteps: []\n"}, label="tab")
# YAML anchor / merge key
expect_fail({".github/workflows/ci.yml": good_ci + b"x: &a\n  k: 1\n"}, label="anchor")
# Quoted permissions key (escape trick)
expect_fail({".github/workflows/ci.yml": good_ci + b'"permissions":\n  contents: write\n'}, label="quoted permissions")
expect_fail({".github/workflows/ci.yml": good_ci + b'"\\x70ermissions":\n  contents: write\n'}, label="escaped quoted key")
# Explicit ? key
expect_fail({".github/workflows/ci.yml": good_ci + b"? permissions\n"}, label="explicit key")
# Wrong OIDC environment
expect_fail({".github/workflows/registry-publish.yml": good_oidc.replace(b"environment: publish-npm", b"environment: other")}, label="wrong oidc env")
# OIDC triggered on push instead of workflow_dispatch only
expect_fail({".github/workflows/registry-publish.yml": good_oidc.replace(b"workflow_dispatch:", b"push:")}, label="oidc push trigger")
# id-token: write on non-OIDC workflow
expect_fail({".github/workflows/ci.yml": good_ci + b"    environment: publish-npm\n    permissions:\n      contents: read\n      id-token: write\n"}, label="id-token on ci.yml")
PY

echo '[ok] release-workflow-pin'
