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
    corrupt_set: bool = False,
    corrupt_checkpoint: bool = False,
    corrupt_merkle: bool = False,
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
        {"body": canon_b64, "integratedTime": integrated_time, "logID": rekor_log_id_hex, "logIndex": 1},
        separators=(",", ":"),
        sort_keys=True,
    ).encode("utf-8")
    set_sig = ecdsa_sign(rekor_priv, hashlib.sha256(set_payload).digest(), rvr.P256_P, rvr.P256_A, rvr.P256_N, rvr.P256_G, 0x66666)
    if corrupt_set:
        set_sig = set_sig[:-1] + bytes([set_sig[-1] ^ 0x01])
    # Multi-leaf RFC 6962 Merkle tree: 3 leaves (indices 0, 1, 2); prove leaf 1.
    h0 = hashlib.sha256(b"\x00leaf-0-synthetic").digest()
    h1 = hashlib.sha256(b"\x00" + rekor_body).digest()
    h2 = hashlib.sha256(b"\x00leaf-2-synthetic").digest()
    h01 = hashlib.sha256(b"\x01" + h0 + h1).digest()
    root_hash = hashlib.sha256(b"\x01" + h01 + h2).digest()
    proof_hashes = [h0, h2]
    if corrupt_merkle:
        proof_hashes[0] = bytes([proof_hashes[0][0] ^ 0xFF]) + proof_hashes[0][1:]
    note_body = f"rekor.sigstore.dev - 1\n3\n{base64.b64encode(root_hash).decode('ascii')}"
    cp_sig = ecdsa_sign(
        rekor_priv,
        hashlib.sha256((note_body + "\n").encode("utf-8")).digest(),
        rvr.P256_P,
        rvr.P256_A,
        rvr.P256_N,
        rvr.P256_G,
        0x77777,
    )
    if corrupt_checkpoint:
        cp_sig = cp_sig[:-1] + bytes([cp_sig[-1] ^ 0x01])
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
                                "logIndex": "1",
                                "integratedTime": str(integrated_time),
                                "logId": {"keyId": rekor_log_id_b64},
                                "canonicalizedBody": canon_b64,
                                "inclusionPromise": {"signedEntryTimestamp": base64.b64encode(set_sig).decode("ascii")},
                                "inclusionProof": {
                                    "logIndex": 1,
                                    "treeSize": 3,
                                    "rootHash": base64.b64encode(root_hash).decode("ascii"),
                                    "hashes": [base64.b64encode(h).decode("ascii") for h in proof_hashes],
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
    "slow_tgz": False,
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
            if state["slow_tgz"]:
                import time as _time
                self.send_response(200)
                self.send_header("Content-Length", str(len(state["tgz_bytes"])))
                self.end_headers()
                for idx in range(len(state["tgz_bytes"])):
                    try:
                        self.wfile.write(state["tgz_bytes"][idx : idx + 1])
                        self.wfile.flush()
                    except OSError:
                        return
                    _time.sleep(0.08)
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

    # 8. Redirect to disallowed non-HTTPS, CGNAT, multicast, IPv4-mapped, or private-IP destination is rejected.
    state["att_doc"] = build_attestation_doc()
    for bad_redir in (
        "http://example.com/evil.tgz",
        "https://169.254.169.254/latest/meta-data",
        "https://100.64.0.1/evil.tgz",
        "https://224.0.0.1/evil.tgz",
        "https://[::ffff:100.64.0.1]/evil.tgz",
    ):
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

    # 10. Multi-leaf Rekor SET, checkpoint signature, and Merkle inclusion proof corruptions are rejected.
    for kw, needle in (
        ({"corrupt_set": True}, "Rekor SET"),
        ({"corrupt_checkpoint": True}, "Rekor checkpoint"),
        ({"corrupt_merkle": True}, "Merkle root mismatch"),
    ):
        state["att_doc"] = build_attestation_doc(**kw)
        res = subprocess.run(
            ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
            env=env,
            capture_output=True,
            text=True,
        )
        assert res.returncode != 0 and needle in res.stderr, (kw, res.stderr)
    state["att_doc"] = build_attestation_doc()

    # 11. Slow-progress trickle response exceeds overall transfer deadline.
    state["slow_tgz"] = True
    slow_env = dict(env, TERMPRIMS_REGISTRY_POLL_ATTEMPTS="1", TERMPRIMS_REGISTRY_REQUEST_TIMEOUT="0.35")
    res = subprocess.run(
        ["python3", "-I", "-B", str(script_path), "--expect-provenance", "--expected-commit", commit, str(stage), version, "npm"],
        env=slow_env,
        capture_output=True,
        text=True,
    )
    assert res.returncode != 0 and "deadline" in res.stderr.lower(), (res.returncode, res.stderr)
    state["slow_tgz"] = False

    # 12. Shell wrapper release-verify-registries.sh passes end-to-end for target=all with separate --crate-dir.
    shell_res = subprocess.run(["bash", "-c", f'''
set -euo pipefail
source "{script_path.parent}/release-test-fixture.sh"
decernor="$(fixture_decernor)"
repo="{work}/shell-repo-e2e"
ver="{version}"
tag="v$ver"
fixture_repo "$repo" "$ver"
cp "{script_path.parent}/release-verify-registries.sh" "$repo/scripts/"
cp "{script_path.parent}/release-verify-registries.py" "$repo/scripts/"
cp "{script_path.parent}/release_http.py" "$repo/scripts/"
cp "{script_path.parent}/release-crate-record.py" "$repo/scripts/"
read -r primary subkey < <(fixture_keys "$fixture_dir/gpg")
gpg --homedir "$fixture_dir/gpg" --batch --armor --export-options export-minimal --export "${{subkey}}!" \
  >"$repo/docs/security/release-signing-keys.asc"
printf '\\n\\n' | minisign -G -W -p "$repo/docs/security/termprims-minisign.pub" -s "$fixture_dir/ms.key" >/dev/null 2>&1
printf '%s\\n' "$subkey" >"$repo/config/release/signing-subkey.txt"
fixture_commit "$repo" "pins"
TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-insert-anchors.sh" >/dev/null
fixture_commit "$repo" "anchors"
identity="$(tr -d '\\r\\n' <"$repo/config/release/tagger-identity.txt")"
tname="${{identity% <*}}"
temail="${{identity#*<}}"
temail="${{temail%>}}"
GNUPGHOME="$fixture_dir/gpg" GIT_COMMITTER_NAME="$tname" GIT_COMMITTER_EMAIL="$temail" \
  git -C "$repo" -c gpg.format=openpgp -c gpg.program=gpg -c gpg.openpgp.program=gpg \
  tag -s -a -u "${{subkey}}!" -m "Release $ver" "$tag" HEAD
obj="$(git -C "$repo" rev-parse "refs/tags/$tag")"
cmt="$(git -C "$repo" rev-parse "refs/tags/$tag^{{commit}}")"
pub="$fixture_dir/pub"
mkdir -p "$pub" "$fixture_dir/crates"
for name in LICENSE-APACHE LICENSE-MIT NOTICE "sbom-${{ver}}.cdx.json" "termprims-${{ver}}-src.tar.gz"; do
  printf 'x-%s\\n' "$name" >"$pub/$name"
done
cp "{stage}/3leaps-termprims-{version}.tgz" "$pub/"
cp "$repo/keys/expected-fingerprints.txt" "$pub/"
cp "$repo/keys/expected-fingerprints.ndjson" "$pub/"
cp "$repo/docs/security/release-signing-keys.asc" "$pub/termprims-release-signing-key.asc"
cp "$repo/docs/security/termprims-minisign.pub" "$pub/termprims-minisign.pub"
cp "$repo/docs/releases/$tag.md" "$pub/release-notes-$tag.md"
TERMPRIMS_RELEASE_TAG="$tag" "$repo/scripts/generate-checksums.sh" "$pub" "$tag" >/dev/null
for m in SHA256SUMS SHA512SUMS; do
  minisign -S -s "$fixture_dir/ms.key" -m "$pub/$m" -x "$pub/$m.minisig" >/dev/null 2>&1
  gpg --homedir "$fixture_dir/gpg" --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign \
    --local-user "${{subkey}}!" --output "$pub/$m.asc" "$pub/$m" >/dev/null 2>&1
done
cp "{stage}/termprims-{version}.crate" "$fixture_dir/crates/"
python3 -I - "$fixture_dir/crates/termprims.identity.json" "$tag" "$obj" "$cmt" "$ver" "{crate_sha256}" <<'EOPY'
import json, sys
json.dump({{
  "format": "termprims-crate-verification/v0",
  "repository": "3leaps/termprims",
  "tag": sys.argv[2],
  "object": sys.argv[3],
  "commit": sys.argv[4],
  "crate": "termprims",
  "version": sys.argv[5],
  "cargo": "cargo 1.88.0",
  "registry": "crates-io",
  "sha256": sys.argv[6],
  "run_id": "1",
  "run_attempt": "1",
}}, open(sys.argv[1], "w", encoding="utf-8"))
EOPY
env -u CI -u GITHUB_ACTIONS \
  TERMPRIMS_RELEASE_TAG="$tag" TERMPRIMS_DECERNOR_BIN="$decernor" \
  TERMPRIMS_NPM_REGISTRY_URL="{base}" TERMPRIMS_CRATES_API_URL="{base}" TERMPRIMS_CRATES_DL_URL="{base}" \
  TERMPRIMS_REGISTRY_POLL_ATTEMPTS=1 TERMPRIMS_REGISTRY_POLL_SLEEP=0 \
  "$repo/scripts/release-verify-registries.sh" --bootstrap-no-provenance --crate-dir "$fixture_dir/crates" "$pub" all
'''], capture_output=True, text=True)
    assert shell_res.returncode == 0 and "crates.io termprims@" in shell_res.stdout and "npm @3leaps/termprims@" in shell_res.stdout, (shell_res.returncode, shell_res.stdout, shell_res.stderr)

    # 13. Cancellable deadline bounds headers, chunk framing, trailers, close-delimited EOF, and DNS.
    import http.client as _http_client
    import socket as _socket
    import time
    sys.path.insert(0, str(script_path.parent))
    import release_http as _release_http

    def _run_raw_deadline_case(name, send_fn):
        sock_srv = _socket.socket(_socket.AF_INET, _socket.SOCK_STREAM)
        sock_srv.setsockopt(_socket.SOL_SOCKET, _socket.SO_REUSEADDR, 1)
        sock_srv.bind(("127.0.0.1", 0))
        sock_srv.listen(4)
        port = sock_srv.getsockname()[1]

        def _serve():
            try:
                conn_s, _ = sock_srv.accept()
                try:
                    send_fn(conn_s)
                except OSError:
                    pass
                finally:
                    try:
                        conn_s.close()
                    except OSError:
                        pass
            finally:
                sock_srv.close()

        th = threading.Thread(target=_serve, daemon=True)
        th.start()
        t0 = time.monotonic()
        try:
            _release_http.http_get_bytes(
                f"http://127.0.0.1:{port}/test",
                headers={"User-Agent": "termprims-test/0.1"},
                max_bytes=4096,
                timeout=0.15,
                allow_loopback_origin=("http", "127.0.0.1", port),
                label=name,
            )
            raise AssertionError(f"{name}: unexpectedly succeeded")
        except TimeoutError:
            elapsed = time.monotonic() - t0
            assert elapsed < 0.6, (name, elapsed)

    def _trickle_headers(c):
        c.recv(4096)
        c.sendall(b"HTTP/1.1 404 Not Found\r\n")
        for i in range(40):
            c.sendall(f"X-H{i}: v\r\n".encode())
            time.sleep(0.03)
        c.sendall(b"\r\n")

    def _trickle_chunk_framing(c):
        c.recv(4096)
        c.sendall(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
        for b in b"0000000000000000000001\r\na\r\n0\r\n\r\n":
            c.sendall(bytes([b]))
            time.sleep(0.025)

    def _trickle_trailers(c):
        c.recv(4096)
        c.sendall(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n")
        for i in range(30):
            c.sendall(f"X-T{i}: v\r\n".encode())
            time.sleep(0.03)
        c.sendall(b"\r\n")

    def _close_delimited_late(c):
        c.recv(4096)
        c.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
        for _ in range(10):
            c.sendall(b"a")
            time.sleep(0.03)
        c.close()

    _run_raw_deadline_case("trickle-headers", _trickle_headers)
    _run_raw_deadline_case("trickle-chunks", _trickle_chunk_framing)
    _run_raw_deadline_case("trickle-trailers", _trickle_trailers)
    _run_raw_deadline_case("close-delimited", _close_delimited_late)

    # 14. Valid nonempty Content-Length + Connection: close responses succeed for HTTP/1.0 and HTTP/1.1.
    for proto in ("HTTP/1.0", "HTTP/1.1"):
        cl_srv = _socket.socket(_socket.AF_INET, _socket.SOCK_STREAM)
        cl_srv.setsockopt(_socket.SOL_SOCKET, _socket.SO_REUSEADDR, 1)
        cl_srv.bind(("127.0.0.1", 0))
        cl_srv.listen(4)
        cl_port = cl_srv.getsockname()[1]
        payload = f"ok-{proto}".encode("utf-8")

        def _serve_cl(s=cl_srv, p=proto, body=payload):
            try:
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

        threading.Thread(target=_serve_cl, daemon=True).start()
        got = _release_http.http_get_bytes(
            f"http://127.0.0.1:{cl_port}/ok",
            headers={"User-Agent": "termprims-test/0.1"},
            max_bytes=len(payload),
            timeout=2.0,
            allow_loopback_origin=("http", "127.0.0.1", cl_port),
            label=f"cl-{proto}",
        )
        assert got == payload, (proto, got, payload)

    # 15. Truncated Content-Length responses raise IncompleteRead for HTTP/1.0 and HTTP/1.1.
    for proto in ("HTTP/1.0", "HTTP/1.1"):
        short_srv = _socket.socket(_socket.AF_INET, _socket.SOCK_STREAM)
        short_srv.setsockopt(_socket.SOL_SOCKET, _socket.SO_REUSEADDR, 1)
        short_srv.bind(("127.0.0.1", 0))
        short_srv.listen(4)
        short_port = short_srv.getsockname()[1]

        def _serve_short(s=short_srv, p=proto):
            try:
                c, _ = s.accept()
                try:
                    c.recv(4096)
                    c.sendall(f"{p} 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n12345".encode("ascii"))
                finally:
                    c.close()
            finally:
                s.close()

        threading.Thread(target=_serve_short, daemon=True).start()
        try:
            _release_http.http_get_bytes(
                f"http://127.0.0.1:{short_port}/short",
                headers={"User-Agent": "termprims-test/0.1"},
                max_bytes=1024,
                timeout=2.0,
                allow_loopback_origin=("http", "127.0.0.1", short_port),
                label=f"short-{proto}",
            )
            raise AssertionError(f"short-{proto}: unexpectedly succeeded")
        except _http_client.IncompleteRead as err:
            assert err.partial == b"12345" and err.expected == 5, (proto, err.partial, err.expected)

    # Slow DNS lookup is bounded by the overall deadline.
    orig_getaddrinfo = _socket.getaddrinfo

    def _slow_dns(*_args, **_kwargs):
        time.sleep(1.0)
        return []

    _socket.getaddrinfo = _slow_dns
    try:
        t0 = time.monotonic()
        try:
            _release_http.resolve_and_pin_host(
                "slow.example.invalid",
                443,
                allow_loopback=False,
                deadline=time.monotonic() + 0.15,
                label="slow-dns",
            )
            raise AssertionError("slow DNS unexpectedly succeeded")
        except TimeoutError:
            assert time.monotonic() - t0 < 0.6
    finally:
        _socket.getaddrinfo = orig_getaddrinfo
finally:
    srv.shutdown()
    srv.server_close()
PY

echo '[ok] release-verify-registries'
