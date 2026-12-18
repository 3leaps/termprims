#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Hardened standard-library HTTP client for release verification scripts.

Enforces:
- HTTPS-only transport (except an explicitly scoped loopback origin for local
  offline tests).
- Globally routable unicast destination validation on every request and redirect
  hop, covering literal IPs, DNS-resolved addresses, IPv4-mapped IPv6, CGNAT
  (100.64.0.0/10), RFC 1918, loopback, link-local, multicast, and reserved
  ranges.
- DNS pinning: connections dial only the already-validated IP addresses while
  preserving original hostname Host headers and TLS SNI/certificate validation.
- Non-draining redirect handling capped at MAX_REDIRECTS.
- Single cancellable monotonic deadline enforced across DNS resolution, TCP
  connect, TLS handshake, request headers, response headers, redirects, chunked
  framing, trailers, connection-close responses, and body reads.
- Strict maximum response body byte cap.
"""

from __future__ import annotations

import argparse
import http.client
import ipaddress
import os
import pathlib
import socket
import ssl
import sys
import threading
import time
import urllib.parse

MAX_REDIRECTS = 5
READ_CHUNK_BYTES = 65536
RETRYABLE_HTTP_CODES = frozenset({404, 429, 500, 502, 503, 504})


def is_ci_env() -> bool:
    for key in ("GITHUB_ACTIONS", "CI"):
        val = os.environ.get(key, "").strip().lower()
        if val not in ("", "0", "false"):
            return True
    return False


class HttpStatusError(RuntimeError):
    """Non-200 HTTP status returned within the transfer deadline."""

    def __init__(self, code: int, url: str) -> None:
        super().__init__(f"HTTP {code} for {url}")
        self.code = code
        self.url = url


def parse_origin(url: str) -> tuple[str, str, int]:
    parsed = urllib.parse.urlparse(url)
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if scheme not in ("http", "https") or not host:
        raise ValueError(f"invalid URL origin: {url!r}")
    port = parsed.port if parsed.port is not None else (443 if scheme == "https" else 80)
    return (scheme, host, port)


def loopback_origin_if_allowed(url: str, *, ci: bool) -> tuple[str, str, int] | None:
    """Return a narrowly scoped loopback origin only for non-CI synthetic tests."""
    if ci:
        return None
    parsed = urllib.parse.urlparse(url)
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if scheme != "http" or host != "127.0.0.1":
        return None
    try:
        port = parsed.port
    except ValueError:
        return None
    if port is None or parsed.netloc != f"127.0.0.1:{port}":
        return None
    return ("http", "127.0.0.1", port)


def is_globally_routable_unicast(
    addr: ipaddress.IPv4Address | ipaddress.IPv6Address,
) -> bool:
    eff = (
        addr.ipv4_mapped
        if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None
        else addr
    )
    return (
        eff.is_global
        and not eff.is_multicast
        and not eff.is_private
        and not eff.is_loopback
        and not eff.is_link_local
        and not eff.is_reserved
        and not eff.is_unspecified
    )


def validate_ip_address(
    addr: ipaddress.IPv4Address | ipaddress.IPv6Address,
    *,
    allow_loopback: bool,
    label: str,
) -> None:
    eff = (
        addr.ipv4_mapped
        if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None
        else addr
    )
    if allow_loopback and eff.is_loopback:
        return
    if not is_globally_routable_unicast(addr):
        raise ValueError(f"{label}: disallowed non-global IP destination {addr}")


def validate_url(
    url: str,
    *,
    allow_loopback_origin: tuple[str, str, int] | None,
    label: str,
) -> tuple[urllib.parse.ParseResult, bool]:
    parsed = urllib.parse.urlparse(url)
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if not host:
        raise ValueError(f"{label}: missing host in URL {url!r}")
    if parsed.username is not None or parsed.password is not None or "@" in parsed.netloc:
        raise ValueError(f"{label}: credentials not allowed in URL {url!r}")
    port = parsed.port if parsed.port is not None else (443 if scheme == "https" else 80)
    allow_loopback = allow_loopback_origin is not None and (scheme, host, port) == allow_loopback_origin
    if scheme != "https" and not allow_loopback:
        raise ValueError(f"{label}: disallowed non-HTTPS scheme in URL {url!r}")
    if not allow_loopback and (host == "localhost" or host.endswith(".localhost")):
        raise ValueError(f"{label}: disallowed localhost destination {url!r}")
    try:
        literal = ipaddress.ip_address(host)
    except ValueError:
        literal = None
    if literal is not None:
        validate_ip_address(literal, allow_loopback=allow_loopback, label=label)
    return parsed, allow_loopback


def resolve_and_pin_host(
    host: str,
    port: int,
    *,
    allow_loopback: bool,
    deadline: float,
    label: str,
) -> list[tuple[int, int, int, tuple]]:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError(f"{label}: exceeded overall transfer deadline before DNS resolution")

    try:
        literal = ipaddress.ip_address(host)
    except ValueError:
        literal = None

    if literal is not None:
        validate_ip_address(literal, allow_loopback=allow_loopback, label=label)
        if isinstance(literal, ipaddress.IPv6Address):
            return [(socket.AF_INET6, socket.SOCK_STREAM, 0, (str(literal), port, 0, 0))]
        return [(socket.AF_INET, socket.SOCK_STREAM, 0, (str(literal), port))]

    result: list[tuple] = []
    errors: list[BaseException] = []

    def _lookup() -> None:
        try:
            result.extend(socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM))
        except BaseException as exc:  # noqa: BLE001
            errors.append(exc)

    thread = threading.Thread(target=_lookup, daemon=True)
    thread.start()
    thread.join(timeout=remaining)
    if thread.is_alive() or time.monotonic() >= deadline:
        raise TimeoutError(f"{label}: DNS resolution exceeded overall transfer deadline")
    if errors:
        raise OSError(f"{label}: DNS lookup failed for {host!r}: {errors[0]}")
    if not result:
        raise OSError(f"{label}: DNS lookup returned no addresses for {host!r}")

    pinned: list[tuple[int, int, int, tuple]] = []
    seen: set[tuple] = set()
    for family, socktype, proto, _canon, sockaddr in result:
        ip_text = sockaddr[0].split("%", 1)[0]
        addr = ipaddress.ip_address(ip_text)
        validate_ip_address(addr, allow_loopback=allow_loopback, label=label)
        key = (family, sockaddr)
        if key not in seen:
            seen.add(key)
            pinned.append((family, socktype, proto, sockaddr))
    return pinned


class _DeadlineTracker:
    """Single cancellable monotonic deadline across all sockets in a request."""

    def __init__(self, timeout: float, label: str) -> None:
        self.label = label
        self.deadline = time.monotonic() + timeout
        self.expired = threading.Event()
        self._lock = threading.Lock()
        self._socks: list[socket.socket] = []
        self._timer = threading.Timer(max(0.0, timeout), self._on_expire)
        self._timer.daemon = True
        self._timer.start()

    def _on_expire(self) -> None:
        self.expired.set()
        with self._lock:
            socks = list(self._socks)
        for sock in socks:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def remaining(self) -> float:
        rem = self.deadline - time.monotonic()
        if self.expired.is_set() or rem <= 0:
            raise TimeoutError(f"{self.label}: request exceeded overall transfer deadline")
        return rem

    def check(self) -> None:
        if self.expired.is_set() or time.monotonic() >= self.deadline:
            raise TimeoutError(f"{self.label}: request exceeded overall transfer deadline")

    def register(self, sock: socket.socket) -> None:
        with self._lock:
            self._socks.append(sock)
        if self.expired.is_set() or time.monotonic() >= self.deadline:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            raise TimeoutError(f"{self.label}: request exceeded overall transfer deadline")

    def close(self) -> None:
        self._timer.cancel()
        with self._lock:
            socks = list(self._socks)
            self._socks.clear()
        for sock in socks:
            try:
                sock.close()
            except OSError:
                pass


def _dial_pinned(
    pinned_addrs: list[tuple[int, int, int, tuple]],
    tracker: _DeadlineTracker,
) -> socket.socket:
    last_err: BaseException | None = None
    for family, socktype, proto, sockaddr in pinned_addrs:
        rem = tracker.remaining()
        raw = socket.socket(family, socktype, proto)
        try:
            tracker.register(raw)
            raw.settimeout(rem)
            raw.connect(sockaddr)
            tracker.check()
            return raw
        except BaseException as exc:  # noqa: BLE001
            try:
                raw.close()
            except OSError:
                pass
            if isinstance(exc, TimeoutError) or tracker.expired.is_set() or time.monotonic() >= tracker.deadline:
                raise TimeoutError(f"{tracker.label}: request exceeded overall transfer deadline") from None
            last_err = exc
    if last_err is not None:
        raise last_err
    raise OSError(f"{tracker.label}: unable to connect to any resolved address")


class _PinnedHTTPConnection(http.client.HTTPConnection):
    def __init__(
        self,
        host: str,
        port: int,
        pinned_addrs: list[tuple[int, int, int, tuple]],
        tracker: _DeadlineTracker,
    ) -> None:
        super().__init__(host, port, timeout=tracker.remaining())
        self._pinned_addrs = pinned_addrs
        self._tracker = tracker
        self.raw_sock: socket.socket | None = None

    def connect(self) -> None:
        raw = _dial_pinned(self._pinned_addrs, self._tracker)
        self.raw_sock = raw
        self.sock = raw


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    def __init__(
        self,
        host: str,
        port: int,
        pinned_addrs: list[tuple[int, int, int, tuple]],
        tracker: _DeadlineTracker,
        context: ssl.SSLContext,
    ) -> None:
        super().__init__(host, port, timeout=tracker.remaining(), context=context)
        self._pinned_addrs = pinned_addrs
        self._tracker = tracker
        self._ssl_context = context
        self.raw_sock: socket.socket | None = None

    def connect(self) -> None:
        raw = _dial_pinned(self._pinned_addrs, self._tracker)
        try:
            raw.settimeout(self._tracker.remaining())
            tls_sock = self._ssl_context.wrap_socket(raw, server_hostname=self.host)
            self._tracker.register(tls_sock)
            self._tracker.check()
            self.raw_sock = tls_sock
            self.sock = tls_sock
        except BaseException as exc:  # noqa: BLE001
            try:
                raw.close()
            except OSError:
                pass
            if isinstance(exc, TimeoutError) or self._tracker.expired.is_set() or time.monotonic() >= self._tracker.deadline:
                raise TimeoutError(f"{self._tracker.label}: request exceeded overall transfer deadline") from None
            raise


def http_get_bytes(
    url: str,
    *,
    headers: dict[str, str],
    max_bytes: int,
    timeout: float,
    allow_loopback_origin: tuple[str, str, int] | None = None,
    label: str = "request",
) -> bytes:
    """GET url with redirect/IP pinning, byte caps, and a single cancellable deadline."""
    if timeout <= 0:
        raise ValueError(f"{label}: timeout must be positive")
    if max_bytes < 0:
        raise ValueError(f"{label}: max_bytes must be non-negative")
    tracker = _DeadlineTracker(timeout, label)
    ssl_ctx = ssl.create_default_context()
    current_url = url
    try:
        for hop in range(MAX_REDIRECTS + 1):
            tracker.check()
            hop_label = label if hop == 0 else f"{label} redirect"
            parsed, allow_loopback = validate_url(
                current_url,
                allow_loopback_origin=allow_loopback_origin,
                label=hop_label,
            )
            scheme = parsed.scheme.lower()
            host = parsed.hostname or ""
            port = parsed.port if parsed.port is not None else (443 if scheme == "https" else 80)
            target = parsed.path or "/"
            if parsed.query:
                target = f"{target}?{parsed.query}"

            pinned = resolve_and_pin_host(
                host,
                port,
                allow_loopback=allow_loopback,
                deadline=tracker.deadline,
                label=hop_label,
            )

            conn: _PinnedHTTPConnection | _PinnedHTTPSConnection
            if scheme == "https":
                conn = _PinnedHTTPSConnection(host, port, pinned, tracker, ssl_ctx)
            else:
                conn = _PinnedHTTPConnection(host, port, pinned, tracker)

            resp: http.client.HTTPResponse | None = None
            try:
                conn.connect()
                sock_ref = conn.raw_sock
                if sock_ref is not None:
                    sock_ref.settimeout(tracker.remaining())
                conn.putrequest("GET", target)
                req_headers = dict(headers)
                req_headers.setdefault("Connection", "close")
                for key, value in req_headers.items():
                    conn.putheader(key, value)
                conn.endheaders()
                if sock_ref is not None:
                    sock_ref.settimeout(tracker.remaining())
                resp = conn.getresponse()
                tracker.check()

                if resp.status in (301, 302, 303, 307, 308):
                    location = resp.getheader("Location")
                    conn.close()
                    if hop >= MAX_REDIRECTS:
                        raise ValueError(f"{label}: too many redirects (limit {MAX_REDIRECTS})")
                    if not location:
                        raise ValueError(f"{label}: redirect missing Location header")
                    current_url = urllib.parse.urljoin(current_url, location)
                    continue

                if resp.status != 200:
                    code = resp.status
                    conn.close()
                    raise HttpStatusError(code, current_url)

                content_length = resp.getheader("Content-Length")
                if content_length is not None:
                    try:
                        declared = int(content_length.strip())
                    except ValueError:
                        declared = -1
                    if declared > max_bytes:
                        conn.close()
                        raise ValueError(
                            f"{label}: response Content-Length {declared} exceeded size limit {max_bytes}"
                        )

                buf = bytearray()
                while not resp.isclosed():
                    rem = tracker.remaining()
                    if sock_ref is not None and sock_ref.fileno() != -1:
                        sock_ref.settimeout(rem)
                    to_read = min(READ_CHUNK_BYTES, max_bytes + 1 - len(buf))
                    chunk = resp.read1(to_read)
                    tracker.check()
                    if not chunk:
                        break
                    buf.extend(chunk)
                    if len(buf) > max_bytes:
                        conn.close()
                        raise ValueError(
                            f"{label}: response exceeded size limit {max_bytes} bytes"
                        )
                    if resp.isclosed():
                        break
                tracker.check()
                if not resp.chunked and resp.length is not None and resp.length > 0:
                    raise http.client.IncompleteRead(bytes(buf), resp.length)
                return bytes(buf)
            except (OSError, http.client.HTTPException):
                if tracker.expired.is_set() or time.monotonic() >= tracker.deadline:
                    raise TimeoutError(f"{label}: request exceeded overall transfer deadline") from None
                raise
            finally:
                if resp is not None:
                    try:
                        resp.close()
                    except OSError:
                        pass
                try:
                    conn.close()
                except OSError:
                    pass
        raise ValueError(f"{label}: too many redirects (limit {MAX_REDIRECTS})")
    finally:
        tracker.close()


def _cli_main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Hardened bounded HTTP/HTTPS file downloader")
    parser.add_argument("--url", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--max-bytes", type=int, required=True)
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--attempts", type=int, default=4)
    parser.add_argument("--sleep", type=float, default=5.0)
    parser.add_argument("--label", default="download")
    args = parser.parse_args(argv)

    if args.attempts < 1:
        print(f"error: {args.label}: --attempts must be >= 1", file=sys.stderr)
        return 2
    if args.sleep < 0:
        print(f"error: {args.label}: --sleep must be >= 0", file=sys.stderr)
        return 2
    out_path = pathlib.Path(args.output)
    if out_path.is_symlink() or out_path.exists():
        print(f"error: {args.label}: output path already exists or is a symlink: {out_path}", file=sys.stderr)
        return 2

    loopback_origin = loopback_origin_if_allowed(args.url, ci=is_ci_env())
    headers = {"User-Agent": "termprims-release-verify/0.1"}
    last_err = ""
    data: bytes | None = None
    for attempt in range(1, args.attempts + 1):
        try:
            data = http_get_bytes(
                args.url,
                headers=headers,
                max_bytes=args.max_bytes,
                timeout=args.timeout,
                allow_loopback_origin=loopback_origin,
                label=args.label,
            )
            break
        except HttpStatusError as err:
            last_err = f"HTTP {err.code}"
            if err.code in RETRYABLE_HTTP_CODES and attempt < args.attempts:
                time.sleep(args.sleep)
                continue
            print(f"error: {args.label}: {last_err}", file=sys.stderr)
            return 1
        except ValueError as err:
            print(f"error: {err}", file=sys.stderr)
            return 1
        except (TimeoutError, OSError, http.client.HTTPException) as err:
            last_err = str(err)
            if attempt < args.attempts:
                time.sleep(args.sleep)
                continue
            print(f"error: {args.label}: {last_err}", file=sys.stderr)
            return 1

    if data is None:
        print(f"error: {args.label}: {last_err}", file=sys.stderr)
        return 1

    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    fd = os.open(str(out_path), flags, 0o600)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
    except BaseException:
        try:
            out_path.unlink()
        except OSError:
            pass
        raise
    return 0


if __name__ == "__main__":
    sys.exit(_cli_main(sys.argv[1:]))
