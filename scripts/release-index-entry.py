#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Read one version's entry from a sparse registry index.

Usage: release-index-entry.py INDEX_URL CRATE VERSION
Exits 0 (prints cksum) when not yanked; 1 when absent; 3 when yanked; 2 on error.

Enforces HTTPS (with loopback HTTP permitted only outside CI for synthetic
tests), validates resolved IP addresses and every redirect hop without draining
redirect bodies, bounds response size (8 MiB), and enforces one overall
request deadline across DNS, connect, TLS, redirects, and body reads.
"""

import http.client
import ipaddress
import json
import os
import socket
import ssl
import sys
import time
import urllib.parse

MAX_INDEX_BYTES = 8 * 1024 * 1024
MAX_REDIRECTS = 5
READ_CHUNK_BYTES = 65536
REQUEST_TIMEOUT_SEC = 30.0


def is_ci_env() -> bool:
    for key in ("GITHUB_ACTIONS", "CI"):
        val = os.environ.get(key, "").strip().lower()
        if val not in ("", "0", "false"):
            return True
    return False


def is_non_public_ip(host: str) -> bool:
    try:
        addr = ipaddress.ip_address(host.strip("[]"))
    except ValueError:
        return False
    return (
        addr.is_loopback
        or addr.is_private
        or addr.is_link_local
        or addr.is_multicast
        or addr.is_reserved
        or addr.is_unspecified
    )


def validate_url(url: str, *, allow_loopback_http: bool) -> urllib.parse.SplitResult:
    parsed = urllib.parse.urlsplit(url)
    if parsed.username is not None or parsed.password is not None or "@" in parsed.netloc or not parsed.hostname:
        raise ValueError(f"index URL must not contain userinfo or empty host: {url!r}")
    host_l = parsed.hostname.lower()
    if parsed.scheme == "https":
        if host_l == "localhost" or is_non_public_ip(host_l):
            raise ValueError(f"index HTTPS URL must not target loopback or non-public IP: {url!r}")
        _ = parsed.port
        return parsed
    if parsed.scheme == "http":
        port = parsed.port
        if (
            not allow_loopback_http
            or is_ci_env()
            or host_l != "127.0.0.1"
            or port is None
            or f"127.0.0.1:{port}" != parsed.netloc
        ):
            raise ValueError(f"index URL must use HTTPS (no downgrade or non-loopback HTTP): {url!r}")
        return parsed
    raise ValueError(f"unsupported index URL scheme: {url!r}")


def resolve_validated_addrs(host: str, port: int, *, allow_loopback_http: bool) -> list[tuple[int, str]]:
    infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    addrs: list[tuple[int, str]] = []
    seen: set[tuple[int, str]] = set()
    for family, _, _, _, sockaddr in infos:
        ip = sockaddr[0]
        if allow_loopback_http:
            if ip != "127.0.0.1":
                raise ValueError(f"loopback index resolved to non-loopback IP {ip!r}")
        elif is_non_public_ip(ip):
            raise ValueError(f"index host {host!r} resolved to non-public IP {ip!r}")
        key = (family, ip)
        if key not in seen:
            seen.add(key)
            addrs.append(key)
    if not addrs:
        raise ValueError(f"index host {host!r} resolved to no addresses")
    return addrs


def open_pinned_connection(
    scheme: str,
    host: str,
    port: int,
    deadline: float,
    *,
    allow_loopback_http: bool,
) -> http.client.HTTPConnection:
    addrs = resolve_validated_addrs(host, port, allow_loopback_http=allow_loopback_http)
    last_exc: OSError | None = None
    sock: socket.socket | None = None
    for family, ip in addrs:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError("index request exceeded deadline before connect")
        s = socket.socket(family, socket.SOCK_STREAM)
        s.settimeout(rem)
        try:
            s.connect((ip, port))
            sock = s
            break
        except OSError as exc:
            s.close()
            last_exc = exc
    if sock is None:
        raise last_exc or OSError(f"could not connect to {host}:{port}")

    if scheme == "https":
        rem = deadline - time.monotonic()
        if rem <= 0:
            sock.close()
            raise TimeoutError("index request exceeded deadline before TLS handshake")
        sock.settimeout(rem)
        ctx = ssl.create_default_context()
        try:
            tls_sock = ctx.wrap_socket(sock, server_hostname=host)
        except Exception:
            sock.close()
            raise
        conn: http.client.HTTPConnection = http.client.HTTPSConnection(host, port, timeout=rem, context=ctx)
        conn.sock = tls_sock
        return conn

    conn = http.client.HTTPConnection(host, port, timeout=max(0.1, deadline - time.monotonic()))
    conn.sock = sock
    return conn


def fetch_index(url: str, *, max_bytes: int = MAX_INDEX_BYTES, timeout: float = REQUEST_TIMEOUT_SEC) -> tuple[int, bytes]:
    initial = validate_url(url, allow_loopback_http=not is_ci_env())
    allow_loopback_http = initial.scheme == "http" and not is_ci_env()
    deadline = time.monotonic() + timeout
    current_url = url

    for hops in range(MAX_REDIRECTS + 1):
        parsed = validate_url(current_url, allow_loopback_http=allow_loopback_http)
        port = parsed.port or (443 if parsed.scheme == "https" else 80)
        target = parsed.path or "/"
        if parsed.query:
            target = f"{target}?{parsed.query}"
        conn = open_pinned_connection(
            parsed.scheme,
            parsed.hostname or "",
            port,
            deadline,
            allow_loopback_http=allow_loopback_http,
        )
        try:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("index request exceeded deadline")
            if conn.sock is not None:
                conn.sock.settimeout(rem)
            conn.request("GET", target, headers={"User-Agent": "termprims-release-verify/0.1", "Connection": "close"})
            resp = conn.getresponse()
            if resp.status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                if not loc:
                    raise ValueError(f"redirect {resp.status} missing Location header")
                if hops >= MAX_REDIRECTS:
                    raise ValueError(f"too many redirects (> {MAX_REDIRECTS})")
                current_url = urllib.parse.urljoin(current_url, loc)
                # Close immediately without draining any redirect body.
                continue
            if resp.status in (404, 410):
                return resp.status, b""
            if resp.status != 200:
                return resp.status, b""

            chunks: list[bytes] = []
            total = 0
            while True:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise TimeoutError("index response exceeded transfer deadline")
                if conn.sock is not None:
                    conn.sock.settimeout(rem)
                to_read = min(READ_CHUNK_BYTES, max_bytes - total + 1)
                chunk = resp.read1(to_read)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    raise ValueError(f"index response exceeded size limit ({max_bytes} bytes)")
                chunks.append(chunk)
            return 200, b"".join(chunks)
        finally:
            conn.close()
    raise ValueError(f"too many redirects (> {MAX_REDIRECTS})")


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
