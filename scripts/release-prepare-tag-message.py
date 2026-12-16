#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Prepare the per-tag annotation message outside the repository, never clobbering.

One file per release tag in TERMPRIMS_TAG_MESSAGE_DIR, named after the tag with
"/" replaced by "__" and a ".txt" suffix. A new file holds the required subject
and placeholders; the maintainer completes it, and `--validate-message` (used by
the tag scripts) refuses a file that still has a placeholder or invalid footer.

Also supports `--validate-commit-footer REF` to verify that a commit message
ends with the canonical 3-line attribution footer (Role / Co-authored-by /
Committer-of-Record: @3leapsdave).
"""

import os
import re
import subprocess
import sys
from pathlib import Path

CANONICAL_ROLES = frozenset(
    {
        "advisor",
        "analyst",
        "creative",
        "cxotech",
        "dataeng",
        "delegate",
        "devlead",
        "devrev",
        "devsecops",
        "dispatch",
        "entarch",
        "infoarch",
        "mediaeng",
        "prodmktg",
        "projectmgr",
        "releng",
        "secops",
        "secrev",
        "strategist",
        "uxdev",
        "watcher",
    }
)

FOOTER = re.compile(
    r"(?:^|\n\n)"
    r"Role: (?P<role>[a-z][a-z0-9-]*)\n"
    r"Co-[Aa]uthored-[Bb]y: .+ <noreply@3leaps\.net>\n"
    r"Committer-of-Record: @3leapsdave\n$"
)
PLACEHOLDER = re.compile(r"<(?:[A-Z][A-Z -]*|model|interface[^<>]*|role)>")


def fail(reason: str) -> None:
    raise ValueError(reason)


def subject_for(tag: str, version: str) -> str:
    return f"Release {version}" if tag == f"v{version}" else tag


def validate_footer(message: str) -> None:
    match = FOOTER.search(message)
    if not match:
        fail("message must end with the complete three-line attribution footer")
    role = match.group("role")
    if role not in CANONICAL_ROLES:
        fail(f"Role: {role!r} is not a canonical crucible role slug")


def validate_message(data: bytes, subject: str | None = None) -> str:
    try:
        message = data.decode("utf-8")
    except UnicodeError:
        fail("tag message must be UTF-8")
    if (
        not data
        or b"\x00" in data
        or b"\r" in data
        or not data.endswith(b"\n")
        or data.endswith(b"\n\n")
        or any(line.rstrip(b" \t") != line for line in data.splitlines())
    ):
        fail(
            "tag message needs one final newline and no CR, NUL or trailing whitespace"
        )
    if PLACEHOLDER.search(message):
        fail("tag message still contains a placeholder")
    validate_footer(message)
    if subject is not None and message.split("\n", 1)[0] != subject:
        fail(f"tag message subject must be {subject!r}")
    return message


def validate_commit_footer(ref: str) -> None:
    res = subprocess.run(
        ["git", "log", "-1", "--format=%B", ref],
        capture_output=True,
        check=True,
    )
    body = res.stdout.decode("utf-8", errors="strict")
    # git log -1 --format=%B appends one trailing newline; normalize to exact single LF.
    normalized = body.rstrip("\r\n") + "\n"
    if "\r" in normalized:
        fail(f"commit {ref} message contains CR characters")
    if PLACEHOLDER.search(normalized):
        fail(f"commit {ref} message contains an unfilled placeholder")
    validate_footer(normalized)


def tag_set(version: str) -> list[str]:
    """The fixed release tag set: the canonical vX.Y.Z tag."""
    return [f"v{version}"]


def message_dir(root: Path, tag: str) -> Path:
    raw = os.environ.get("TERMPRIMS_TAG_MESSAGE_DIR", "")
    directory = Path(raw)
    if (
        not raw
        or not directory.is_absolute()
        or ".." in directory.parts
        or directory.name != tag
    ):
        fail(
            "TERMPRIMS_TAG_MESSAGE_DIR must be an absolute directory ending in the release tag"
        )
    if directory.is_symlink():
        fail("TERMPRIMS_TAG_MESSAGE_DIR may not be a symlink")
    resolved = directory.resolve(strict=False)
    if resolved == root or root in resolved.parents:
        fail("TERMPRIMS_TAG_MESSAGE_DIR must be outside the repository")
    if resolved.name != tag:
        fail("TERMPRIMS_TAG_MESSAGE_DIR must resolve to a directory named for the release tag")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or not directory.is_dir():
        fail("TERMPRIMS_TAG_MESSAGE_DIR must be a real directory")
    return directory


def prepare() -> None:
    root = Path(__file__).resolve().parent.parent
    version = (root / "VERSION").read_text(encoding="utf-8").strip()
    release_tag = os.environ.get("TERMPRIMS_RELEASE_TAG", "")
    if release_tag != f"v{version}":
        fail("TERMPRIMS_RELEASE_TAG must match VERSION")
    directory = message_dir(root, release_tag)
    for tag in tag_set(version):
        file = directory / f"{tag.replace('/', '__')}.txt"
        skeleton = (
            f"{subject_for(tag, version)}\n\n"
            "<SUMMARY OF THE RELEASE>\n\n"
            "Role: <role>\n"
            "Co-authored-by: <model> <noreply@3leaps.net>\n"
            "Committer-of-Record: @3leapsdave\n"
        ).encode("utf-8")
        try:
            descriptor = os.open(
                file, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600
            )
        except FileExistsError:
            state = "preserved"
        else:
            with os.fdopen(descriptor, "wb") as output:
                output.write(skeleton)
            state = "created"
        if file.is_symlink() or not file.is_file():
            fail(f"{file.name} must be a regular file")
        try:
            validate_message(file.read_bytes(), subject_for(tag, version))
            status = "complete"
        except ValueError as error:
            status = f"incomplete: {error}"
        print(
            f"[{'ok' if status == 'complete' else '..'}] {state} {file.name} ({status})"
        )


def main() -> None:
    args = sys.argv[1:]
    if len(args) in (2, 3) and args[0] == "--validate-message":
        subject = args[2] if len(args) == 3 else None
        validate_message(Path(args[1]).read_bytes(), subject)
    elif len(args) == 2 and args[0] == "--validate-commit-footer":
        validate_commit_footer(args[1])
    elif not args:
        prepare()
    else:
        fail(
            "usage: release-prepare-tag-message.py "
            "[--validate-message FILE [SUBJECT] | --validate-commit-footer REF]"
        )


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        detail = (
            str(error)
            if isinstance(error, ValueError)
            else "unable to prepare or validate tag message"
        )
        print(f"error: {detail}", file=sys.stderr)
        sys.exit(1)
