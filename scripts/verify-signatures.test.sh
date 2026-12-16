#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic positive & negative tests for scripts/verify-signatures.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

stage="$fixture_dir/stage"
mkdir -p "$stage"
read -r primary subkey < <(fixture_keys "$fixture_dir/gpg")
gpg --homedir "$fixture_dir/gpg" --batch --armor --export-options export-minimal --export "${subkey}!" \
	>"$stage/termprims-release-signing-key.asc"
printf '\n\n' | minisign -G -W -p "$stage/termprims-minisign.pub" -s "$fixture_dir/ms.key" >/dev/null 2>&1
printf 'gpg %s\nminisign %s\n' "$primary" "$(printf '0%.0s' {1..64})" >"$stage/expected-fingerprints.txt"

printf '%s  NOTICE\n' "$(printf 'a%.0s' {1..64})" >"$stage/SHA256SUMS"
printf '%s  NOTICE\n' "$(printf 'b%.0s' {1..128})" >"$stage/SHA512SUMS"

sign_all() {
	rm -f "$stage"/SHA*.minisig "$stage"/SHA*.asc
	for m in SHA256SUMS SHA512SUMS; do
		minisign -S -s "$fixture_dir/ms.key" -m "$stage/$m" -x "$stage/$m.minisig" >/dev/null 2>&1
		gpg --homedir "$fixture_dir/gpg" --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign \
			--local-user "${subkey}!" --output "$stage/$m.asc" "$stage/$m" >/dev/null 2>&1
	done
}

# 1. Valid dual signatures pass.
sign_all
"$root/scripts/verify-signatures.sh" "$stage" >/dev/null

# 2. Missing .asc signature fails.
rm -f "$stage/SHA512SUMS.asc"
expect_fail_with 'Missing signature: SHA512SUMS.asc' "$root/scripts/verify-signatures.sh" "$stage"

# 3. Missing .minisig signature fails.
sign_all
rm -f "$stage/SHA256SUMS.minisig"
expect_fail_with 'required signature or manifest missing' "$root/scripts/verify-signatures.sh" "$stage"

# 4. Tampered manifest fails.
sign_all
printf 'tampered\n' >>"$stage/SHA256SUMS"
expect_fail_with 'INVALID' "$root/scripts/verify-signatures.sh" "$stage"

# 5. Signature by a different GPG key fails.
printf '%s  NOTICE\n' "$(printf 'a%.0s' {1..64})" >"$stage/SHA256SUMS"
sign_all
read -r _ other_subkey < <(fixture_keys "$fixture_dir/gpg-other")
gpg --homedir "$fixture_dir/gpg-other" --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign \
	--local-user "${other_subkey}!" --output "$stage/SHA256SUMS.asc" --yes "$stage/SHA256SUMS" >/dev/null 2>&1
expect_fail_with 'INVALID or not by the committed signing subkey' "$root/scripts/verify-signatures.sh" "$stage"

echo '[ok] verify-signatures'
