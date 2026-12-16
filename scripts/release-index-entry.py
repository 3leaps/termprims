#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Read one version's entry from a sparse registry index.

Usage: release-index-entry.py INDEX_URL CRATE VERSION
Exits 0 (prints cksum) when not yanked; 1 when absent; 3 when yanked; 2 on error.

Delegates transport to release_http.py for HTTPS enforcement, globally routable
unicast IP validation, DNS pinning with TLS SNI, non-draining redirect bounds,
response byte caps, and a single cancellable end-to-end deadline.
"""

from __future__ import annotations

import http.client
import json
import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import release_http  # noqa: E402

MAX_INDEX_BYTES = 8 * 1024 * 1024
REQUEST_TIMEOUT_SEC = 30.0


def is_ci_env() -> bool:
    for key in ("GITHUB_ACTIONS", "CI"):
        val = os.environ.get(key, "").strip().lower()
        if val not in ("", "0", "false"):
            return True
    return False


def fetch_index(
    url: str,
    *,
    max_bytes: int = MAX_INDEX_BYTES,
    timeout: float = REQUEST_TIMEOUT_SEC,
) -> tuple[int, bytes]:
    loopback_origin = release_http.loopback_origin_if_allowed(url, ci=is_ci_env())
    try:
        raw = release_http.http_get_bytes(
            url,
            headers={"User-Agent": "termprims-release-verify/0.1"},
            max_bytes=max_bytes,
            timeout=timeout,
            allow_loopback_origin=loopback_origin,
            label="index",
        )
        return 200, raw
    except release_http.HttpStatusError as err:
        return err.code, b""


def index_path(name: str) -> str:
    name = name.lower()
    if len(name) <= 2:
        return f"{len(name)}/{name}"
    if len(name) == 3:
        return f"3/{name[0]}/{name}"
    return f"{name[:2]}/{name[2:4]}/{name}"


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: release-index-entry.py INDEX_URL CRATE VERSION", file=sys.stderr)
        return 2
    base, crate, version = sys.argv[1:]
    base = base.removeprefix("sparse+").rstrip("/") + "/"
    max_bytes = int(os.environ.get("TERMPRIMS_INDEX_MAX_BYTES", str(MAX_INDEX_BYTES)))
    timeout = float(os.environ.get("TERMPRIMS_INDEX_TIMEOUT", str(REQUEST_TIMEOUT_SEC)))
    try:
        status, raw = fetch_index(base + index_path(crate), max_bytes=max_bytes, timeout=timeout)
    except (ValueError, OSError, TimeoutError, http.client.HTTPException) as error:
        print(f"error: index request failed: {error}", file=sys.stderr)
        return 2
    if status in (404, 410):
        return 1
    if status != 200:
        print(f"error: index request failed: HTTP {status}", file=sys.stderr)
        return 2
    try:
        body = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        print(f"error: index request failed: {error}", file=sys.stderr)
        return 2
    found = None
    for line in body.splitlines():
        if not line.strip():
            continue
        entry = json.loads(line)
        if (
            not isinstance(entry, dict)
            or not isinstance(entry.get("name"), str)
            or not isinstance(entry.get("vers"), str)
        ):
            raise ValueError("an index line is not a version entry")
        if entry["name"].lower() == crate.lower() and entry["vers"] == version:
            if not isinstance(entry.get("cksum"), str):
                raise ValueError("cksum is not a string")
            found = entry
    if found is None:
        return 1
    if found.get("yanked"):
        print("yanked", file=sys.stderr)
        return 3
    print(found["cksum"])
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError) as error:
        print(f"error: malformed index entry: {error}", file=sys.stderr)
        sys.exit(2)
