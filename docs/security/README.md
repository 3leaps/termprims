<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Release Signing and Verification

Official `termprims` releases use GPG-signed annotated Git tags (`v<VERSION>`)
and, for published release archives, `SHA256SUMS` and `SHA512SUMS` manifests
that each carry a minisign signature and an OpenPGP signature by the committed
signing subkey. These are separate signatures, and all are required.

Establish the expected GPG primary key, the exact signing subkey, and the
minisign public-blob fingerprint through an independently trusted maintainer
channel before accepting downloaded public keys. A key distributed beside a
signature is not independent authentication.

## Public pins

| File | Contents |
| --- | --- |
| `docs/security/release-signing-keys.asc` | Public OpenPGP export: the approved primary key and the exact signing subkey, nothing else |
| `docs/security/termprims-minisign.pub` | The minisign public key that signs checksum manifests |
| `config/release/signing-subkey.txt` | The fingerprint of the one signing subkey tags and manifests may use |
| `config/release/tagger-identity.txt` | The exact git tagger identity |
| `keys/expected-fingerprints.txt` | Two lines: the OpenPGP primary fingerprint, then the minisign public-blob SHA-256 |
| `keys/expected-fingerprints.ndjson` | The `decernor` fingerprint records for the same two keys |
| `config/release/decernor-ci-sha256.txt` | Digest and filename of the `decernor` archive CI downloads |
| `config/yamlprims-cli.txt` | Pinned `yamlprims` release archives used by CI YAML validation |
| `config/canonprims-cli.txt` | Pinned `canonprims` release archives used by CI JSON validation |

Release staging extracts the public keys from the verified tagged commit as
inert blobs, not from the current checkout or an external public-key locator.
Any published `termprims-minisign.pub` asset must match the committed file
byte-for-byte; fingerprint verification remains required.

## Fingerprint anchors

The text and NDJSON anchors in each tagged commit are verified by
`decernor 0.1.8` or newer (`scripts/validate-release-anchors.sh`). The minisign
fingerprint covers the decoded public blob, not its comment or the whole file.
Verify exported public material against both anchors with `decernor`, then use
the approved minisign public key to verify both manifests and check every listed
digest.

## Tags

Code releases use `v<VERSION>` tags matching the repository `VERSION` file.
Every release tag must be annotated and signed by the committed signing subkey.
Verification refuses a release where the tag is missing or points elsewhere.
Each GitHub release is bound to its verified tag.

Tag verification reads committed public data in an isolated keyring and requires
the exact signing subkey. The forge's own "verified" flag is an additional
check.

## Not applicable

- `termprims` is a pure library with no signature-verification CLI, so it embeds
  no keys in runtime code.
- No signing key has been retired; there are no retired pins.
