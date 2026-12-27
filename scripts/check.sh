#!/usr/bin/env bash
# usage: scripts/check.sh dev|overlay
# Why two runners, and what each may not lose: docs/DECISIONS.md, the-gate-is-one-script-two-runners
set -Eeuo pipefail
# No caller's environment says a gate was recorded, here or in any child (card 702).
unset GATE_RECORDED

cd "$(dirname "$0")/.."
here=$(pwd -P)

# Both files on every `docker compose` below: a run builds a missing image, and
# docker-compose.yml alone names production's tag. docs/DECISIONS.md
export COMPOSE_FILE="$here/docker-compose.yml:$here/docker-compose.ci.yml"

# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "$here/scripts/lib/gate/deploy-lib.sh"
deploy_lib_ready || exit 1
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/ledger.sh
. "$DEPLOY_LIB/ledger.sh"

# Filtered until the arguments and the stack have been vetted, so a run that
# dies in its own usage or refuses the box it found records nothing at all.
GATE_FILTERED=1

# CI_GIT is a COMMAND WITH ARGUMENTS, so $GIT is unquoted on purpose; it carries
# its own -C, so no call site below adds one. docs/DECISIONS.md, the-gate-scans-for-secrets-over-gits-view-of-the-tree
GIT=${CI_GIT:-git}
GATE_LEDGER_GIT="${GIT}"
# The commit this run judges, pinned before any step (card 717); the ledger records no other.
gate_ledger_arm

mode=${1-}
if [ $# -ne 1 ] || { [ "$mode" != dev ] && [ "$mode" != overlay ]; }; then
    {
        printf 'usage: scripts/check.sh dev|overlay\n\n'
        printf '  dev      the stack is already up from this directory; the PHP steps\n'
        printf '           run inside it with `docker compose exec`.\n'
        printf '  overlay  one throwaway container per step, with its own vendor/,\n'
        printf '           bootstrap/cache and node_modules/ bind-overlaid; the runner\n'
        printf '           for a checkout with no stack up, and the one the deploy\n'
        printf '           script names when a head is not in the gate ledger yet. Run\n'
        printf '           it as root: it chowns its overlay to the uid the containers use.\n\n'
        printf 'The mode is not guessed, and it is the only argument. Name it.\n'
        printf 'CI_GIT names the git the secrets step lists the tree with. A run inside\n'
        printf '/var/www/orbit needs `git-as orbit -C /var/www/orbit`, because root git\n'
        printf 'cannot read that checkout at all; unset, it is plain `git`. Its -C, if it\n'
        printf 'carries one, must be THIS checkout: the list and the copy are paired.\n'
    } >&2
    exit 2
fi

# The step lists with $GIT and copies with `tar -C "$here"`; a seam pointing
# somewhere else would fill the copy from a tree nothing listed.
seam_dir=$(set -- $GIT; while [ $# -gt 0 ]; do case $1 in -C) printf '%s' "${2-}"; break ;; -C?*) printf '%s' "${1#-C}"; break ;; esac; shift; done)
if [ -n "$seam_dir" ] && [ "$(realpath -- "$seam_dir" 2>/dev/null)" != "$here" ]; then
    printf 'check.sh: CI_GIT points at %s but this script runs in %s — the list and\n' "$seam_dir" "$here" >&2
    printf '  the copy would disagree.\n' >&2
    exit 2
fi

# 124 is GNU timeout on the host, 143 is BusyBox timeout in the test container.
docker_answer() {
    case $1 in
        124 | 143) printf 'timed out' ;;
        *) printf 'exited %s' "$1" ;;
    esac
}

# Refuses a stack brought up from another directory (a bare `docker compose` here is production's), and
# leaves this project's container ids in stack_ids; not the browser gate's guard: docs/DECISIONS.md.
stack_is_foreign() {
    local id from project rc
    foreign_reason=''

    rc=0
    stack_ids=$(timeout 10 docker compose ps -aq 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        foreign_reason="docker did not list this project's containers ($(docker_answer "$rc"))"
        return 0
    fi

    for id in $stack_ids; do
        rc=0
        from=$(timeout 10 docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$id" 2>/dev/null) || rc=$?
        if [ "$rc" -ne 0 ]; then
            foreign_reason="docker did not say where container $id was started from ($(docker_answer "$rc"))"
            return 0
        fi
        if [ -z "$from" ]; then
            foreign_reason="container $id carries no working-directory label, so where it was started from cannot be told"
            return 0
        fi
        from=$(readlink -f -- "$from" 2>/dev/null || printf '%s' "$from")
        if [ "$from" = "$here" ]; then continue; fi
        project=$(timeout 10 docker inspect --format '{{ index .Config.Labels "com.docker.compose.project" }}' "$id" 2>/dev/null || true)
        foreign_reason="compose project ${project:-?} has a container started from $from, not from $here"
        return 0
    done

    return 1
}

if stack_is_foreign; then
    {
        printf 'check.sh: %s.\n' "$foreign_reason"
        if [ "$mode" = overlay ]; then
            printf 'Refusing to run the gate against it. Overlay needs no stack up: name a project of\n'
            printf 'its own on the same command line, with nothing started under that name:\n'
        else
            printf 'Refusing to run the gate against it. Bring a sandbox stack up from THIS directory\n'
            printf 'and name it on the same command line (web is left out: it publishes 127.0.0.1:3085):\n'
            printf '  COMPOSE_PROJECT_NAME=orbit-<name> docker compose -f docker-compose.yml -f docker-compose.ci.yml build --pull app\n'
            printf '  COMPOSE_PROJECT_NAME=orbit-<name> docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d postgres redis app\n'
        fi
        printf '  COMPOSE_PROJECT_NAME=orbit-<name> bash scripts/check.sh %s\n' "$mode"
    } >&2
    exit 2
fi

GATE_FILTERED=0

work=''
gate=''
nonroot_tmp=''
# Docker creates a missing bind target as root; only those, and only empty. docs/DECISIONS.md, the-overlay-gate-removes-the-mount-points-it-caused
absent_mounts=()
for dir in vendor bootstrap/cache node_modules; do
    if [ "$mode" = overlay ] && [ ! -e "$here/$dir" ]; then absent_mounts+=("$dir"); fi
done
cleanup() {
    if [ -n "$work" ]; then rm -rf "$work"; fi
    if [ -n "$gate" ]; then rm -rf "$gate"; fi
    if [ -n "$nonroot_tmp" ]; then rm -rf "$nonroot_tmp"; fi
    for dir in "${absent_mounts[@]}"; do
        [ -d "$here/$dir" ] || continue
        rmdir -- "$here/$dir" 2>/dev/null || printf 'check.sh: left %s in place: absent when the gate started, and it could not rmdir it\n' "$here/$dir" >&2
    done
    if [ -n "$own_project" ] && ! remove_own_networks; then
        printf 'check.sh: left network(s) of compose project %s behind; list them: docker network ls --filter label=com.docker.compose.project=%s\n' "$own_project" "$own_project" >&2
        return 1
    fi
}
# `compose run --rm` leaves the networks it made; only a project this run found empty, never production's.
# decision: the-overlay-gate-removes-its-projects-networks
own_project=''
if [ "$mode" = overlay ] && [ -z "$stack_ids" ] && [ "${COMPOSE_PROJECT_NAME:-orbit}" != orbit ]; then
    own_project=$COMPOSE_PROJECT_NAME
fi
remove_own_networks() {
    local nets net rc=0
    nets=$(timeout 10 docker network ls -q --filter "label=com.docker.compose.project=$own_project") || return 1
    for net in $nets; do
        timeout 10 docker network rm "$net" >/dev/null || rc=1
    done
    return "$rc"
}
trap 'gate_rc=$?; cleanup || exit $((gate_rc ? gate_rc : 1))' EXIT

# The ledger is written from this shell. An EXIT trap reads teardown's $?, which
# is how a half-run gate once recorded itself green. docs/DECISIONS.md
gate_record() {
    [ "${GATE_RECORDED:-0}" -eq 0 ] || return 0
    GATE_RECORDED=1
    if [ "$GATE_FILTERED" -eq 1 ]; then
        printf 'gate-ledger: a partial or refused run records nothing; scripts/deploy.sh wants a full scripts/check.sh\n' >&2
        return 0
    fi
    gate_ledger_record ci "$1" "${ORBIT_GATE_LOG:--}"
}

trap 'gate_record "$?"' ERR
# An explicit exit fires no ERR trap, so a refusal records its own red row.
gate_fail() { gate_record "$1"; exit "$1"; }

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$1"; }

# A suite that exits 0 having run nothing passes on its rc alone.
banner_suite() { # <script> <banner>
    local out rc=0
    out="$("$1" 2>&1)" || rc=$?
    printf '%s\n' "${out}"
    [ "${rc}" -eq 0 ] || { printf 'check.sh: %s failed (rc %s); its report is above\n' "$1" "${rc}" >&2; gate_fail 1; }
    [[ "${out}" == *"$2"* ]] || { printf 'check.sh: %s exited 0 without its banner [%s], so it ran none of its checks\n' "$1" "$2" >&2; gate_fail 1; }
}

# Overlay's Composer cache: kept across runs, shared by concurrent gates, never deleted by one.
# decision: the-overlay-gate-keeps-a-composer-cache
composer_cache=/var/cache/orbit-gate-composer

php_step() {
    if [ "$mode" = dev ]; then
        docker compose exec -T app "$@"
    else
        overlay_run app "$@"
    fi
}

overlay_run() {
    docker compose run --rm --no-deps -T \
        -v "$gate/vendor:/var/www/html/vendor" \
        -v "$gate/bootstrap-cache:/var/www/html/bootstrap/cache" \
        "$@"
}

# The one step the cache is mounted on: no test, script or plugin runs beside it, which guards accidents, not a hostile branch.
composer_download() {
    overlay_run -v "$composer_cache:/composer-cache" -e COMPOSER_CACHE_DIR=/composer-cache \
        -e COMPOSER_VENDOR_DIR=/var/www/html/vendor -e COMPOSER_BIN_DIR=/var/www/html/vendor/bin \
        app composer install --no-interaction --no-progress --no-scripts --no-plugins
}

composer_failed() { # <rc>
    printf 'check.sh: Composer could not download or install packages (GitHub rate limit or network, rc %s); nothing was tested.\n' "$1" >&2
    gate_fail "$1"
}

# npm's `.package-lock.json` marks a finished install, not which lock it was; the lock's hash,
# taken before `npm ci` and kept inside node_modules/, does. docs/DECISIONS.md, the-gate-installs-when-the-lock-moved
node_lock_ok='[ "$(head -c 256 node_modules/.package-lock.sha256 2>/dev/null)" = "$(sha256sum package-lock.json)" ]'
node_install="$node_lock_ok"' || { sum=$(sha256sum package-lock.json) && npm ci --no-audit --fund=false && printf "%s\n" "$sum" >node_modules/.package-lock.sha256; }'
node_verify="$node_lock_ok"' || { echo "check.sh: node_modules/ still does not match package-lock.json after npm ci" >&2; exit 1; }'

node_step() {
    if [ "$mode" = dev ]; then
        docker compose --profile build run --rm --entrypoint sh \
            assets -c "set -e; $node_install; $node_verify; $1"
    else
        docker compose --profile build run --rm --entrypoint sh \
            -v "$gate/node_modules:/var/www/html/node_modules" \
            assets -c "set -e; $node_install; $node_verify; $1"
    fi
}

step 'Decisions (W7, decisions-check.sh)'
# First because cheapest: a host read of the canonical clone, like the T9 step, and not vendored.
if [[ "$(declare -p DECISIONS_BASE_REF 2>/dev/null)" =~ ^declare\ -[a-zA-Z]*x ]]; then
    printf 'check.sh: DECISIONS_BASE_REF is exported, so the W7 check would compare against it instead of origin/main. Unset it and run the gate again.\n' >&2
    gate_fail 1
fi
DECISIONS_GIT="$GIT" bash /srv/engineering-standards/scripts/decisions-check.sh "$here"

step 'The test-scope declaration (scripts/test-scope-test.sh)'
DEPLOY_LIB="$DEPLOY_LIB" bash -- "$here/scripts/test-scope-test.sh" "$here/.fleet/test-scope"

step 'Unzip deleted after every apk change (dockerfile-unzip-check.sh)'
# A host read of the canonical clone, like the W7 step. docs/DECISIONS.md, composer-extracts-with-ziparchive-not-unzip
sh /srv/engineering-standards/scripts/dockerfile-unzip-check.sh --stages 1 "$here/docker/app/Dockerfile"

step 'ShellCheck (shell scripts)'
# Listed the way the secrets step lists, and for the same reason: an untracked
# editor backup is not the branch. docs/DECISIONS.md, the-gate-lints-shell-at-warning
shell_files=()
while IFS= read -r -d '' file; do
    case $file in *.sh) shell_files+=("$file"); continue ;; esac
    if head -2 "$file" | grep -qE '^#!.*sh|^# shellcheck shell='; then shell_files+=("$file"); fi
done < <($GIT ls-files -z --cached -- scripts)

if [ ${#shell_files[@]} -eq 0 ]; then
    printf 'check.sh: git listed no shell script under scripts/, so this step linted nothing.\n' >&2
    gate_fail 1
fi

# The shared lib is mounted at its box path so -x reads what the gate sources from it.
docker run --rm --network none -v "$here:/mnt:ro" -v "$DEPLOY_LIB:$DEPLOY_LIB:ro" -w /mnt koalaman/shellcheck:v0.11.0 \
    -x -S warning "${shell_files[@]}"

if [ "$mode" = overlay ]; then
    step 'Overlay (dev dependencies, outside the live vendor/)'
    # Another gate may be mid-run in one of these. docs/DECISIONS.md, the-overlay-gate-deletes-no-other-runs-scratch
    others=$(compgen -G '/var/tmp/orbit-gate.*' || true)
    if [ -n "$others" ]; then
        printf 'check.sh: %s other /var/tmp/orbit-gate.* found, not removed: another gate may own them; remove by name: %s\n' \
            "$(wc -l <<<"$others")" "$(paste -sd ' ' <<<"$others")" >&2
    fi
    # bootstrap/cache is overlaid too: `composer install` runs package:discover,
    # whose provider list would otherwise 500 the live --no-dev app on next boot.
    gate=$(mktemp -d /var/tmp/orbit-gate.XXXXXXXX)
    mkdir -p "$gate/vendor" "$gate/bootstrap-cache" "$gate/node_modules"
    chown -R 115:119 "$gate"
    install -d -o 115 -g 119 -m 755 -- "$composer_cache"
    # storage/ is the app's own writable directory, not a build product, so it is
    # handed over rather than overlaid. docs/DECISIONS.md, worktrees-live-outside-the-served-tree
    chown -R -P 115:119 "$here/storage"
    # Unconditionally: compose builds a MISSING image and never a stale one, so
    # without this every step below runs whatever the box holds. docs/DECISIONS.md
    docker compose build --pull app
    # Composer copies an archive into its cache in place, so one gate downloads at a time.
    exec 9>>"$composer_cache.lock"
    flock -w 900 9 || { printf 'check.sh: could not take %s.lock within 15 minutes; nothing was tested.\n' "$composer_cache" >&2; gate_fail 1; }
    composer_download || composer_failed $?
    exec 9>&-
    # vendor/ now matches the lock, so this downloads nothing; it runs the plugins and scripts, cache unmounted.
    php_step composer install --no-interaction --no-progress || composer_failed $?
fi

step 'No world-writable path under vendor/ (vendor-perms-check.sh)'
# On stdin, because the app container does not mount the canonical clone.
vendor_check=/srv/engineering-standards/scripts/vendor-perms-check.sh
if [ ! -s "$vendor_check" ]; then
    printf 'check.sh: %s is missing or empty, and "sh -s" over an\n' "$vendor_check" >&2
    printf '  empty stdin exits 0 having judged nothing. A skipped check is a silent pass.\n' >&2
    gate_fail 1
fi
vendor_rc=0
vendor_report=$(php_step sh -s vendor <"$vendor_check" 2>&1) || vendor_rc=$?
printf '%s\n' "$vendor_report"
if [ "$vendor_rc" -ne 0 ]; then gate_fail "$vendor_rc"; fi
# A script cut short exits 0 too, so its own count line is the evidence.
if ! grep -qE '^world-writable paths under vendor/: 0 of [0-9]+$' <<<"$vendor_report"; then
    printf 'check.sh: the vendor check printed no "world-writable paths under vendor/: 0 of N"\n' >&2
    printf '  line, so it judged nothing. That is not a pass.\n' >&2
    gate_fail 1
fi

step 'Gitleaks (secrets)'
# git's view of the tree, copied out: a gitignored .env is never in $work/scan.
# docs/DECISIONS.md: the-gate-scans-for-secrets-over-gits-view-of-the-tree
work=$(mktemp -d)
mkdir "$work/scan"

$GIT ls-files -z --cached --others --exclude-standard >"$work/list"
if [ ! -s "$work/list" ]; then
    printf 'check.sh: git listed no file to scan in %s. The secrets\n' "$here" >&2
    printf '  step would have scanned nothing and reported no leaks. That is\n' >&2
    printf '  a failure.\n' >&2
    gate_fail 1
fi
if grep -qzE '(^|/)\.gitleaks(\.toml|ignore)$' "$work/list"; then
    printf 'check.sh: the tree carries a gitleaks allowlist file, which would let\n' >&2
    printf '  the scanned code decide what the scanner may find. Delete it.\n' >&2
    gate_fail 1
fi

tar -C "$here" --null -T "$work/list" -cf - | tar -xf - -C "$work/scan"
# Belt-and-braces: reachable only if the list assertion above is removed.
if [ -z "$(ls -A "$work/scan")" ]; then
    printf 'check.sh: the scan directory came out empty. Refusing to call that\n' >&2
    printf '  clean.\n' >&2
    gate_fail 1
fi

docker run --rm --network none -v "$work/scan:/scan:ro" zricethezav/gitleaks:v8.30.1 \
    dir /scan --no-banner --redact --verbose --ignore-gitleaks-allow

step 'Pint (code style)'
php_step vendor/bin/pint --test

step 'Guard diff reads (scripts/guard-lint.sh)'
# A host step for the reason the ones below are: the fleet's linter is on this box
# and in no image. docs/DECISIONS.md, the-gate-lints-every-guards-diff-reads
"$here/scripts/guard-lint.sh"

step 'The deploy lib and this gate (scripts/deploy-lib-test.sh, scripts/check-test.sh, scripts/mutant-verdict-test.sh)'
# Host steps as root, each handed the tree it judges: they read the deploy lib from root's
# clone and run this script against fakes. docs/DECISIONS.md, deploy-lib-is-not-vendored
bash -- "$here/scripts/deploy-lib-test.sh" "$here"
bash -- "$here/scripts/check-test.sh" "$here"
bash -- "$here/scripts/mutant-verdict-test.sh" "$here"

step 'The deploy script (scripts/deploy-test.sh)'
bash -- "$here/scripts/deploy-test-guards-test.sh"
banner_suite "$here/scripts/deploy-test.sh" 'deploy-test: all checks passed'
banner_suite "$here/scripts/verify-test.sh" 'verify-test: all checks passed'

step 'The deploy-test cases that run as nobody (scripts/deploy-test-nonroot.sh)'
# They refuse root; nobody writes only in this 1777 dir. decision: deploy-test-runs-literal-paths-under-one-root
nonroot_tmp=$(mktemp -d /var/tmp/orbit-nonroot.XXXXXXXX)
chmod 1777 "$nonroot_tmp"
runuser -u nobody -- env TMPDIR="$nonroot_tmp" bash -- "$here/scripts/deploy-test-nonroot.sh"

step 'The worktree script (scripts/worktree-test.sh)'
# A host step for the reason the one above is: shell testing shell, against a
# throwaway clone with a fake docker and a fake git on its PATH.
"$here/scripts/worktree-test.sh"

step 'The browser gate makes its files as the app user (scripts/e2e-env-test.sh)'
# A host step for the same reason: shell testing shell, in temp directories only.
bash -- "$here/scripts/e2e-env-test.sh"

step 'The browser gate end to end against a fake docker (scripts/e2e-gate-test.sh)'
bash -- "$here/scripts/e2e-gate-test.sh" "$here"

step 'The mutant harness cap ends what ignores TERM (scripts/run-capped-test.sh)'
bash -- "$here/scripts/run-capped-test.sh"

step 'The case filter a mutant runs under (scripts/check-filter-test.sh)'
runuser -u nobody -- bash -- "$here/scripts/check-filter-test.sh"

step 'Image tags (T9)'
# A host step: the canonical clone is on this box and inside no container.
# docs/DECISIONS.md, the-gate-is-one-script-two-runners
tag_check=/srv/engineering-standards/scripts/gate-image-tags.sh
if [ ! -x "$tag_check" ]; then
    printf 'check.sh: %s is missing or not executable, so nothing read which image\n' "$tag_check" >&2
    printf '  tags this gate builds. A skipped check is a silent pass.\n' >&2
    gate_fail 1
fi

if ! tag_report=$("$tag_check" "$here" 2>&1); then
    printf '%s\n' "$tag_report" >&2
    gate_fail 1
fi
printf '%s\n' "$tag_report"

# It exits 0 over a root with no compose file, so its status alone is not evidence.
case "$tag_report" in
    *'built tags:'*) ;;
    *)
        printf 'check.sh: the image-tag check counted no built tags in %s, so it\n' "$here" >&2
        printf '  examined nothing. That is not a pass.\n' >&2
        gate_fail 1
        ;;
esac

# `built tags:` is printed even when it counts none, and this repository builds an
# app image on both sides, so the number is read too. docs/DECISIONS.md
built=$(printf '%s\n' "$tag_report" | sed -n 's/^ *built tags: *\([0-9][0-9]*\).*/\1/p')
if ! printf '%s' "$built" | grep -qE '^[0-9]+$' || [ "$built" -eq 0 ]; then
    printf 'check.sh: the image-tag check counted %s built image tag(s) in %s,\n' \
        "${built:-no}" "$here" >&2
    printf '  and this repository builds one on both sides. A zero or an unreadable count means\n' >&2
    printf '  it read something other than this tree, so its exit code says nothing about T9.\n' >&2
    gate_fail 1
fi

# The count line is read, not the "unresolved and not judged" phrase: that phrase
# is printed only on an ok line that counted a built tag. docs/DECISIONS.md
unresolved=$(printf '%s\n' "$tag_report" \
    | sed -n 's/^ *images: *[0-9][0-9]* resolved, *\([0-9][0-9]*\) unresolved.*/\1/p')
if [ "$unresolved" != 0 ]; then
    printf 'check.sh: the image-tag check left %s image value(s) unjudged in %s,\n' \
        "${unresolved:-an unreadable number of}" "$here" >&2
    printf '  or stopped printing the count line this reads. An unjudged value is where a gate\n' >&2
    printf '  tag aimed at production sits unseen; the report above names its file and line.\n' >&2
    gate_fail 1
fi

step 'Stock images at their package floors (scripts/stock-image-floors.sh)'
# Built in both runners, as the overlay builds app. docs/DECISIONS.md, the-stock-images-are-built-to-their-package-floors
bash -- "$here/scripts/apk-floors-test.sh" "$here"
docker compose build --pull web
bash -- "$here/scripts/stock-image-floors.sh" orbit/web:ci

step 'Deploy mutants (scripts/deploy-mutants.sh)'
# A host step, like the harness it breaks: every guard in deploy-test.sh must go
# red once, and a mutation that changed no file counts as missed.
"$here/scripts/deploy-mutants.sh"

step 'Composer advisories'
# --locked --no-dev: an advisory against phpunit or pint is not on the site.
php_step composer audit --locked --no-dev --abandoned=report

step 'Deptrac (architecture layers)'
php_step vendor/bin/deptrac analyse --no-progress --no-cache --fail-on-uncovered

step 'PHPStan (static analysis, level 8)'
# Larastan boots the framework to read the models; the default 128M is not enough.
php_step vendor/bin/phpstan analyse --no-progress --memory-limit=512M

step 'npm advisories'
# The dev half is audited too: vite builds the shipped bundle out of node_modules,
# so a dev dependency's advisory can be on the site. docs/DECISIONS.md, npm-audit-allowlist
node_step 'sh scripts/tests/npm-audit-allowlist.sh || exit 1; report=$(mktemp); trap "rm -f -- \"\$report\"" EXIT; rc=0; npm audit --audit-level=high --json >"$report" || rc=$?; node scripts/lib/npm-audit-allowlist.mjs scripts/audit-allowlist.txt "$rc" <"$report"'

step 'ESLint (front end)'
node_step 'npm run lint'

step 'Vitest (front-end unit tests)'
node_step 'npm run test:js'

step 'PHPUnit'
php_step php artisan test

printf '\n\033[1;32m==> all checks passed (%s runner)\033[0m\n' "$mode"

# Set in this shell on the one path that reaches it: the ledger records rc 0 only
# when the suite itself says so.
GATE_SUITE_PASSED=1
gate_record 0
