#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Source this file, then call resolve_release_decernor. Every caller derives or
# verifies a fingerprint anchor, so the checker comes only from the absolute
# path in TERMPRIMS_DECERNOR_BIN: no unprefixed variable, no working-tree or
# worktree executable, no PATH lookup, and no symlinks.
resolve_release_decernor() {
	local candidate short extended version repo_root
	[[ -n "${TERMPRIMS_DECERNOR_BIN:-}" ]] || {
		echo 'error: TERMPRIMS_DECERNOR_BIN is required (absolute path to decernor >= 0.1.8)' >&2
		return 1
	}
	candidate="$TERMPRIMS_DECERNOR_BIN"
	[[ "$candidate" == /* && -f "$candidate" && ! -L "$candidate" && -x "$candidate" ]] || {
		echo 'error: TERMPRIMS_DECERNOR_BIN must be an absolute executable regular file, not a symlink' >&2
		return 1
	}
	repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
	# Refuse any checker located inside the repository, any linked worktree, or
	# git metadata directory before executing a single byte of it.
	python3 -I - "$candidate" "$repo_root" <<'PY' || return 1
import os
import pathlib
import stat
import subprocess
import sys

candidate_raw, repo_raw = sys.argv[1], sys.argv[2]
st = os.lstat(candidate_raw)
if not stat.S_ISREG(st.st_mode) or (st.st_mode & stat.S_IWOTH):
    raise SystemExit("error: TERMPRIMS_DECERNOR_BIN must be a regular non-world-writable file")
candidate = pathlib.Path(os.path.realpath(candidate_raw))
repo_root = pathlib.Path(os.path.realpath(repo_raw))
forbidden = {repo_root}
res = subprocess.run(
    ["git", "-C", str(repo_root), "worktree", "list", "--porcelain", "-z"],
    capture_output=True,
    check=False,
)
if res.returncode == 0:
    for rec in res.stdout.split(b"\0"):
        if rec.startswith(b"worktree "):
            wt = rec[len(b"worktree ") :]
            if wt:
                forbidden.add(pathlib.Path(os.path.realpath(os.fsdecode(wt))))
for flag in ("--git-dir", "--git-common-dir"):
    gd = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--path-format=absolute", flag],
        capture_output=True,
        check=False,
    )
    if gd.returncode == 0 and gd.stdout.strip():
        forbidden.add(pathlib.Path(os.path.realpath(gd.stdout.decode("utf-8").strip())))

for root in forbidden:
    if candidate == root or root in candidate.parents:
        raise SystemExit("error: TERMPRIMS_DECERNOR_BIN must live outside the repository and its worktrees")
PY
	short="$("$candidate" version)" || return 1
	extended="$("$candidate" version -e)" || return 1
	[[ "$short" =~ ^decernor\ ([0-9]+\.[0-9]+\.[0-9]+)$ ]] || {
		echo 'error: TERMPRIMS_DECERNOR_BIN does not identify as decernor' >&2
		return 1
	}
	version="${BASH_REMATCH[1]}"
	python3 -I - "$version" "$extended" <<'PY' || return 1
import re
import sys
version, extended = sys.argv[1:]
lines = extended.splitlines()
if len(lines) != 6 or not re.fullmatch(r'Version:\s+' + re.escape(version), lines[0]) or any(
    not re.fullmatch(label + r':\s+\S.*', line)
    for label, line in zip(('Commit', 'Build Date', 'Go Version', 'Gofulmen', 'Crucible'), lines[1:])
):
    raise SystemExit('error: invalid decernor extended identity')
if tuple(map(int, version.split('.'))) < (0, 1, 8):
    raise SystemExit('error: decernor >= 0.1.8 required')
PY
	# shellcheck disable=SC2034 # Consumed by scripts sourcing this helper.
	RELEASE_DECERNOR_BIN="$candidate"
}
