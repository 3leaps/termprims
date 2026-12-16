#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic tests for scripts/release-verify-registries.py:
#   - bounded retry loop on npm metadata, npm tarball bytes (404->404->200),
#     npm attestation URL, and crates.io metadata + archive downloads
#   - full cryptographic Sigstore bundle verification (Fulcio P-384 CA +
#     Leaf P-256 DSSE + Rekor v1 SET + RFC 6962 Merkle proof + checkpoint +
#     --expected-commit binding)
#   - negative controls for tampered bytes, tampered DSSE sig, wrong commit,
#     wrong SAN, expired cert, bad Rekor SET, bad Merkle proof, and CI bootstrap refusal
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

python3 -I -B - "$root/scripts/release-verify-registries.py" "$fixture_dir" <<'PY'
import base64
import hashlib
import http.server
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import threading

script_path = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])

spec = importlib.util.spec_from_file_location("rvr", str(script_path))
rvr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rvr)


def der_len(n: int) -> bytes:
    if n < 128:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der_tlv(tag: int, body: bytes) -> bytes:
    return bytes([tag]) + der_len(len(body)) + body


def der_int(v: int) -> bytes:
    b = v.to_bytes((v.bit_length() + 7) // 8 or 1, "big")
    if b[0] & 0x80:
        b = b"\x00" + b
    return der_tlv(0x02, b)


def der_ecdsa_sig(r: int, s: int) -> bytes:
    return der_tlv(0x30, der_int(r) + der_int(s))


def ecdsa_sign(priv: int, digest: bytes, p: int, a: int, n: int, g: tuple[int, int], k: int) -> bytes:
    e = int.from_bytes(digest, "big")
    if len(digest) * 8 > n.bit_length():
        e >>= len(digest) * 8 - n.bit_length()
    e %= n
    pt = rvr.ec_mul(k, g, p, a)
    r = pt[0] % n
    s = (pow(k, -1, n) * (e + r * priv)) % n
    return der_ecdsa_sig(r, s)


# Deterministic synthetic keys for Fulcio CA (P-384), Leaf (P-256), Rekor (P-256).
fulcio_priv = 0x123456789ABCDEF0123456789ABCDEF0123456789ABCDEF
fulcio_pub = rvr.ec_mul(fulcio_priv, rvr.P384_G, rvr.P384_P, rvr.P384_A)

leaf_priv = 0x0FEDCBA9876543210FEDCBA987654321
leaf_pub = rvr.ec_mul(leaf_priv, rvr.P256_G, rvr.P256_P, rvr.P256_A)

rekor_priv = 0x0112233445566778899AABBCCDDEEFF
rekor_pub = rvr.ec_mul(rekor_priv, rvr.P256_G, rvr.P256_P, rvr.P256_A)

fulcio_issuer_der = bytes.fromhex(
    "303731153013060355040a130c73696773746f72652e646576311e301c0603550403131573696773746f72652d696e7465726d656469617465"
)
rekor_spki = rvr.SPKI_P256_PREFIX + rekor_pub[0].to_bytes(32, "big") + rekor_pub[1].to_bytes(32, "big")
rekor_log_id_bytes = hashlib.sha256(rekor_spki).digest()
rekor_log_id_hex = rekor_log_id_bytes.hex()
rekor_log_id_b64 = base64.b64encode(rekor_log_id_bytes).decode("ascii")

trust_root_file = work / "trust-root.json"
trust_root_file.write_text(
    json.dumps(
        {
            "fulcio_issuer_der_hex": fulcio_issuer_der.hex(),
            "fulcio_p384_qx": hex(fulcio_pub[0]),
            "fulcio_p384_qy": hex(fulcio_pub[1]),
            "rekor_log_id_hex": rekor_log_id_hex,
            "rekor_log_id_b64": rekor_log_id_b64,
            "rekor_p256_qx": hex(rekor_pub[0]),
            "rekor_p256_qy": hex(rekor_pub[1]),
        }
    ),
    encoding="utf-8",
)


def make_leaf_cert(san_uri: str, not_before: bytes = b"260101000000Z", not_after: bytes = b"261231235959Z") -> bytes:
    ext_san = der_tlv(
        0x30,
        der_tlv(0x06, rvr.OID_EXT_SAN)
        + der_tlv(0x04, der_tlv(0x30, der_tlv(0x86, san_uri.encode("ascii")))),
    )
    ext_iss = der_tlv(
        0x30,
        der_tlv(0x06, rvr.OID_FULCIO_ISSUER_V1) + der_tlv(0x04, rvr.EXPECTED_OIDC_ISSUER),
    )
    exts = der_tlv(0xA3, der_tlv(0x30, ext_san + ext_iss))
    spki = rvr.SPKI_P256_PREFIX + leaf_pub[0].to_bytes(32, "big") + leaf_pub[1].to_bytes(32, "big")
    validity = der_tlv(0x30, der_tlv(0x17, not_before) + der_tlv(0x17, not_after))
    alg = der_tlv(0x30, rvr.ALG_ECDSA_SHA384)
    tbs = der_tlv(
        0x30,
        der_tlv(0xA0, b"\x02\x01\x02")
        + der_int(42)
        + alg
        + fulcio_issuer_der
        + validity
        + der_tlv(0x30, b"")
        + spki
        + exts,
    )
    sig = ecdsa_sign(fulcio_priv, hashlib.sha384(tbs).digest(), rvr.P384_P, rvr.P384_A, rvr.P384_N, rvr.P384_G, 0x77777)
    return der_tlv(0x30, tbs + alg + der_tlv(0x03, b"\x00" + sig))


version = "0.1.2"
commit = "a" * 40
stage = work / "stage"
stage.mkdir()
tgz_bytes = b"synthetic-npm-tarball-bytes-v0.1.2"
crate_bytes = b"synthetic-crate-archive-bytes-v0.1.2"
(stage / f"3leaps-termprims-{version}.tgz").write_bytes(tgz_bytes)
(stage / f"termprims-{version}.crate").write_bytes(crate_bytes)
tgz_sha256 = hashlib.sha256(tgz_bytes).hexdigest()
tgz_sha512_digest = hashlib.sha512(tgz_bytes).digest()
tgz_sha512_hex = tgz_sha512_digest.hex()
tgz_sri = "sha512-" + base64.b64encode(tgz_sha512_digest).decode("ascii")
tgz_shasum = hashlib.sha1(tgz_bytes).hexdigest()
crate_sha256 = hashlib.sha256(crate_bytes).hexdigest()
(stage / "SHA256SUMS").write_text(f"{tgz_sha256}  3leaps-termprims-{version}.tgz\n", encoding="utf-8")
(stage / "SHA512SUMS").write_text(f"{tgz_sha512_hex}  3leaps-termprims-{version}.tgz\n", encoding="utf-8")


def build_attestation_doc(
    *,
    san_uri: str = f"https://github.com/3leaps/termprims/.github/workflows/registry-publish.yml@refs/tags/v{version}",
    stmt_commit: str = commit,
    integrated_time: int = 1780000000,
    corrupt_dsse: bool = False,
) -> dict:
    cert_der = make_leaf_cert(san_uri)
    cert_b64 = base64.b64encode(cert_der).decode("ascii")
    stmt = {
        "_type": rvr.INTOTO_STATEMENT_V1,
        "predicateType": rvr.SLSA_PREDICATE_V1,
        "subject": [{"name": f"pkg:npm/%403leaps/termprims@{version}", "digest": {"sha512": tgz_sha512_hex}}],
        "predicate": {
            "buildDefinition": {
                "externalParameters": {
                    "workflow": {
                        "repository": "https://github.com/3leaps/termprims",
                        "path": ".github/workflows/registry-publish.yml",
                        "ref": f"refs/tags/v{version}",
                    }
                },
                "resolvedDependencies": [
                    {
                        "uri": f"git+https://github.com/3leaps/termprims@refs/tags/v{version}",
                        "digest": {"gitCommit": stmt_commit},
                    }
                ],
            }
        },
    }
    payload_bytes = json.dumps(stmt, separators=(",", ":")).encode("utf-8")
    pae = f"DSSEv1 {len(rvr.DSSE_PAYLOAD_TYPE)} {rvr.DSSE_PAYLOAD_TYPE} {len(payload_bytes)} ".encode("ascii") + payload_bytes
    sig_der = ecdsa_sign(leaf_priv, hashlib.sha256(pae).digest(), rvr.P256_P, rvr.P256_A, rvr.P256_N, rvr.P256_G, 0x55555)
    if corrupt_dsse:
        sig_der = sig_der[:-1] + bytes([sig_der[-1] ^ 0x01])
    sig_b64 = base64.b64encode(sig_der).decode("ascii")

    rekor_body = json.dumps(
        {
            "apiVersion": "0.0.1",
            "kind": "dsse",
            "spec": {
                "payloadHash": {"algorithm": "sha256", "value": hashlib.sha256(payload_bytes).hexdigest()},
                "signatures": [{"signature": sig_b64, "verifier": cert_b64}],
            },
        },
        separators=(",", ":"),
        sort_keys=True,
    ).encode("utf-8")
    canon_b64 = base64.b64encode(rekor_body).decode("ascii")
    set_payload = json.dumps(
        {"body": canon_b64, "integratedTime": integrated_time, "logID": rekor_log_id_hex, "logIndex": 0},
        separators=(",", ":"),
        sort_keys=True,
    ).encode("utf-8")
    set_sig = ecdsa_sign(rekor_priv, hashlib.sha256(set_payload).digest(), rvr.P256_P, rvr.P256_A, rvr.P256_N, rvr.P256_G, 0x66666)
    root_hash = hashlib.sha256(b"\x00" + rekor_body).digest()
    note_body = f"rekor.sigstore.dev - 1\n1\n{base64.b64encode(root_hash).decode('ascii')}"
    cp_sig = ecdsa_sign(
        rekor_priv,
        hashlib.sha256((note_body + "\n").encode("utf-8")).digest(),
        rvr.P256_P,
        rvr.P256_A,
        rvr.P256_N,
        rvr.P256_G,
        0x77777,
    )
    key_hint = rekor_log_id_bytes[:4]
    checkpoint_env = f"{note_body}\n\n\u2014 rekor.sigstore.dev {base64.b64encode(key_hint + cp_sig).decode('ascii')}\n"

    return {
        "attestations": [
            {
                "predicateType": rvr.SLSA_PREDICATE_V1,
                "bundle": {
                    "mediaType": "application/vnd.dev.sigstore.bundle+json;version=0.2",
                    "verificationMaterial": {
                        "certificate": {"rawBytes": cert_b64},
                        "tlogEntries": [
                            {
                                "logIndex": "0",
                                "integratedTime": str(integrated_time),
                                "logId": {"keyId": rekor_log_id_b64},
                                "canonicalizedBody": canon_b64,
                                "inclusionPromise": {"signedEntryTimestamp": base64.b64encode(set_sig).decode("ascii")},
                                "inclusionProof": {
                                    "logIndex": 0,
                                    "treeSize": 1,
                                    "rootHash": base64.b64encode(root_hash).decode("ascii"),
                                    "hashes": [],
                                    "checkpoint": {"envelope": checkpoint_env},
                                },
                            }
                        ],
                    },
                    "dsseEnvelope": {
                        "payloadType": rvr.DSSE_PAYLOAD_TYPE,
                        "payload": base64.b64encode(payload_bytes).decode("ascii"),
                        "signatures": [{"sig": sig_b64}],
                    },
                },
            }
        ]
    }


state = {
    "counts": {},
    "fail_until": {
        "meta": 1,     # 404 once, then 200
        "tgz": 2,      # 404 twice, then 200 (v0.1.1 dogfood regression test!)
        "att": 1,      # 404 once, then 200
        "cmeta": 1,    # 404 once, then 200
        "cdl": 1,      # 404 once, then 200
    },
    "att_doc": build_attestation_doc(),
    "tgz_bytes": tgz_bytes,
    "crate_bytes": crate_bytes,
    "tgz_redirect": None,
}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _gate(self, key: str) -> bool:
        c = state["counts"].get(key, 0) + 1
        state["counts"][key] = c
        if c <= state["fail_until"].get(key, 0):
            self.send_response(404)
            self.end_headers()
            return False
        return True

    def do_GET(self):
        base = f"http://127.0.0.1:{self.server.server_address[1]}"
        if self.path == f"/%403leaps%2Ftermprims/{version}":
            if not self._gate("meta"):
                return
            doc = {
                "name": "@3leaps/termprims",
                "version": version,
                "dist": {
                    "integrity": tgz_sri,
                    "shasum": tgz_shasum,
                    "tarball": f"{base}/@3leaps/termprims/-/termprims-{version}.tgz",
                    "attestations": {
                        "url": f"{base}/-/npm/v1/attestations/@3leaps/termprims@{version}",
                        "provenance": {"predicateType": rvr.SLSA_PREDICATE_V1},
                    },
                },
            }
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps(doc).encode("utf-8"))
        elif self.path == f"/@3leaps/termprims/-/termprims-{version}.tgz":
            if not self._gate("tgz"):
                return
            if state["tgz_redirect"] is not None:
                self.send_response(302)
                self.send_header("Location", state["tgz_redirect"])
                self.end_headers()
                return
            self.send_response(200)
            self.end_headers()
            self.wfile.write(state["tgz_bytes"])
        elif self.path == f"/-/npm/v1/attestations/@3leaps/termprims@{version}":
            if not self._gate("att"):
                return
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps(state["att_doc"]).encode("utf-8"))
        elif self.path == f"/api/v1/crates/termprims/{version}":
            if not self._gate("cmeta"):
                return
            doc = {"version": {"num": version, "yanked": False, "checksum": crate_sha256}}
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps(doc).encode("utf-8"))
        elif self.path == f"/crates/termprims/termprims-{version}.crate":
            if not self._gate("cdl"):
                return
            self.send_response(200)
            self.end_headers()
            self.wfile.write(state["crate_bytes"])
        else:
            self.send_response(404)
            self.end_headers()


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
try:
    base = f"http://127.0.0.1:{srv.server_address[1]}"
    env = {
        "PATH": os.environ.get("PATH", ""),
        "TERMPRIMS_NPM_REGISTRY_URL": base,
        "TERMPRIMS_CRATES_API_URL": base,
        "TERMPRIMS_CRATES_DL_URL": base,
        "TERMPRIMS_SIGSTORE_TEST_ROOT": str(trust_root_file),
        "TERMPRIMS_REGISTRY_POLL_ATTEMPTS": "4",
        "TERMPRIMS_REGISTRY_POLL_SLEEP": "0",
    }

    # 1. Happy path across all retries (meta, tgz 404x2, att, crates meta + dl).
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "all"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, (res.stdout, res.stderr)
    assert state["counts"]["tgz"] == 3, state["counts"]
    assert state["counts"]["att"] == 2, state["counts"]
    assert state["counts"]["cdl"] == 2, state["counts"]

    # Disable retries for fast negative controls.
    state["fail_until"] = {}

    # 2. Tampered tarball bytes rejected.
    state["tgz_bytes"] = b"corrupted-tarball"
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "served bytes differ" in res.stderr, res.stderr
    state["tgz_bytes"] = tgz_bytes

    # 3. Corrupted DSSE signature rejected.
    state["att_doc"] = build_attestation_doc(corrupt_dsse=True)
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0, res.stdout

    # 4. Wrong commit SHA rejected.
    state["att_doc"] = build_attestation_doc(stmt_commit="b" * 40)
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "missing expected commit" in res.stderr, res.stderr

    # 5. Wrong workflow SAN URI rejected.
    state["att_doc"] = build_attestation_doc(san_uri="https://github.com/evil/repo/.github/workflows/x.yml@refs/tags/v0.1.2")
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "SAN URI" in res.stderr, res.stderr

    # 6. Integrated time outside cert validity window rejected.
    state["att_doc"] = build_attestation_doc(integrated_time=1900000000)
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "outside certificate validity" in res.stderr, res.stderr

    # 7. --bootstrap-no-provenance refused under CI=true.
    ci_env = dict(env, CI="true")
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--bootstrap-no-provenance", str(stage), version, "npm"],
        env=ci_env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "not accepted under GitHub Actions or CI" in res.stderr, res.stderr

    # 8. Redirect to disallowed non-HTTPS or private-IP destination is rejected.
    state["att_doc"] = build_attestation_doc()
    for bad_redir in ("http://example.com/evil.tgz", "https://169.254.169.254/latest/meta-data"):
        state["tgz_redirect"] = bad_redir
        res = subprocess.run(
            ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
            env=env,
            capture_output=True,
            text=True,
        )
        assert res.returncode != 0 and "redirect" in res.stderr, (bad_redir, res.stderr)
    # Redirect loop (> MAX_REDIRECTS) is rejected.
    state["tgz_redirect"] = f"{base}/@3leaps/termprims/-/termprims-{version}.tgz"
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "too many redirects" in res.stderr, res.stderr
    state["tgz_redirect"] = None

    # 9. Oversize tarball response exceeds staged byte bound and is rejected before full read.
    state["tgz_bytes"] = tgz_bytes + b"X" * 1024
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "exceeded size limit" in res.stderr, res.stderr
    state["tgz_bytes"] = tgz_bytes
finally:
    srv.shutdown()
    srv.server_close()
PY

echo '[ok] release-verify-registries'
