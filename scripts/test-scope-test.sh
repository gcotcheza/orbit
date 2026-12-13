#!/usr/bin/env bash
# What .fleet/test-scope declares, read by the deploy library's own classifier. $1: the declaration to test.
# DEPLOY_LIB: root's clone of the lib, which check.sh sets after deploy_lib_ready has passed it.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
decl_file=${1:-$root/.fleet/test-scope}
[ -r "$decl_file" ] || { printf 'test-scope: cannot read %s\n' "$decl_file" >&2; exit 1; }
[ -s "${DEPLOY_LIB:?names the deploy lib to read}/ledger.sh" ] || { printf 'test-scope: no ledger.sh in %s\n' "$DEPLOY_LIB" >&2; exit 1; }
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/ledger.sh
. "$DEPLOY_LIB/ledger.sh"
decl=$(cat "$decl_file")

ran=0 failed=0
expect() { # SCOPE PATH... — the scope a diff of those paths must get
    local want=$1
    shift
    test_scope_classify "$decl" <<<"$(printf '%s\n' "$@")"
    ran=$((ran + 1))
    if [ "$SCOPE" = "$want" ]; then
        printf 'ok   %s is %s\n' "$*" "$want"
    else
        failed=$((failed + 1))
        printf 'FAIL %s: wanted %s, got %s (%s)\n' "$*" "$want" "$SCOPE" "$SCOPE_WHY"
    fi
}

# Each alone, so one path moved to another scope turns its own case red.
for docs in design/README.md design/screenshots/x.png README.md; do
    expect docs "$docs"
done
for nonui in docs/API.md docs/GO-LIVE.md docs/DECISIONS.md CLAUDE.md .claude/commands/deploy.md \
    scripts/check.sh scripts/check-test.sh scripts/test-scope-test.sh scripts/deploy.sh scripts/deploy-test.sh \
    scripts/deploy-lib-test.sh scripts/deploy-mutants.sh scripts/mutant-verdict-test.sh scripts/docs-only.sh \
    scripts/verify.sh scripts/verify-test.sh scripts/worktree.sh scripts/worktree-test.sh scripts/guard-lint.sh \
    scripts/run-capped-test.sh scripts/check-filter-test.sh scripts/lib/gate/check-filter.sh \
    scripts/lib/gate/run-capped.sh scripts/lib/gate/apk-floors.sh scripts/apk-floors-test.sh \
    scripts/stock-image-floors.sh scripts/audit-allowlist.txt scripts/lib/npm-audit-allowlist.mjs \
    scripts/tests/npm-audit-allowlist.sh scripts/hooks/pre-commit scripts/install-hooks.sh; do
    expect non-ui "$nonui"
done
expect docs design/README.md README.md
expect non-ui docs/E2E.md scripts/check.sh README.md
for ui in app/Domain/Fare.php resources/js/app.js public/index.php routes/web.php config/app.php \
    database/migrations/x.php tests/Feature/X.php e2e/specs/x.spec.js composer.lock package.json \
    Dockerfile docker-compose.yml docker/nginx/default.conf scripts/e2e.sh scripts/e2e-gate-test.sh \
    scripts/lib/e2e-env.sh scripts/lib/gate/deploy-lib.sh scripts/lib/gate/lane-work-dir.sh .fleet/test-scope; do
    expect ui "$ui"
done
expect ui scripts/check.sh resources/js/app.js

printf '%s cases, %s failed\n' "$ran" "$failed"
[ "$ran" -eq 56 ] || { printf 'test-scope: ran %s cases, expected 56\n' "$ran" >&2; exit 1; }
[ "$failed" -eq 0 ]
