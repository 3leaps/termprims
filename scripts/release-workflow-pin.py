#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Check the reviewed digests and permissions of every workflow.

config/release/release-workflow.sha256 lists every file under
.github/workflows/ and .github/actions/ with its SHA-256 digest. Every
workflow must declare top-level `permissions: {contents: read}` and grant
nothing wider in any job, with the single exception of the environment-gated
`publish-npm` job in `.github/workflows/registry-publish.yml` (which must
trigger on `workflow_dispatch` only and hold `{contents: read, id-token: write}`).

Requires TERMPRIMS_YAMLPRIMS_BIN to name an absolute path to the yamlprims
host CLI (never a PATH lookup).

Usage:
  release-workflow-pin.py check                 working tree (make check)
  release-workflow-pin.py verify-commit COMMIT  git blobs at COMMIT (ceremony)
"""

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys

ENV = "TERMPRIMS_YAMLPRIMS_BIN"
PIN = "config/release/release-workflow.sha256"
WORKFLOWS = ".github/workflows/"
ACTIONS = ".github/actions/"
OIDC_WORKFLOW = ".github/workflows/registry-publish.yml"
OIDC_JOBS = {"publish-npm": "publish-npm"}


def fail(reason: str) -> None:
    raise ValueError(reason)


def resolve_yamlprims() -> str:
    candidate = os.environ.get(ENV, "")
    if not candidate:
        fail(f"{ENV} is required (absolute path to yamlprims CLI)")
    if not os.path.isabs(candidate):
        fail(f"{ENV} must be an absolute path: {candidate!r}")
    resolved = os.path.realpath(candidate)
    if not os.path.isfile(resolved):
        fail(f"{ENV} does not name a regular file: {candidate!r}")
    return resolved


def parse_yaml(binary: str, path: str, raw: bytes) -> object:
    res = subprocess.run(
        [binary, "dump", "--plain", "-"],
        input=raw,
        capture_output=True,
        timeout=30,
    )
    if res.returncode != 0:
        detail = res.stderr.decode("utf-8", "replace").strip()
        fail(f"yamlprims dump failed for {path}: {detail}")
    return json.loads(res.stdout.decode("utf-8"))


def check_permissions(binary: str, path: str, raw: bytes) -> None:
    data = parse_yaml(binary, path, raw)
    if not isinstance(data, dict) or data.get("permissions") != {"contents": "read"}:
        fail(f"{path} must declare top-level permissions: contents: read")
    if path == OIDC_WORKFLOW:
        trigger = data.get("on")
        if not isinstance(trigger, dict) or set(trigger) != {"workflow_dispatch"}:
            fail(f"{path} must trigger on workflow_dispatch only")
    for name, job in (data.get("jobs") or {}).items():
        permissions = job.get("permissions") if isinstance(job, dict) else None
        if permissions is None:
            continue
        if (
            path == OIDC_WORKFLOW
            and name in OIDC_JOBS
            and isinstance(job, dict)
            and job.get("environment") == OIDC_JOBS[name]
            and permissions == {"contents": "read", "id-token": "write"}
        ):
            continue
        if not isinstance(permissions, dict) or any(
            str(value).strip().lower() not in ("read", "none") for value in permissions.values()
        ):
            fail(f"{path}: job {name} grants permissions wider than read")


def read_pin(text: str) -> dict[str, str]:
    pins: dict[str, str] = {}
    for line in text.splitlines():
        match = re.fullmatch(
            r"([0-9a-f]{64})  (\.github/(?:workflows/[A-Za-z0-9._-]+|actions/[A-Za-z0-9._/-]+))",
            line,
        )
        if not match or match.group(2) in pins:
            fail(f"malformed or duplicate pin line: {line!r}")
        pins[match.group(2)] = match.group(1)
    if not pins:
        fail("the workflow pin lists no workflow")
    return pins


def verify(binary: str, files: dict[str, bytes], pin_text: str) -> None:
    pins = read_pin(pin_text)
    if not files:
        fail("no workflows found")
    for path, data in files.items():
        if path not in pins:
            fail(f"{path} is not pinned in {PIN}")
        if hashlib.sha256(data).hexdigest() != pins[path]:
            fail(f"{path} differs from its reviewed digest in {PIN}")
        if path.startswith(WORKFLOWS):
            check_permissions(binary, path, data)
    for path in pins:
        if path not in files:
            fail(f"pinned workflow {path} is missing")


def git(*args: str) -> bytes:
    return subprocess.run(["git", *args], check=True, capture_output=True).stdout


def main() -> None:
    args = sys.argv[1:]
    binary = resolve_yamlprims()
    if args == ["check"]:
        files = {
            p.as_posix(): p.read_bytes()
            for p in sorted(pathlib.Path(WORKFLOWS).iterdir())
            if p.is_file()
        }
        if pathlib.Path(ACTIONS).is_dir():
            files.update(
                {
                    p.as_posix(): p.read_bytes()
                    for p in sorted(pathlib.Path(ACTIONS).rglob("*"))
                    if p.is_file()
                }
            )
        verify(binary, files, pathlib.Path(PIN).read_text(encoding="utf-8"))
    elif len(args) == 2 and args[0] == "verify-commit":
        commit = args[1]
        names = git("ls-tree", "-r", "--name-only", commit, "--", WORKFLOWS, ACTIONS).decode().splitlines()
        files = {n: git("cat-file", "blob", f"{commit}:{n}") for n in names}
        verify(binary, files, git("cat-file", "blob", f"{commit}:{PIN}").decode("utf-8"))
    else:
        fail("usage: release-workflow-pin.py check | verify-commit COMMIT")
    print("[ok] workflow-pin-check (every workflow matches its reviewed digest and permissions)")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError, UnicodeDecodeError, json.JSONDecodeError) as error:
        detail = str(error) if isinstance(error, ValueError) else f"unreadable workflow or pin: {error}"
        sys.exit("error: " + detail)
