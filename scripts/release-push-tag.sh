#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Push the verified local release tag in one atomic push, then verify the
# remote tag.
set -euo pipefail
# shellcheck source=scripts/release-tag-common.sh
source "$(dirname "$0")/release-tag-common.sh"
cd "$tag_root"
tag_version
tag_origin
tag_approved_primary
"$tag_root/scripts/release-verify-tag.sh"
tag_load_set
tags=(${tag_names[@]+"${tag_names[@]}"})
refs=()
for tag in ${tags[@]+"${tags[@]}"}; do
	[[ -z "$(git ls-remote --tags origin "refs/tags/$tag")" ]] || tag_die "remote tag $tag already exists"
	refs+=("refs/tags/$tag")
done
git push --atomic origin ${refs[@]+"${refs[@]}"}
"$tag_root/scripts/release-verify-remote-tag.sh"
object="$(git rev-parse --verify --quiet "refs/tags/$TERMPRIMS_RELEASE_TAG")" || tag_die "local tag $TERMPRIMS_RELEASE_TAG is absent"
commit="$(git rev-parse --verify --quiet "refs/tags/$TERMPRIMS_RELEASE_TAG^{commit}")" || tag_die "local tag $TERMPRIMS_RELEASE_TAG has no commit"
echo "[ok] pushed $TERMPRIMS_RELEASE_TAG"
echo "TERMPRIMS_EXPECTED_TAG_OBJECT=$object"
echo "TERMPRIMS_EXPECTED_COMMIT=$commit"
echo "next: make release-verify-remote-tag, then record these with make release-record-anchor"
