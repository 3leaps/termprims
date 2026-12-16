#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic tests for Cargo credential provider, crate record check, sparse index reader, and publish guardrails.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

# 1. release-cargo-provider.py approves exact match and refuses mismatch / wrong op / leaks nothing.
cat >"$fixture_dir/approval.json" <<'EOF'
{"index-url":"sparse+https://index.crates.io/","name":"termprims","vers":"0.1.2","cksum":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
EOF
printf 'super-secret-test-token\n' >"$fixture_dir/token.txt"

out="$(
	TERMPRIMS_CARGO_APPROVAL="$fixture_dir/approval.json" \
		TERMPRIMS_CARGO_TOKEN_FILE="$fixture_dir/token.txt" \
		TERMPRIMS_CARGO_PROVIDER_LOG="$fixture_dir/provider.log" \
		python3 -I -B "$root/scripts/release-cargo-provider.py" --cargo-plugin <<'EOF'
{"v":1,"kind":"get","operation":"read","registry":{"index-url":"sparse+https://index.crates.io/"}}
{"v":1,"kind":"get","operation":"publish","name":"termprims","vers":"0.1.2","cksum":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","registry":{"index-url":"sparse+https://index.crates.io/"}}
{"v":1,"kind":"get","operation":"publish","name":"termprims","vers":"0.1.2","cksum":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","registry":{"index-url":"sparse+https://index.crates.io/"}}
{"v":1,"kind":"get","operation":"yank","name":"termprims","vers":"0.1.2","registry":{"index-url":"sparse+https://index.crates.io/"}}
EOF
)"
python3 -I - "$out" "$fixture_dir/provider.log" <<'PY'
import json, pathlib, sys
lines = [json.loads(l) for l in sys.argv[1].splitlines() if l.strip()]
assert lines[0] == {"v": [1]}, lines[0]
assert lines[1]["Ok"]["token"] == "termprims-read-placeholder-not-a-credential", lines[1]
assert lines[2]["Ok"]["token"] == "super-secret-test-token", lines[2]
assert "Err" in lines[3], lines[3]
assert "Err" in lines[4], lines[4]
assert "super-secret-test-token" not in pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
PY

# 2. release-crate-record.py validates exact digest and rejects tampered record or archive.
printf 'crate-archive-bytes' >"$fixture_dir/termprims-0.1.2.crate"
digest="$(python3 -I -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$fixture_dir/termprims-0.1.2.crate")"
cat >"$fixture_dir/termprims.identity.json" <<EOF
{"format":"termprims-crate-verification/v0","repository":"3leaps/termprims","tag":"v0.1.2","object":"1111111111111111111111111111111111111111","commit":"2222222222222222222222222222222222222222","crate":"termprims","version":"0.1.2","cargo":"cargo 1.88.0","registry":"crates-io","sha256":"$digest","run_id":"100","run_attempt":"1"}
EOF
got="$(python3 -I -B "$root/scripts/release-crate-record.py" check "$fixture_dir/termprims.identity.json" "$fixture_dir/termprims-0.1.2.crate" \
	--tag v0.1.2 --object 1111111111111111111111111111111111111111 --commit 2222222222222222222222222222222222222222 \
	--crate termprims --version 0.1.2 --registry crates-io)"
[[ "$got" == "$digest" ]]

expect_fail_with 'differs from this release' \
	python3 -I -B "$root/scripts/release-crate-record.py" check "$fixture_dir/termprims.identity.json" "$fixture_dir/termprims-0.1.2.crate" \
	--tag v0.1.2 --object 1111111111111111111111111111111111111111 --commit 3333333333333333333333333333333333333333 \
	--crate termprims --version 0.1.2 --registry crates-io

# 3. release-index-entry.py exit codes (0 present, 1 absent, 3 yanked).
python3 -I - "$root/scripts/release-index-entry.py" "$fixture_dir" <<'PY'
import http.server
import json
import subprocess
import sys
import threading

script = sys.argv[1]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        if self.path == "/te/rm/termprims":
            lines = [
                json.dumps({"name": "termprims", "vers": "0.1.1", "cksum": "a" * 64, "yanked": False}),
                json.dumps({"name": "termprims", "vers": "0.1.0", "cksum": "b" * 64, "yanked": False}),
                json.dumps({"name": "termprims", "vers": "0.1.0", "cksum": "b" * 64, "yanked": True}),
            ]
            body = ("\n".join(lines) + "\n").encode("utf-8")
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/ev/il/evilredir":
            self.send_response(302)
            self.send_header("Location", "http://example.com/downgrade")
            self.end_headers()
        elif self.path == "/lo/op/loopredir":
            self.send_response(302)
            self.send_header("Location", "/lo/op/loopredir")
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
try:
    import os
    base = f"sparse+http://127.0.0.1:{srv.server_address[1]}/"
    clean_env = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS")}
    r0 = subprocess.run(["python3", "-I", "-B", script, base, "termprims", "0.1.1"], env=clean_env, capture_output=True, text=True)
    assert r0.returncode == 0 and r0.stdout.strip() == "a" * 64, (r0.returncode, r0.stdout, r0.stderr)
    r_ci = subprocess.run(["python3", "-I", "-B", script, base, "termprims", "0.1.1"], env=dict(clean_env, CI="true"), capture_output=True, text=True)
    assert r_ci.returncode == 2 and "HTTPS" in r_ci.stderr, (r_ci.returncode, r_ci.stderr)
    r1 = subprocess.run(["python3", "-I", "-B", script, base, "termprims", "0.1.2"], env=clean_env, capture_output=True, text=True)
    assert r1.returncode == 1, r1.returncode
    r3 = subprocess.run(["python3", "-I", "-B", script, base, "termprims", "0.1.0"], env=clean_env, capture_output=True, text=True)
    assert r3.returncode == 3, r3.returncode
    r_redir = subprocess.run(["python3", "-I", "-B", script, base, "evilredir", "0.1.0"], env=clean_env, capture_output=True, text=True)
    assert r_redir.returncode == 2 and "HTTPS" in r_redir.stderr, (r_redir.returncode, r_redir.stderr)
    r_loop = subprocess.run(["python3", "-I", "-B", script, base, "loopredir", "0.1.0"], env=clean_env, capture_output=True, text=True)
    assert r_loop.returncode == 2 and "too many redirects" in r_loop.stderr, (r_loop.returncode, r_loop.stderr)
    r_big = subprocess.run(
        ["python3", "-I", "-B", script, base, "termprims", "0.1.1"],
        env=dict(clean_env, TERMPRIMS_INDEX_MAX_BYTES="64"),
        capture_output=True,
        text=True,
    )
    assert r_big.returncode == 2 and "exceeded size limit" in r_big.stderr, (r_big.returncode, r_big.stderr)
    # CGNAT non-global destination rejected.
    r_cgnat = subprocess.run(
        ["python3", "-I", "-B", script, "sparse+https://100.64.0.1/", "termprims", "0.1.1"],
        env=clean_env,
        capture_output=True,
        text=True,
    )
    assert r_cgnat.returncode == 2 and "non-global" in r_cgnat.stderr, (r_cgnat.returncode, r_cgnat.stderr)
    # Trickling headers bounded by overall deadline in release-index-entry.py.
    import socket, time
    trickle_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    trickle_srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    trickle_srv.bind(("127.0.0.1", 0))
    trickle_srv.listen(4)
    tport = trickle_srv.getsockname()[1]

    def _serve_trickle():
        try:
            c, _ = trickle_srv.accept()
            try:
                c.recv(4096)
                c.sendall(b"HTTP/1.1 404 Not Found\r\n")
                for i in range(40):
                    c.sendall(f"X-H{i}: v\r\n".encode())
                    time.sleep(0.03)
                c.sendall(b"\r\n")
            except OSError:
                pass
            finally:
                try:
                    c.close()
                except OSError:
                    pass
        finally:
            trickle_srv.close()

    threading.Thread(target=_serve_trickle, daemon=True).start()
    t0 = time.monotonic()
    r_slow = subprocess.run(
        ["python3", "-I", "-B", script, f"sparse+http://127.0.0.1:{tport}/", "termprims", "0.1.1"],
        env=dict(clean_env, TERMPRIMS_INDEX_TIMEOUT="0.15"),
        capture_output=True,
        text=True,
    )
    elapsed = time.monotonic() - t0
    assert r_slow.returncode == 2 and "deadline" in r_slow.stderr.lower() and elapsed < 0.8, (
        r_slow.returncode,
        elapsed,
        r_slow.stderr,
    )

    # Valid nonempty Content-Length + Connection: close responses succeed for HTTP/1.0 and HTTP/1.1
    # in both release-index-entry.py and release_http.py CLI downloader.
    import pathlib
    work_dir = pathlib.Path(sys.argv[2])
    http_cli = str(pathlib.Path(script).parent / "release_http.py")
    for proto in ("HTTP/1.0", "HTTP/1.1"):
        idx_line = json.dumps({"name": "termprims", "vers": "0.1.1", "cksum": "c" * 64, "yanked": False}).encode("utf-8") + b"\n"
        cl_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        cl_srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        cl_srv.bind(("127.0.0.1", 0))
        cl_srv.listen(4)
        cl_port = cl_srv.getsockname()[1]

        def _serve_cl_pair(s=cl_srv, p=proto, body=idx_line):
            try:
                for _ in range(2):
                    c, _ = s.accept()
                    try:
                        c.recv(4096)
                        c.sendall(
                            f"{p} 200 OK\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode("ascii")
                            + body
                        )
                    finally:
                        c.close()
            finally:
                s.close()

        threading.Thread(target=_serve_cl_pair, daemon=True).start()
        r_idx = subprocess.run(
            ["python3", "-I", "-B", script, f"sparse+http://127.0.0.1:{cl_port}/", "termprims", "0.1.1"],
            env=clean_env,
            capture_output=True,
            text=True,
        )
        assert r_idx.returncode == 0 and r_idx.stdout.strip() == "c" * 64, (proto, r_idx.returncode, r_idx.stdout, r_idx.stderr)
        out_file = work_dir / f"dl-{proto.replace('/', '-')}.bin"
        r_dl = subprocess.run(
            [
                "python3", "-I", "-B", http_cli,
                "--url", f"http://127.0.0.1:{cl_port}/crate.bin",
                "--output", str(out_file),
                "--max-bytes", str(len(idx_line)),
                "--timeout", "2",
                "--attempts", "1",
                "--sleep", "0",
            ],
            env=clean_env,
            capture_output=True,
            text=True,
        )
        assert r_dl.returncode == 0 and out_file.read_bytes() == idx_line, (proto, r_dl.returncode, r_dl.stderr)

    # release_http.py CLI rejects HTTP downgrade, CGNAT, and oversize responses.
    r_cli_http = subprocess.run(
        ["python3", "-I", "-B", http_cli, "--url", "http://example.com/x.crate", "--output", str(work_dir / "bad1.bin"), "--max-bytes", "1024", "--attempts", "1", "--sleep", "0"],
        env=clean_env,
        capture_output=True,
        text=True,
    )
    assert r_cli_http.returncode != 0 and "HTTPS" in r_cli_http.stderr, r_cli_http.stderr
    r_cli_cgnat = subprocess.run(
        ["python3", "-I", "-B", http_cli, "--url", "https://100.64.0.1/x.crate", "--output", str(work_dir / "bad2.bin"), "--max-bytes", "1024", "--attempts", "1", "--sleep", "0"],
        env=clean_env,
        capture_output=True,
        text=True,
    )
    assert r_cli_cgnat.returncode != 0 and "non-global" in r_cli_cgnat.stderr, r_cli_cgnat.stderr
    r_cli_big = subprocess.run(
        ["python3", "-I", "-B", http_cli, "--url", f"http://127.0.0.1:{srv.server_address[1]}/te/rm/termprims", "--output", str(work_dir / "bad3.bin"), "--max-bytes", "32", "--attempts", "1", "--sleep", "0"],
        env=clean_env,
        capture_output=True,
        text=True,
    )
    assert r_cli_big.returncode != 0 and "exceeded size limit" in r_cli_big.stderr, r_cli_big.stderr

    # Truncated Content-Length responses fail as transport error (never exit 1 / partial save)
    # for both HTTP/1.0 and HTTP/1.1 across release-index-entry.py and release_http.py CLI.
    for proto in ("HTTP/1.0", "HTTP/1.1"):
        trunc_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        trunc_srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        trunc_srv.bind(("127.0.0.1", 0))
        trunc_srv.listen(4)
        trunc_port = trunc_srv.getsockname()[1]

        def _serve_trunc_pair(s=trunc_srv, p=proto):
            try:
                for _ in range(2):
                    c, _ = s.accept()
                    try:
                        c.recv(4096)
                        c.sendall(f"{p} 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n12345".encode("ascii"))
                    finally:
                        c.close()
            finally:
                s.close()

        threading.Thread(target=_serve_trunc_pair, daemon=True).start()
        r_idx_trunc = subprocess.run(
            ["python3", "-I", "-B", script, f"sparse+http://127.0.0.1:{trunc_port}/", "termprims", "0.1.1"],
            env=clean_env,
            capture_output=True,
            text=True,
        )
        assert r_idx_trunc.returncode == 2 and "IncompleteRead" in r_idx_trunc.stderr, (proto, r_idx_trunc.returncode, r_idx_trunc.stderr)
        trunc_out = work_dir / f"trunc-{proto.replace('/', '-')}.bin"
        r_cli_trunc = subprocess.run(
            [
                "python3", "-I", "-B", http_cli,
                "--url", f"http://127.0.0.1:{trunc_port}/crate.bin",
                "--output", str(trunc_out),
                "--max-bytes", "1024",
                "--timeout", "2",
                "--attempts", "1",
                "--sleep", "0",
            ],
            env=clean_env,
            capture_output=True,
            text=True,
        )
        assert r_cli_trunc.returncode == 1 and "IncompleteRead" in r_cli_trunc.stderr and not trunc_out.exists(), (
            proto,
            r_cli_trunc.returncode,
            r_cli_trunc.stderr,
        )
finally:
    srv.shutdown()
    srv.server_close()
PY

# 4. release-crate-publish.sh refuses CARGO_REGISTRY_TOKEN.
expect_fail_with 'unset CARGO_REGISTRY_TOKEN' \
	env CARGO_REGISTRY_TOKEN=forbid-me TERMPRIMS_RELEASE_TAG=v0.1.2 "$root/scripts/release-crate-publish.sh" termprims

echo '[ok] release-crate-publish'
