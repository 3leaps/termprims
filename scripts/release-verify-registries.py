#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Verify that published registries (npm, crates) serve the exact signed
release bytes staged from the verified GitHub release.

Usage:
  release-verify-registries.py [--expect-provenance] [--expected-commit SHA] STAGE_DIR VERSION [npm|crates|all]
"""

import base64
import hashlib
import json
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request

EXPECTED_REPO_URL = "https://github.com/3leaps/termprims"
EXPECTED_NPM_WORKFLOW = ".github/workflows/registry-publish.yml"


def fetch_json(url: str) -> dict:
    req = urllib.request.Request(
        url,
        headers={"Accept": "application/json", "User-Agent": "termprims-release-verify/0.1"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_bytes(url: str) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "termprims-release-verify/0.1"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read()


def verify_slsa_statement(
    att_doc: dict,
    version: str,
    expected_sha512_hex: str,
    expected_commit: str | None,
) -> None:
    """Verify npm attestation DSSE payload bindings (in-toto subject digest,
    repository URL, workflow path, and optional source commit). Cryptographic
    Sigstore Fulcio/Rekor chain verification is performed by npm/Sigstore."""
    entries = att_doc.get("attestations") or []
    slsa_entries = [
        e for e in entries
        if isinstance(e, dict) and e.get("predicateType") == "https://slsa.dev/provenance/v1"
    ]
    if not slsa_entries:
        sys.exit("error: npm attestations missing SLSA v1 provenance predicate")

    for entry in slsa_entries:
        bundle = entry.get("bundle") or {}
        dsse = bundle.get("dsseEnvelope") or {}
        if dsse.get("payloadType") != "application/vnd.in-toto+json":
            continue
        payload_b64 = dsse.get("payload")
        sigs = dsse.get("signatures")
        if (
            not isinstance(payload_b64, str)
            or not payload_b64
            or not isinstance(sigs, list)
            or not sigs
            or not all(isinstance(s, dict) and isinstance(s.get("sig"), str) and bool(s["sig"].strip()) for s in sigs)
        ):
            continue
        try:
            stmt = json.loads(base64.b64decode(payload_b64).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            continue
        if (
            not isinstance(stmt, dict)
            or stmt.get("_type") != "https://in-toto.io/Statement/v1"
            or stmt.get("predicateType") != "https://slsa.dev/provenance/v1"
        ):
            continue
        subjects = stmt.get("subject") or []
        expected_purl = f"pkg:npm/%403leaps/termprims@{version}"
        subject_ok = any(
            isinstance(s, dict)
            and s.get("name") == expected_purl
            and (s.get("digest") or {}).get("sha512") == expected_sha512_hex
            for s in subjects
        )
        if not subject_ok:
            continue
        ext_wf = (
            ((stmt.get("predicate") or {}).get("buildDefinition") or {})
            .get("externalParameters", {})
            .get("workflow", {})
        )
        if ext_wf.get("repository") != EXPECTED_REPO_URL or ext_wf.get("path") != EXPECTED_NPM_WORKFLOW:
            continue
        if expected_commit is not None:
            resolved = ((stmt.get("predicate") or {}).get("buildDefinition") or {}).get("resolvedDependencies") or []
            expected_uri_prefix = f"git+{EXPECTED_REPO_URL}"
            commit_ok = any(
                isinstance(d, dict)
                and isinstance(d.get("uri"), str)
                and (
                    d["uri"] == expected_uri_prefix
                    or d["uri"].startswith(expected_uri_prefix + "@")
                    or d["uri"].startswith(expected_uri_prefix + ".git")
                )
                and (d.get("digest") or {}).get("gitCommit") == expected_commit
                for d in resolved
            )
            if not commit_ok:
                continue
        return

    sys.exit(
        "error: npm SLSA v1 provenance DSSE payload did not match expected "
        f"subject sha512, repository ({EXPECTED_REPO_URL}), workflow ({EXPECTED_NPM_WORKFLOW})"
        + (f", or commit ({expected_commit})" if expected_commit else "")
    )


def verify_npm(
    stage: pathlib.Path,
    version: str,
    expect_provenance: bool,
    expected_commit: str | None,
) -> None:
    tgz_name = f"3leaps-termprims-{version}.tgz"
    tgz = stage / tgz_name
    if not tgz.is_file() or tgz.is_symlink():
        sys.exit(f"error: staged npm tarball not found: {tgz}")
    expected_bytes = tgz.read_bytes()
    expected_sha512_digest = hashlib.sha512(expected_bytes).digest()
    expected_sha512_hex = expected_sha512_digest.hex()
    expected_sha512_sri = "sha512-" + base64.b64encode(expected_sha512_digest).decode("ascii")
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
        verify_slsa_statement(att_doc, version, expected_sha512_hex, expected_commit)

    prov_note = "slsa-dsse-bindings-verified" if expect_provenance else "not-checked"
    print(f"[ok] npm @3leaps/termprims@{version} verified (sha256={expected_sha256}, provenance={prov_note})")


def verify_crates(stage: pathlib.Path, version: str) -> None:
    staged_crate = stage / f"termprims-{version}.crate"
    if not staged_crate.is_file() or staged_crate.is_symlink():
        sys.exit(f"error: staged crate archive not found: {staged_crate}")
    expected_bytes = staged_crate.read_bytes()
    expected_sha256 = hashlib.sha256(expected_bytes).hexdigest()

    url = f"https://crates.io/api/v1/crates/termprims/{version}"
    meta = fetch_json(url)
    ver = meta.get("version") or {}
    if ver.get("num") != version or ver.get("yanked") is not False:
        sys.exit(f"error: crates.io termprims@{version} unexpected metadata: {ver}")
    checksum = ver.get("checksum")
    if not isinstance(checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", checksum):
        sys.exit(f"error: crates.io termprims@{version} missing or malformed checksum")
    if checksum != expected_sha256:
        sys.exit(f"error: crates.io checksum {checksum} differs from staged {expected_sha256}")

    download_url = f"https://static.crates.io/crates/termprims/termprims-{version}.crate"
    served = fetch_bytes(download_url)
    if hashlib.sha256(served).hexdigest() != expected_sha256 or served != expected_bytes:
        sys.exit(f"error: crates.io served bytes differ from staged {staged_crate.name}")

    print(f"[ok] crates.io termprims@{version} verified (sha256={expected_sha256}, bytes-matched)")


def main() -> None:
    args = sys.argv[1:]
    expect_provenance = False
    expected_commit: str | None = None
    while args and args[0].startswith("--"):
        flag = args.pop(0)
        if flag == "--expect-provenance":
            expect_provenance = True
        elif flag == "--expected-commit":
            if not args or not re.fullmatch(r"[0-9a-f]{40}", args[0]):
                sys.exit("error: --expected-commit requires a 40-hex commit SHA")
            expected_commit = args.pop(0)
        else:
            sys.exit(f"error: unknown flag {flag!r}")
    if len(args) not in (2, 3):
        sys.exit(
            "usage: release-verify-registries.py [--expect-provenance] [--expected-commit SHA] "
            "STAGE_DIR VERSION [npm|crates|all]"
        )
    stage = pathlib.Path(args[0])
    version = args[1]
    target = args[2] if len(args) == 3 else "all"
    if target in ("npm", "all"):
        verify_npm(stage, version, expect_provenance, expected_commit)
    if target in ("crates", "all"):
        verify_crates(stage, version)
    if target not in ("npm", "crates", "all"):
        sys.exit(f"error: unknown registry target {target!r}")


if __name__ == "__main__":
    main()
