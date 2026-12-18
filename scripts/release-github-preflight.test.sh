#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic positive & negative tests for scripts/release-github-preflight.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

mkdir -p "$fixture_dir/bin" "$fixture_dir/api"
cat >"$fixture_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == api ]]; then
	endpoint="$2"
	case "$endpoint" in
	repos/3leaps/termprims/environments/publish-npm) cat "$MOCK_API_DIR/env.json" ;;
	repos/3leaps/termprims/environments/publish-npm/deployment-branch-policies) cat "$MOCK_API_DIR/policy.json" ;;
	'repos/3leaps/termprims/rulesets?per_page=100') cat "$MOCK_API_DIR/rulesets.json" ;;
	repos/3leaps/termprims/rulesets/42) cat "$MOCK_API_DIR/ruleset.json" ;;
	repos/3leaps/termprims/immutable-releases)
		if [[ -f "$MOCK_API_DIR/immutable.json" ]]; then
			cat "$MOCK_API_DIR/immutable.json"
		else
			exit 1
		fi
		;;
	repos/3leaps/termprims/releases/tags/v0.1.2) cat "$MOCK_API_DIR/release.json" ;;
	*) exit 1 ;;
	esac
fi
EOF
chmod +x "$fixture_dir/bin/gh"

write_good() {
	cat >"$fixture_dir/api/env.json" <<'EOF'
{"name":"publish-npm","can_admins_bypass":false,"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true},"protection_rules":[{"type":"required_reviewers","reviewers":[{"type":"User","reviewer":{"login":"3leapsdave"}}]},{"type":"branch_policy"}]}
EOF
	cat >"$fixture_dir/api/policy.json" <<'EOF'
{"total_count":1,"branch_policies":[{"name":"v*","type":"tag"}]}
EOF
	cat >"$fixture_dir/api/rulesets.json" <<'EOF'
[{"id":42,"name":"Tag Publish Protection"}]
EOF
	cat >"$fixture_dir/api/ruleset.json" <<'EOF'
{"id":42,"name":"Tag Publish Protection","source_type":"Repository","source":"3leaps/termprims","target":"tag","enforcement":"active","conditions":{"ref_name":{"include":["refs/tags/v*"],"exclude":[]}},"rules":[{"type":"creation"},{"type":"deletion"},{"type":"non_fast_forward"},{"type":"update"}],"bypass_actors":[{"actor_id":null,"actor_type":"OrganizationAdmin","bypass_mode":"always"}]}
EOF
	cat >"$fixture_dir/api/immutable.json" <<'EOF'
{"enabled":true}
EOF
	cat >"$fixture_dir/api/release.json" <<'EOF'
{"tag_name":"v0.1.2","draft":false,"immutable":true}
EOF
}

run_preflight() {
	env -u GH_HOST -u GH_REPO -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN -u GITHUB_ACTIONS \
		PATH="$fixture_dir/bin:$PATH" MOCK_API_DIR="$fixture_dir/api" \
		"$root/scripts/release-github-preflight.sh"
}

write_good
run_preflight >/dev/null

# can_admins_bypass=true rejected.
sed 's/"can_admins_bypass":false/"can_admins_bypass":true/' "$fixture_dir/api/env.json" >"$fixture_dir/api/env.tmp"
mv "$fixture_dir/api/env.tmp" "$fixture_dir/api/env.json"
expect_fail_with 'can_admins_bypass=false' run_preflight

# Wrong tag policy rejected.
write_good
sed 's/"type":"tag"/"type":"branch"/' "$fixture_dir/api/policy.json" >"$fixture_dir/api/policy.tmp"
mv "$fixture_dir/api/policy.tmp" "$fixture_dir/api/policy.json"
expect_fail_with 'tag pattern v\*' run_preflight

# immutable_releases disabled rejected.
write_good
printf '{"enabled":false}\n' >"$fixture_dir/api/immutable.json"
expect_fail_with 'immutable_releases is not enabled' run_preflight

# Actions fallback accepts .immutable == true and rejects .immutable == false.
write_good
rm -f "$fixture_dir/api/immutable.json"
env -u GH_HOST -u GH_REPO -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
	GITHUB_ACTIONS=true TERMPRIMS_RELEASE_TAG=v0.1.2 \
	PATH="$fixture_dir/bin:$PATH" MOCK_API_DIR="$fixture_dir/api" \
	"$root/scripts/release-github-preflight.sh" >/dev/null

printf '{"tag_name":"v0.1.2","draft":false,"immutable":false}\n' >"$fixture_dir/api/release.json"
expect_fail_with 'not immutable' \
	env -u GH_HOST -u GH_REPO -u GH_ENTERPRISE_TOKEN -u GITHUB_ENTERPRISE_TOKEN \
	GITHUB_ACTIONS=true TERMPRIMS_RELEASE_TAG=v0.1.2 \
	PATH="$fixture_dir/bin:$PATH" MOCK_API_DIR="$fixture_dir/api" \
	"$root/scripts/release-github-preflight.sh"

echo '[ok] release-github-preflight'
