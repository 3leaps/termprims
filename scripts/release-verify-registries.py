#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Verify that published registries (npm, crates) serve the exact signed
release bytes staged from the verified GitHub release.

Usage:
  release-verify-registries.py [--expect-provenance] STAGE_DIR VERSION [npm|crates|all]
"""

import base64
import hashlib
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.request


def fetch_json(url: str) -> dict:
    req = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "termprims-release-verify/0.1"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_bytes(url: str) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "termprims-release-verify/0.1"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read()


def verify_npm(stage: pathlib.Path, version: str, expect_provenance: bool) -> None:
    tgz_name = f"3leaps-termprims-{version}.tgz"
    tgz = stage / tgz_name
    if not tgz.is_file():
        sys.exit(f"error: staged npm tarball not found: {tgz}")
    expected_bytes = tgz.read_bytes()
    expected_sha512_sri = "sha512-" + base64.b64encode(hashlib.sha512(expected_bytes).digest()).decode("ascii")
    expected_sha256 = hashlib.sha256(expected_bytes).hexdigest()

    attempts = int(os.environ.get("TERMPRIMS_REGISTRY_POLL_ATTEMPTS", "20"))
    sleep_s = float(os.environ.get("TERMPRIMS_REGISTRY_POLL_SLEEP", "5"))
    url = f"https://registry.npmjs.org/%403leaps%2Ftermprims/{version}"

    meta = None
    last_err = None
    for attempt in range(1, attempts + 1):
        try:
            meta = fetch_json(url)
            break
        except urllib.error.HTTPError as exc:
            last_err = f"HTTP {exc.code}"
            if exc.code in (404, 429, 500, 502, 503, 504) and attempt < attempts:
                time.sleep(sleep_s)
                continue
            sys.exit(f"error: npm metadata fetch failed for @3leaps/termprims@{version}: {last_err}")
        except urllib.error.URLError as exc:
            last_err = str(exc)
            if attempt < attempts:
                time.sleep(sleep_s)
                continue
            sys.exit(f"error: npm metadata fetch failed for @3leaps/termprims@{version}: {last_err}")

    assert meta is not None
    dist = meta.get("dist") or {}
    if dist.get("integrity") != expected_sha512_sri:
        sys.exit(
            f"error: npm dist.integrity mismatch: expected {expected_sha512_sri}, got {dist.get('integrity')}"
        )
    tarball_url = dist.get("tarball")
    if not isinstance(tarball_url, str) or not tarball_url.startswith("https://registry.npmjs.org/"):
        sys.exit(f"error: unexpected npm tarball url: {tarball_url!r}")
    served = fetch_bytes(tarball_url)
    if hashlib.sha256(served).hexdigest() != expected_sha256 or served != expected_bytes:
        sys.exit(f"error: npm served bytes differ from staged {tgz_name}")

    if expect_provenance:
        att = dist.get("attestations") or {}
        att_url = att.get("url")
        if not isinstance(att_url, str) or not att_url.startswith("https://registry.npmjs.org/"):
            sys.exit("error: expected npm provenance attestations URL in dist.attestations")
        att_doc = fetch_json(att_url)
        entries = att_doc.get("attestations") or []
        if not any(e.get("predicateType") == "https://slsa.dev/provenance/v1" for e in entries if isinstance(e, dict)):
            sys.exit("error: npm attestations missing SLSA v1 provenance predicate")

    print(f"[ok] npm @3leaps/termprims@{version} verified (sha256={expected_sha256}, provenance={expect_provenance})")


def verify_crates(stage: pathlib.Path, version: str) -> None:
    url = f"https://crates.io/api/v1/crates/termprims/{version}"
    meta = fetch_json(url)
    ver = meta.get("version") or {}
    if ver.get("num") != version or ver.get("yanked") is not False:
        sys.exit(f"error: crates.io termprims@{version} unexpected metadata: {ver}")
    checksum = ver.get("checksum")
    if not isinstance(checksum, str) or len(checksum) != 64:
        sys.exit(f"error: crates.io termprims@{version} missing checksum")
    staged_crate = stage / f"termprims-{version}.crate"
    if staged_crate.is_file():
        expected = hashlib.sha256(staged_crate.read_bytes()).hexdigest()
        if checksum != expected:
            sys.exit(f"error: crates.io checksum {checksum} differs from staged {expected}")
    print(f"[ok] crates.io termprims@{version} verified (sha256={checksum})")


def main() -> None:
    args = sys.argv[1:]
    expect_provenance = False
    if args and args[0] == "--expect-provenance":
        expect_provenance = True
        args = args[1:]
    if len(args) not in (2, 3):
        sys.exit("usage: release-verify-registries.py [--expect-provenance] STAGE_DIR VERSION [npm|crates|all]")
    stage = pathlib.Path(args[0])
    version = args[1]
    target = args[2] if len(args) == 3 else "all"
    if target in ("npm", "all"):
        verify_npm(stage, version, expect_provenance)
    if target in ("crates", "all"):
        verify_crates(stage, version)
    if target not in ("npm", "crates", "all"):
        sys.exit(f"error: unknown registry target {target!r}")


if __name__ == "__main__":
    main()
