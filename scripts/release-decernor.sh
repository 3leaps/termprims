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
	# git metadata directory (using filesystem identity os.path.samefile so
	# case-insensitive volumes cannot bypass the check) before executing it.
	# Fail closed if repository worktree/git-dir enumeration fails.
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


def same_or_within(path: pathlib.Path, target: pathlib.Path) -> bool:
    p_low = str(path).lower().rstrip("/")
    t_low = str(target).lower().rstrip("/")
    if p_low == t_low or p_low.startswith(t_low + "/"):
        return True
    for cur in (path, *path.parents):
        try:
            if target.exists() and cur.exists() and os.path.samefile(cur, target):
                return True
        except OSError:
            continue
    return False


forbidden = {repo_root}
try:
    res = subprocess.run(
        ["git", "-C", str(repo_root), "worktree", "list", "--porcelain", "-z"],
        capture_output=True,
        check=True,
    )
except (OSError, subprocess.CalledProcessError) as exc:
    raise SystemExit(f"error: failed to enumerate repository worktrees: {exc}") from None

found_wt = False
for rec in res.stdout.split(b"\0"):
    if rec.startswith(b"worktree "):
        wt = rec[len(b"worktree ") :]
        if not wt:
            raise SystemExit("error: empty worktree entry from git worktree list")
        found_wt = True
        forbidden.add(pathlib.Path(os.path.realpath(os.fsdecode(wt))))
if not found_wt:
    raise SystemExit("error: no repository worktrees reported by git worktree list")

for flag in ("--git-dir", "--git-common-dir"):
    try:
        gd = subprocess.run(
            ["git", "-C", str(repo_root), "rev-parse", "--path-format=absolute", flag],
            capture_output=True,
            check=True,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"error: failed to resolve repository {flag}: {exc}") from None
    raw_dir = gd.stdout.decode("utf-8").strip()
    if not raw_dir:
        raise SystemExit(f"error: empty repository {flag}")
    forbidden.add(pathlib.Path(os.path.realpath(raw_dir)))

for root in forbidden:
    if same_or_within(candidate, root):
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
