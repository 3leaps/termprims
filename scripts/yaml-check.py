#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Validate repository and workflow YAML using the yamlprims host CLI.

Requires TERMPRIMS_YAMLPRIMS_BIN to name an absolute non-symlink path to the
yamlprims binary (never a PATH lookup). Runs `yamlprims check --lint-yaml11` on
all repository YAML files (.github/workflows/*, .fulmen/repo.yaml,
.goneat/*.yaml, .yamlfmt, .yamllint) and verifies through
`yamlprims dump --plain -` that every workflow under .github/workflows/
declares top-level `permissions: {contents: read}` and no job grants wider
permissions except the environment-gated `publish-npm` job in
`.github/workflows/registry-publish.yml`.
"""

import glob
import json
import os
import subprocess
import sys

ENV = "TERMPRIMS_YAMLPRIMS_BIN"
OIDC_WORKFLOW = ".github/workflows/registry-publish.yml"
OIDC_JOBS = {"publish-npm": "publish-npm"}


def resolve_bin() -> str:
    candidate = os.environ.get(ENV, "")
    if not candidate:
        sys.exit(f"error: {ENV} is required (absolute path to yamlprims CLI)")
    if not os.path.isabs(candidate):
        sys.exit(f"error: {ENV} must be an absolute path: {candidate!r}")
    if os.path.islink(candidate) or not os.path.isfile(candidate):
        sys.exit(f"error: {ENV} must name an executable regular file, not a symlink: {candidate!r}")
    return candidate


def main() -> None:
    binary = resolve_bin()
    workflows = sorted(glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml"))
    yaml_files = [*workflows]
    for extra in (".fulmen/repo.yaml", ".yamlfmt", ".yamllint"):
        if os.path.isfile(extra):
            yaml_files.append(extra)
    yaml_files.extend(sorted(glob.glob(".goneat/*.yml") + glob.glob(".goneat/*.yaml")))
    if not yaml_files:
        sys.exit("error: no YAML files found to validate")

    res = subprocess.run(
        [binary, "check", "--lint-yaml11", "--", *yaml_files],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode != 0:
        sys.stderr.write(res.stderr or res.stdout)
        sys.exit(f"error: yamlprims check failed (exit {res.returncode})")

    for wf in workflows:
        with open(wf, "rb") as fh:
            raw = fh.read()
        dump = subprocess.run(
            [binary, "dump", "--plain", "-"],
            input=raw,
            capture_output=True,
            timeout=30,
        )
        if dump.returncode != 0:
            sys.stderr.write(dump.stderr.decode("utf-8", "replace"))
            sys.exit(f"error: yamlprims dump failed for {wf}")
        data = json.loads(dump.stdout.decode("utf-8"))
        if not isinstance(data, dict) or data.get("permissions") != {"contents": "read"}:
            sys.exit(f"error: {wf} must declare top-level permissions: contents: read")
        if wf == OIDC_WORKFLOW:
            trigger = data.get("on")
            if not isinstance(trigger, dict) or set(trigger) != {"workflow_dispatch"}:
                sys.exit(f"error: {wf} must trigger on workflow_dispatch only")
        for job_name, job in (data.get("jobs") or {}).items():
            perms = job.get("permissions") if isinstance(job, dict) else None
            if perms is None:
                continue
            if (
                wf == OIDC_WORKFLOW
                and job_name in OIDC_JOBS
                and isinstance(job, dict)
                and job.get("environment") == OIDC_JOBS[job_name]
                and perms == {"contents": "read", "id-token": "write"}
            ):
                continue
            if not isinstance(perms, dict) or any(
                str(v).strip().lower() not in ("read", "none") for v in perms.values()
            ):
                sys.exit(f"error: {wf}: job {job_name} grants permissions wider than read")

    print(f"[ok] yaml-check ({len(yaml_files)} file(s), {len(workflows)} workflow(s))")


if __name__ == "__main__":
    main()
