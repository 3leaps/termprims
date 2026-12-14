#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Validate repository and conformance JSON using the canonprims host CLI.

Requires TERMPRIMS_CANONPRIMS_BIN to name an absolute path to the canonprims
binary (never a PATH lookup). Runs `canonprims jcs <file>` on every committed
specification, manifest, schema, package, and conformance case JSON file to
ensure strict RFC 8785 (JCS) validity (no duplicate keys, valid UTF-8, valid
I-JSON numbers).
"""

import glob
import os
import subprocess
import sys

ENV = "TERMPRIMS_CANONPRIMS_BIN"


def resolve_bin() -> str:
    candidate = os.environ.get(ENV, "")
    if not candidate:
        sys.exit(f"error: {ENV} is required (absolute path to canonprims CLI)")
    if not os.path.isabs(candidate):
        sys.exit(f"error: {ENV} must be an absolute path: {candidate!r}")
    resolved = os.path.realpath(candidate)
    if not os.path.isfile(resolved):
        sys.exit(f"error: {ENV} does not name a regular file: {candidate!r}")
    return resolved


def collect_json_files() -> list[str]:
    patterns = [
        "docs/spec/*.json",
        "bindings/typescript/package.json",
        "bindings/typescript/tsconfig.json",
        "conformance/**/*.json",
    ]
    files: list[str] = []
    for pat in patterns:
        files.extend(sorted(glob.glob(pat, recursive=True)))
    return files


def main() -> None:
    binary = resolve_bin()
    files = collect_json_files()
    if not files:
        sys.exit("error: no JSON files found to validate")

    for path in files:
        res = subprocess.run(
            [binary, "jcs", "--digest", path],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if res.returncode != 0:
            sys.stderr.write(f"error: canonprims jcs refused {path}: {res.stderr.strip()}\n")
            sys.exit(1)

    print(f"[ok] json-check ({len(files)} file(s) validated with canonprims jcs)")


if __name__ == "__main__":
    main()
