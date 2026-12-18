#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Report each host tool's version against the recommended minimum declared in
# .goneat/tools.yaml, and fail when one is missing, unreadable, or older.
#
# Usage: scripts/doctor.sh [release|dev|dx]   (default: release)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
scope="${1:-release}"
case "$scope" in release | dev | dx) ;; *)
	echo "error: unknown scope $scope (release, dev, or dx)" >&2
	exit 2
	;;
esac
cd "$root"
exec python3 -I -B "$root/scripts/doctor.py" "$root/.goneat/tools.yaml" "$root/config/doctor-versions.txt" "$scope"
