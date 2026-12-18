#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Maintainer entry point: prepare the tag message, create the signed tag
# locally, or push it. Each mode re-checks its inputs before any side effect.
set -euo pipefail

mode="${1:-}"
case "$mode" in
prepare-message | local-tag | remote-push) ;;
*)
	echo 'error: expected prepare-message, local-tag or remote-push' >&2
	exit 1
	;;
esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
# Check the sole tag input before an optional loader can use it to select a cut.
: "${TERMPRIMS_RELEASE_TAG:?set TERMPRIMS_RELEASE_TAG=vX.Y.Z before loading the environment}"
[[ "$TERMPRIMS_RELEASE_TAG" == "v$(tr -d ' \t\r\n' <VERSION)" ]] || {
	echo 'error: TERMPRIMS_RELEASE_TAG must match VERSION' >&2
	exit 1
}
intended="$TERMPRIMS_RELEASE_TAG"

if [[ "${TERMPRIMS_APPROVED_ENV_LOADER+set}" == set ]]; then
	loader="$TERMPRIMS_APPROVED_ENV_LOADER"
	[[ "$loader" == /* && -f "$loader" && -r "$loader" && ! -L "$loader" ]] || {
		echo 'error: the approved environment loader must be a readable absolute regular file' >&2
		exit 1
	}
	loader_dir="$(cd "$(dirname "$loader")" && pwd -P)"
	case "$loader_dir/" in "$root/" | "$root/"*)
		echo 'error: the approved environment loader must be outside the repository' >&2
		exit 1
		;;
	esac
	# shellcheck disable=SC1090
	if source "$loader" >/dev/null 2>&1; then loader_ok=1; else loader_ok=0; fi
	set -euo pipefail
	[[ "$loader_ok" == 1 ]] || {
		echo 'error: the approved environment loader failed' >&2
		exit 1
	}
fi

# A loader may change directory or the tag; bind every guard to this cut.
cd "$root" || exit 1
[[ "$(pwd -P)" == "$root" && "${TERMPRIMS_RELEASE_TAG:-}" == "$intended" ]] || {
	echo 'error: the loader changed the repository root or the release tag' >&2
	exit 1
}
export TERMPRIMS_RELEASE_TAG TERMPRIMS_TAG_MESSAGE_DIR
if [[ "$mode" == prepare-message ]]; then
	exec python3 -I -B "$root/scripts/release-prepare-tag-message.py"
fi
export TERMPRIMS_TAGGER_NAME TERMPRIMS_TAGGER_EMAIL TERMPRIMS_PGP_KEY_ID TERMPRIMS_GPG_HOMEDIR TERMPRIMS_DECERNOR_BIN

# shellcheck source=scripts/release-tag-common.sh
source "$root/scripts/release-tag-common.sh"
tag_version
tag_identity
tag_selector
# shellcheck source=scripts/release-decernor.sh
source "$root/scripts/release-decernor.sh"
resolve_release_decernor || {
	echo 'error: the checker is required before any release side effect' >&2
	exit 1
}
[[ "$(git symbolic-ref --quiet --short HEAD)" == main ]] || {
	echo 'error: release tags are created from main' >&2
	exit 1
}
tag_checkout
tag_load_set
for tag in ${tag_names[@]+"${tag_names[@]}"}; do
	tag_message_file "$tag" >/dev/null
done

case "$mode" in
local-tag) "$root/scripts/release-tag.sh" ;;
remote-push) "$root/scripts/release-push-tag.sh" ;;
esac
