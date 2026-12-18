<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Release Signing and Verification

Official `termprims` releases use GPG-signed annotated Git tags (`v<VERSION>`)
and immutable GitHub Releases carrying `SHA256SUMS` and `SHA512SUMS` manifests.
This repository currently operates in the **Ed25519-only** minisign posture:
each checksum manifest carries both a minisign signature (`.minisig`) and a
detached OpenPGP signature (`.asc`) produced by the committed signing subkey.
These are separate signatures, and **all four signature files are required**.

Establish the expected GPG primary key, the exact signing subkey, and the
minisign public-blob fingerprint through an independently trusted maintainer
channel before accepting downloaded public keys. A key distributed beside a
signature is not independent authentication.

The tag workflow has read-only permissions. A passing tag workflow is a
consistency signal; it is not release authorization.

## Public pins

| File | Contents |
| --- | --- |
| `docs/security/release-signing-keys.asc` | Public OpenPGP export: the approved primary key and the exact signing subkey, nothing else |
| `docs/security/termprims-minisign.pub` | The Ed25519 minisign public key that signs checksum manifests |
| `config/release/signing-subkey.txt` | The fingerprint of the one signing subkey tags and manifests may use |
| `config/release/tagger-identity.txt` | The exact git tagger identity |
| `keys/expected-fingerprints.txt` | Two lines: the OpenPGP primary fingerprint (`gpg`), then the minisign public-blob SHA-256 (`minisign`) |
| `keys/expected-fingerprints.ndjson` | The `decernor` fingerprint records for the same two keys |
| `config/release/release-workflow.sha256` | Reviewed SHA-256 digests of every workflow under `.github/workflows/` |
| `config/release/decernor-ci-sha256.txt` | Digest and filename of the `decernor` archive CI downloads |
| `config/release/npm-cli-ci-sha256.txt` | Digest and filename of the OIDC-capable `npm` CLI archive |
| `config/yamlprims-cli.txt` | Pinned `yamlprims` release archives used by CI YAML validation |
| `config/canonprims-cli.txt` | Pinned `canonprims` release archives used by CI JSON validation |

Release staging extracts the public keys, anchors, and release notes from the
verified tagged commit as inert git blobs, never from the current working tree
or an external public-key locator. Every published `termprims-minisign.pub` and
`termprims-release-signing-key.asc` asset must match the committed blob
byte-for-byte; fingerprint verification remains required.

## Fingerprint anchors and designated checker

The designated anchor checker is **`decernor` >= `0.1.8`**, bound exclusively
through the explicit absolute, non-symlink path `TERMPRIMS_DECERNOR_BIN`
(`scripts/release-decernor.sh`, no `PATH` or working-tree fallback).

The minisign fingerprint covers the decoded public blob
(`minisign-public-blob-sha256-v1`), not its comment or the whole file. Verify
exported public material against both anchors with `decernor`
(`scripts/validate-release-anchors.sh`), verify both `SHA256SUMS` and
`SHA512SUMS` signatures (`.minisig` and `.asc`), and verify the complete asset
set listed in both manifests. A partial download or unlisted extra asset is not
a verified release.

## Tags, immutable GitHub releases, and historical tags

Code releases use canonical `v<VERSION>` tags matching `VERSION` at the tagged
commit. Every release tag must be annotated, carry the committed tagger
identity, and be signed by the committed signing subkey of the approved primary
key. Release tags are never moved, deleted, or reused; corrections ship as a
new version.

Tag verification (`scripts/verify-pinned-tag.sh` and
`scripts/release-verify-published-tag.sh`) reads committed public data as inert
git objects in an isolated keyring, requires the exact signing subkey, and
checks the forge's verified-signature metadata as an additional signal. Every
published GitHub release is verified after promotion for `draft == false`,
`immutable == true`, byte-for-byte match against the pre-publication
verification record, and GitHub release attestation (`gh release verify` /
`gh release verify-asset`). Historical tags are always verified against the
pins committed in that tag's own commit.

## Package registry verification (`crates.io` and `npm`)

- **`crates.io` (`termprims`)**: Credential-free CI (`release.yml` /
  `crates-verify.yml`) compiles and packages `termprims` at the MSRV and records
  its SHA-256. Maintainer publication (`scripts/release-crate-publish.sh`)
  reproduces the exact archive without running build code (`--no-verify`),
  releases the token only through `scripts/release-cargo-provider.py` for the
  exact crate/version/checksum, and verifies the published sparse-index entry
  and downloaded `.crate` bytes.
- **`npm` (`@3leaps/termprims`)**: `.github/workflows/registry-publish.yml` is
  `workflow_dispatch`-only, gated by the `publish-npm` GitHub environment
  (required reviewer `@3leapsdave`, `can_admins_bypass: false`, tag-only `v*`),
  downloads and verifies the published signed GitHub release without rebuilding,
  publishes via npm OIDC Trusted Publishing (`--provenance`), and verifies the
  served tarball bytes and Sigstore Fulcio/Rekor provenance
  (`scripts/release-verify-registries.py`).

## Not applicable

- **Runtime binary key embedding**: `termprims` is a pure library with no
  self-verifying CLI binary, so it embeds no keys in runtime code.
- **Retired keys**: No signing key has been retired yet; there are no retired
  pins.
