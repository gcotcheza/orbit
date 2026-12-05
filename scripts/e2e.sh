#!/usr/bin/env bash
# =============================================================================
# Orbit — the browser gate
# =============================================================================
#   scripts/e2e.sh [--keep] [--fresh-env] [--down] [-- <playwright args>]
#
# Builds a throwaway copy of production, seeds it with fake fares, drives a real
# Chromium through eight user journeys against it, and destroys it again.
#
# WHY THIS EXISTS. `scripts/check.sh` proves the PHP is well-typed, the styles
# are consistent and the units pass. None of that has ever seen a screen. The
# globe is a WebGL canvas whose failure mode is a black circle; the calendar is
# a grid whose failure mode is 31 identical cells; a 401 from an interceptor is
# a login screen nobody asked for. Every one of those passes every test in
# check.sh. This script is the one that looks.
#
#   1. generate its env in /run/orbit-e2e if it is not there (fresh APP_KEY, throwaway database
#      password, a seeded login that exists nowhere else)
#   2. build the sandbox's own images (`orbit/app:e2e`, `orbit/web:e2e`), and install vendor/ and
#      node_modules/ unless each matches its lock, and make sure public/build/ is present
#   3. `up -d --wait` the orbit-e2e stack on 127.0.0.1:3185
#   4. migrate, then seed — including the 60-day fake price backfill, so the
#      charts and the calendar have something to draw
#   5. run Playwright inside the official image, on the sandbox's own bridge
#      network — never the host's; docs/DECISIONS.md says why
#   6. `down -v`: containers, network and the in-RAM database, gone
#
# ⚠ RUN IT AS ROOT, NOT as `sudo -u orbit`. Talking to /var/run/docker.sock is
#   a group membership `orbit` does not have, and the env is root's own copy.
#   This script writes, chowns and chmods nothing in the checkout as root:
#   e2e/'s directories and, if missing, the empty `.env` the env copy is
#   mounted over are made as 115:119 (= the host `orbit` user), so the
#   checkout must be 115's (run from a root-owned worktree, it clones HEAD into a
#   115-owned lane and runs on it from root's own copies of scripts/, the compose
#   files and the build contexts); the app, web and browser containers run as
#   115:119, postgres and redis as their own users. The env lives outside the
#   checkout, in /run/orbit-e2e/<project>/e2e.env (0640 root:119), because
#   compose and the docker daemon follow a link planted in the checkout.
#
# ⚠ IT NEEDS ~2 GB OF DISK for the Playwright image the first time it runs.
#   That image carries the browsers; it is pulled once and cached.
#
# Flags:
#   --keep        leave the stack up afterwards (it stays on 127.0.0.1:3185 and
#                 `--down` tears it down later). For looking at a failure by
#                 hand — the run's traces are in e2e/artifacts/.
#   --fresh-env   regenerate the env even though one exists. New key, new
#                 password, new seeded login.
#   --down        tear the stack down and exit. Runs nothing.
#   --            everything after it goes to `playwright test`, e.g.
#                 `scripts/e2e.sh -- specs/globe.spec.js --headed`
# =============================================================================
set -Eeuo pipefail
# No caller's environment says a gate was recorded, here or in any child (card 702).
unset GATE_RECORDED
# Compose interpolates it into a mount: only the constant below may name it (card 1672).
unset E2E_ENV_MOUNT

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
# Where root reads the compose files and build contexts: its own copies beside a lane's tree, else the tree.
CONFIG_DIR="$(cd "${SCRIPTS}/.." && pwd)"
cd "${E2E_LANE_TREE:-${CONFIG_DIR}}"
ROOT="$PWD"

# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "${SCRIPTS}/lib/gate/deploy-lib.sh"
deploy_lib_ready || exit 1
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/ledger.sh
. "${DEPLOY_LIB}/ledger.sh"
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/compose.sh
. "${DEPLOY_LIB}/compose.sh"
# shellcheck source=scripts/lib/e2e-env.sh
. "${SCRIPTS}/lib/e2e-env.sh"
# A lane run is root's copies judging the uid-115 tree beside them, so the two must match.
if [ -n "${E2E_LANE_TREE:-}" ]; then
    e2e_lane_copy_matches "$CONFIG_DIR" "$ROOT" || exit 1
    e2e_lane_config_ok "$CONFIG_DIR" || exit 1
fi
APP_UID='115'
APP_GID='119'
E2E_LANE_ROOT=/srv/worker-scratch
# A root-owned tree (a worktree) runs from its own uid-115 clone. decision: e2e-runs-a-root-worktree-from-a-uid-115-clone
if [ -z "${E2E_LANE_TREE:-}" ] && [ "$(id -u)" -eq 0 ] && [ "$(stat -L -c %u -- "$ROOT")" = 0 ]; then
    lane_rc=0
    e2e_lane_rerun "$ROOT" "$E2E_LANE_ROOT" "$APP_UID" "$APP_GID" "$@" || lane_rc=$?
    exit "$lane_rc"
fi
[ -n "${E2E_LANE_TREE:-}" ] || [ "$(id -u)" -ne 0 ] || e2e_lane_not_direct "$ROOT" "$E2E_LANE_ROOT" "$@" || exit 1
# Root's git refuses this uid-115 tree, so the ledger names HEAD as its owner; no caller's git is read.
GATE_LEDGER_GIT="git-as orbit -C ${ROOT}"
# The commit this run judges, pinned before any step; the ledger records no other.
gate_ledger_arm

# Filtered until the flags and the pre-flight say otherwise, so a run that dies
# in its own arguments or on a box it cannot use records nothing at all.
GATE_FILTERED=1

# The ledger is written from this shell, after teardown. An EXIT trap would read
# teardown's $? instead of the suite's. docs/DECISIONS.md
gate_record() {
    [ "${GATE_RECORDED:-0}" -eq 0 ] || return 0
    GATE_RECORDED=1
    if [ "$GATE_FILTERED" -eq 1 ]; then
        printf 'gate-ledger: a partial or filtered run records nothing; scripts/deploy.sh wants a full scripts/e2e.sh\n' >&2
        return 0
    fi
    gate_ledger_record e2e "$1" "${ORBIT_GATE_LOG:--}"
}

# Pinned, and it has to be: the browsers live in the IMAGE and the driver that
# speaks to them lives in package.json. Playwright refuses to run a driver
# against browsers it did not ship with, so these two versions move together or
# not at all. See docs/E2E.md.
PLAYWRIGHT_VERSION='1.64.1'
PLAYWRIGHT_IMAGE="mcr.microsoft.com/playwright:v${PLAYWRIGHT_VERSION}-noble"

# The hostname the app answers to — production's own name, not `localhost`. On the
# sandbox's network it is an alias on the web container (docs/E2E.md).
E2E_HOST='flights.ghiecode.io'

# E2E_APP_PORT is what the browser connects to, the web sidecar's own listen port.
# E2E_PORT is the loopback publication, which only a person uses.
E2E_APP_PORT='8080'
E2E_PORT='3185'
E2E_PROJECT='orbit-e2e'

# THE INSTANT THE WHOLE SANDBOX RUNS AT, app and browser alike. Changing it invalidates
# every committed baseline — see docs/E2E.md "A frozen clock".
E2E_FIXED_NOW='2026-08-23T09:00:00+02:00'

# NOT `orbit/app:latest`: that tag is what docker-compose.yml's three PHP services
# boot, and this stack rebuilds its own image (docker-compose.e2e.yml).
APP_IMAGE='orbit/app:e2e'

# Root's copy, never a checkout file: compose and docker follow links (card 716).
E2E_ENV_ROOT=/run/orbit-e2e
E2E_ENV_DIR="${E2E_ENV_ROOT}/${E2E_PROJECT}"
E2E_ENV_MOUNT="${E2E_ENV_DIR}/e2e.env"
export E2E_ENV_MOUNT

if [ -n "${E2E_LANE_TREE:-}" ]; then
    e2e_lane_compose "$E2E_PROJECT" "$ROOT" "$CONFIG_DIR" "$E2E_ENV_MOUNT"
    COMPOSE=("${E2E_COMPOSE[@]}")
    DOWN_LINE="$(e2e_lane_line "$ROOT" "$SCRIPTS" --down)"
else
    COMPOSE=(docker compose -p "$E2E_PROJECT" -f docker-compose.e2e.yml --env-file "${E2E_ENV_MOUNT}")
    DOWN_LINE='scripts/e2e.sh --down'
fi

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$1"; }
note() { printf '    %s\n' "$1"; }
fail() { printf '\n\033[1;31m==> %s\033[0m\n' "$1" >&2; exit 1; }

KEEP=0
FRESH_ENV=0
DOWN_ONLY=0
PW_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --keep)       KEEP=1 ;;
        --fresh-env)  FRESH_ENV=1 ;;
        --down)       DOWN_ONLY=1 ;;
        --)           shift; PW_ARGS=("$@"); break ;;
        -h|--help)    sed -n '2,50p' "$0"; exit 0 ;;
        *)            fail "unknown flag: $1 (use -- to pass arguments to playwright)" ;;
    esac
    shift
done

# The whole gate, or nothing is recorded: --keep leaves the stack up, --down runs
# no suite, and a playwright filter is a subset of it.
GATE_WHOLE=0
if [ "$KEEP" -eq 0 ] && [ "$DOWN_ONLY" -eq 0 ] && [ "${#PW_ARGS[@]}" -eq 0 ]; then
    GATE_WHOLE=1
fi

e2e_refuse_foreign_owner "$ROOT" "$APP_UID" || fail "this tree must be owned by uid ${APP_UID} (orbit)"
[ "$(id -u)" -eq 0 ] || fail "run this as root: the env is root's own copy in ${E2E_ENV_ROOT}"
e2e_refuse_links e2e e2e/artifacts e2e/baselines .env || fail 'a path this script writes is a link'
# The env copy is mounted over .env; a mount point the daemon makes for it is root's.
[ -e .env ] || e2e_as_owner "$APP_UID" "$APP_GID" install -m 600 /dev/null .env || fail 'could not make .env as the tree owner'
e2e_env_copy_dir "$E2E_ENV_ROOT" "$E2E_ENV_DIR" "$APP_GID" || fail "could not make ${E2E_ENV_DIR} root's alone"

# -----------------------------------------------------------------------------
# The e2e env — the sandbox's whole identity
# -----------------------------------------------------------------------------
# Generated rather than committed, and regenerated rather than edited. Three
# things in it are secrets that must never be production's: the APP_KEY (it
# decrypts session cookies), the database password, and the seeded account the
# tests sign in as. A committed file would be all three, shared, in git.
#
# It is BOTH compose's `--env-file` (for ${DB_PASSWORD} et al) and the app's own
# `.env` (bind-mounted over it — see docker-compose.e2e.yml), which is the same
# double duty the production `.env` does.
write_env_file() {
    local app_key db_password redis_password seed_password
    app_key="base64:$(openssl rand -base64 32)"
    db_password="$(openssl rand -hex 24)"
    redis_password="$(openssl rand -hex 32)"
    seed_password="$(openssl rand -hex 16)"

    e2e_env_copy_write "$E2E_ENV_MOUNT" "$APP_GID" <<ENV || fail "could not write ${E2E_ENV_MOUNT}"
# =============================================================================
# GENERATED by scripts/e2e.sh — do not commit, do not edit, do not reuse.
# =============================================================================
# Every secret below was made up for a stack that lives for the length of one
# test run and is destroyed with \`down -v\` afterwards. None of them is
# production's, and the seeded login exists on no other box.
#
# Regenerate with: scripts/e2e.sh --fresh-env
# =============================================================================

# Read by docker-compose.e2e.yml as a required variable: it is what stops that
# file from ever being started against the checkout's real .env.
ORBIT_E2E=1

APP_NAME=Orbit
# PRODUCTION, not local. \`local\` would make Laravel's TrustHosts middleware
# inert (it short-circuits outside production), and the trusted-host list is one
# of the things this harness is here to exercise — the browser reaches the app
# under its real hostname precisely so that check runs for real.
APP_ENV=production
APP_KEY=${app_key}
APP_DEBUG=false
APP_URL=http://${E2E_HOST}:${E2E_APP_PORT}

ORBIT_TIMEZONE=Europe/Amsterdam

# THE FROZEN CLOCK — what makes the seeded world the same on every calendar day,
# and a screenshot baseline committable. docs/E2E.md "A frozen clock".
E2E_FIXED_NOW=${E2E_FIXED_NOW}

# The deterministic fake adapters, which is what production runs too until the
# provider keys exist (docs/PLAN.md). Same fares every run, so a screenshot
# baseline is a baseline rather than a lottery ticket.
ORBIT_PRICE_PROVIDER=fake
ORBIT_STATS_PROVIDER=fake

# THE REGEX PARSER, PINNED. config/orbit.php picks the Anthropic adapter the
# moment an ANTHROPIC_API_KEY is present, and a test suite must not spend
# somebody's metered tokens — or fail because a model phrased a chip
# differently this morning. rules.spec.js asserts exact chip text.
ORBIT_NLP_PARSER=regex

APP_MAINTENANCE_DRIVER=file
BCRYPT_ROUNDS=12

LOG_CHANNEL=stack
LOG_STACK=single
LOG_DEPRECATIONS_CHANNEL=null
LOG_LEVEL=debug

DB_CONNECTION=pgsql
DB_HOST=postgres
DB_PORT=5432
DB_DATABASE=orbit_e2e
DB_USERNAME=orbit_e2e
DB_PASSWORD=${db_password}

SESSION_DRIVER=database
# TEN YEARS, because the frozen clock stamps every cookie's expiry: at 120 minutes
# the suite would run as a guest on any later day. docs/E2E.md "A frozen clock".
SESSION_LIFETIME=5256000
SESSION_ENCRYPT=false
SESSION_PATH=/
SESSION_DOMAIN=null

# FALSE, and this is the one security-relevant setting the sandbox deliberately
# does not share with production. A \`Secure\` cookie is not stored by a browser
# on a plain-http origin at all, so with production's \`true\` every request
# after the login POST would arrive as a guest — a suite that fails for a reason
# that has nothing to do with the app. The sandbox is http because it is a
# loopback port with no certificate; TLS is the host nginx's job and the host
# nginx is not in this stack.
SESSION_SECURE_COOKIE=false
SESSION_SAME_SITE=lax

# Both spellings: Sanctum matches the Origin/Referer host INCLUDING the port,
# and the browser sends \`${E2E_HOST}:${E2E_APP_PORT}\`. It costs nothing here — the
# endpoints the SPA calls are in the \`web\` group, where the session is
# unconditional (routes/web.php) — but a list that is wrong for a reason nobody
# wrote down is a list that wastes an afternoon the day it starts mattering.
SANCTUM_STATEFUL_DOMAINS=${E2E_HOST}:${E2E_APP_PORT},${E2E_HOST}

BROADCAST_CONNECTION=log
FILESYSTEM_DISK=local

# SYNC, which is the reason this stack has no horizon and no scheduler. A job
# dispatched by a request runs inside that request, so a test that taps "create
# rule" can assert on the sweep's results on the next line instead of polling
# for a worker.
QUEUE_CONNECTION=sync
CACHE_STORE=redis

REDIS_CLIENT=phpredis
REDIS_HOST=redis
REDIS_PASSWORD=${redis_password}
REDIS_PORT=6379

MAIL_MAILER=log
MAIL_FROM_ADDRESS="flights@ghiecode.io"
MAIL_FROM_NAME="Orbit"

# THE SEEDED ACCOUNT. Not the owner's real address and not production's password:
# a suite that types the owner's real credentials into a form is a suite that
# leaks them into a trace file. \`.test\` is the reserved TLD for exactly this.
SEED_USER_EMAIL=e2e@orbit.test
SEED_USER_NAME=E2E
SEED_USER_PASSWORD=${seed_password}

HORIZON_DASHBOARD_TOKEN=
ENV
}

teardown() {
    local status=$?

    if [ "$KEEP" -eq 1 ]; then
        printf '\n\033[1;33m==> stack left up (--keep): http://%s:%s\033[0m\n' "$E2E_HOST" "$E2E_PORT"
        note "curl -H 'Host: ${E2E_HOST}' http://127.0.0.1:${E2E_PORT}/up"
        note "tear it down with: ${DOWN_LINE}"
        return $status
    fi

    step 'Tearing the sandbox down'
    local down_rc=0 down_err
    down_err=$("${COMPOSE[@]}" down -v --remove-orphans 2>&1 >/dev/null) || down_rc=$?
    if [ "$down_rc" -ne 0 ]; then
        # The env copy stays: `--down` needs it to retry.
        printf '%s\n' "$down_err" >&2
        printf '\n\033[1;31m==> compose down of %s failed (exit %s): its containers, network or volumes may be left; %s\033[0m\n' "$E2E_PROJECT" "$down_rc" "$DOWN_LINE" >&2
        [ "$status" -ne 0 ] || status=$down_rc
    else
        rm -rf -- "${E2E_ENV_DIR:?}"
    fi

    return $status
}

# -----------------------------------------------------------------------------
# --down: nothing else runs
# -----------------------------------------------------------------------------
if [ "$DOWN_ONLY" -eq 1 ]; then
    [ -f "$E2E_ENV_MOUNT" ] || { rm -rf -- "${E2E_ENV_DIR:?}"; fail "no ${E2E_ENV_MOUNT} — nothing to tear down"; }
    e2e_env_mount_ok "$E2E_ENV_ROOT" "$E2E_ENV_MOUNT" || exit 1
    step 'Tearing the sandbox down'
    "${COMPOSE[@]}" down -v --remove-orphans
    rm -rf -- "${E2E_ENV_DIR:?}"
    exit 0
fi

# -----------------------------------------------------------------------------
# Pre-flight
# -----------------------------------------------------------------------------
step 'Pre-flight'

docker info >/dev/null 2>&1 || fail 'cannot talk to docker — run this as root, not as `sudo -u orbit` (docker.sock is a group)'

# THE PORT CHECK IS NOT A FORMALITY. 3185 is this sandbox's and nothing else's,
# but a previous run left with --keep, or a stack somebody started by hand, will
# be sitting on it — and compose's own error for that is a wall of Go. Our own
# containers holding it is fine: `up` recreates them.
if ss -tlnH "sport = :${E2E_PORT}" 2>/dev/null | grep -q .; then
    if [ -z "$("${COMPOSE[@]}" ps -q web 2>/dev/null)" ]; then
        ss -tlnp "sport = :${E2E_PORT}" || true
        fail "port ${E2E_PORT} is taken by something that is not the orbit-e2e stack"
    fi
    note "port ${E2E_PORT} is held by this sandbox's own web container — it will be recreated"
else
    note "port ${E2E_PORT} is free"
fi

# Only a run left up with --keep, or one whose compose down failed, leaves a copy behind.
if [ ! -f "$E2E_ENV_MOUNT" ] || [ "$FRESH_ENV" -eq 1 ]; then
    write_env_file
    note "${E2E_ENV_MOUNT} generated (fresh key, fresh database password, fresh seeded login)"
    note "clock frozen at ${E2E_FIXED_NOW}"
else
    note "${E2E_ENV_MOUNT} already present (regenerate with --fresh-env)"
fi
e2e_env_mount_ok "$E2E_ENV_ROOT" "$E2E_ENV_MOUNT" || exit 1

# The project this repo deploys as, read from the file that pins it rather than
# retyped: a rename must break the deploy's own name before it reaches this guard.
DEPLOYED_PROJECT=$(sed -n 's/^name:[[:space:]]*//p' "${CONFIG_DIR}/docker-compose.yml" | head -1)

# Sets live_reason and returns 0 when this checkout must not be installed into —
# INCLUDING every case where docker cannot say, because the caller is the deploy.
checkout_is_live() {
    local ids id from volumes filter
    live_reason=''
    filter="label=com.docker.compose.project=${DEPLOYED_PROJECT}"

    if [ -z "$DEPLOYED_PROJECT" ]; then
        live_reason="docker-compose.yml carries no 'name:', so the deployed project cannot be named"
        return 0
    fi

    ids=$(timeout 10 docker ps -aq --filter "$filter" 2>/dev/null) || {
        live_reason="docker did not answer which checkout ${DEPLOYED_PROJECT} runs from"
        return 0
    }

    for id in $ids; do
        from=$(timeout 10 docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$id" 2>/dev/null) || {
            live_reason="docker did not answer where container ${id} was started from"
            return 0
        }
        if [ -z "$from" ]; then
            live_reason="container ${id} reports no working directory, so it cannot be ruled out"
            return 0
        fi
        from=$(readlink -f -- "$from" 2>/dev/null || printf '%s' "$from")
        if [ "$from" = "$ROOT" ]; then
            live_reason="project ${DEPLOYED_PROJECT} is serving this checkout"
            return 0
        fi
    done

    if [ -n "$ids" ]; then
        return 1
    fi

    volumes=$(timeout 10 docker volume ls -q --filter "$filter" 2>/dev/null) || {
        live_reason="docker did not answer whether ${DEPLOYED_PROJECT} still holds volumes"
        return 0
    }
    if [ -n "$volumes" ]; then
        live_reason="${DEPLOYED_PROJECT} has no containers but still holds its volumes, so the checkout it deploys cannot be told"
        return 0
    fi

    return 1
}

# A lane builds, and mounts nginx.conf, only from root's copies, as compose itself resolves them, under the fleet policy.
[ -z "${E2E_LANE_TREE:-}" ] || e2e_lane_resolved_checked "$CONFIG_DIR" "$ROOT" "$E2E_PROJECT" "$E2E_ENV_MOUNT" "${COMPOSE[@]}" || exit 1

# Built here rather than left to `up` below, because the vendor install is a
# one-off `docker run` against this tag and nothing else has created it; web
# because `up` builds a missing image and never a stale one.
step 'Building the sandbox images'
"${COMPOSE[@]}" build --pull app web

# Each needs its installer's finished-marker and the lock's hash, stamped inside the folder
# from before the install: a wiped folder forgets it, a moved lock no longer matches it.
installed_from() { # MARKER STAMP LOCK, read as the tree's owner, the stamp to 256 bytes; an unhashable lock never matches
    local sum
    [ -f "$1" ] && sum="$(e2e_as_owner "$APP_UID" "$APP_GID" sha256sum -- "$3")" \
        && [ "$(e2e_as_owner "$APP_UID" "$APP_GID" head -c 256 -- "$2" 2>/dev/null)" = "${sum}" ]
}

if ! installed_from vendor/autoload.php vendor/.composer-lock.sha256 composer.lock; then
    if checkout_is_live; then
        fail "vendor/ is missing or does not match composer.lock, and this checkout must not be installed into:
    ${live_reason}.
    A composer install here carries dev dependencies, and package:discover would write
    dev-only providers into the bootstrap/cache the live app boots from — every request
    500s on the next restart (docs/DECISIONS.md). Run the deploy's own --no-dev composer
    step instead, then re-run this script."
    fi
    step 'composer install'
    # composer keeps vendor/ through a failed install, so the old stamp goes first; the node install wipes its own folder.
    docker run --rm -u "${APP_UID}:${APP_GID}" -v "$ROOT":/var/www/html -w /var/www/html \
        "$APP_IMAGE" sh -c 'rm -f vendor/.composer-lock.sha256 && sum=$(sha256sum composer.lock) && composer install --no-interaction --no-progress && printf "%s\n" "$sum" >vendor/.composer-lock.sha256'
    installed_from vendor/autoload.php vendor/.composer-lock.sha256 composer.lock \
        || fail 'vendor/ still does not match composer.lock after composer install: the lock moved during it, or it wrote no stamp'
fi

if ! installed_from node_modules/.package-lock.json node_modules/.package-lock.sha256 package-lock.json; then
    step 'npm ci'
    docker run --rm -u "${APP_UID}:${APP_GID}" -e HOME=/tmp -e npm_config_cache=/tmp/.npm \
        -v "$ROOT":/var/www/html -w /var/www/html node:24.22.1-alpine \
        sh -c 'sum=$(sha256sum package-lock.json) && npm ci --no-audit --fund=false && printf "%s\n" "$sum" >node_modules/.package-lock.sha256'
    installed_from node_modules/.package-lock.json node_modules/.package-lock.sha256 package-lock.json \
        || fail 'node_modules/ still does not match package-lock.json after npm ci: the lock moved during it, or it wrote no stamp'
fi

vite_build_reason=''
vite_build_stale=0
if [ ! -f public/build/manifest.json ]; then
    vite_build_reason='no bundle'
else
    newer=$(find resources package-lock.json vite.config.js -newer public/build/manifest.json -print -quit) \
        || fail 'could not compare the bundle with its inputs'
    if [ -n "$newer" ]; then
        vite_build_reason='bundle older than its inputs'
        vite_build_stale=1
    fi
fi

if [ -n "$vite_build_reason" ]; then
    if [ "$vite_build_stale" = 1 ] && checkout_is_live; then
        fail "public/build/ is older than its inputs, and this checkout must not be rebuilt into:
    ${live_reason}.
    A rebuild here would overwrite the live public/build/ while the site serves it — a
    silent partial front-end deploy. Run the deploy's own asset-build step instead
    (docker compose --profile build run --rm assets), then re-run this script."
    fi
    step "vite build (${vite_build_reason})"
    docker run --rm -u "${APP_UID}:${APP_GID}" -e HOME=/tmp -e npm_config_cache=/tmp/.npm \
        -v "$ROOT":/var/www/html -w /var/www/html node:24.22.1-alpine \
        npm run build
fi

# The two directories the browser container writes into, made as its user
# BEFORE it starts. It runs as 115:119, so a root-owned e2e/ tree gives it EACCES
# on the first screenshot, which Playwright reports as a failing assertion.
# The deploy runbook's narrow find/chown pair is the repair.
#
# `baselines` is included even though a passing run only READS it: writing is
# exactly what `--update-snapshots` does, and that is the one run where being
# unable to is fatal.
e2e_hand_over_dirs "$APP_UID" "$APP_GID" || fail 'could not hand e2e/ to the browser user'

trap teardown EXIT
trap 'gate_record "$?"' ERR
[ "$GATE_WHOLE" -eq 0 ] || GATE_FILTERED=0

# -----------------------------------------------------------------------------
# The stack
# -----------------------------------------------------------------------------
step "Starting the sandbox (project ${E2E_PROJECT}, 127.0.0.1:${E2E_PORT})"
"${COMPOSE[@]}" up -d --wait

step 'Migrating'
"${COMPOSE[@]}" exec -T app php artisan migrate --force

# The seeder is the reason a screenshot has anything in it: the account, the
# airports, six watched routes and — because the price provider is the fake one
# — sixty mornings of history replayed through the ordinary poller. See
# database/seeders/FakeHistorySeeder.php for why that is reconstruction rather
# than fiction.
step 'Seeding (account, routes, 60 days of fake fares)'
"${COMPOSE[@]}" exec -T app php artisan db:seed --force

# -----------------------------------------------------------------------------
# The browser
# -----------------------------------------------------------------------------
# --network: the sandbox's own, never the host's, where any container restart on
#   this box aborts a navigation — docs/DECISIONS.md.
# --shm-size: Chromium's default 64 MB /dev/shm is not enough for a WebGL page
#   and the failure is a renderer that dies mid-test with no useful message.
# --memory: OOM PREVENTION, per the fleet E2E standard. THIS is the container the
#   browsers actually run in — the compose stack (docker-compose.e2e.yml) holds
#   app, web, postgres and redis, and no Chromium at all — so the 2 GB ceiling
#   belongs here rather than on a compose service. Uncapped, a Chromium swarm
#   rasterising a globe on the CPU is the box's largest single memory consumer
#   and takes the kernel's OOM killer to whatever else is running, the live site
#   included. Capped, the kernel kills the run instead of its neighbours.
# -u 115:119: artifacts land owned by the host `orbit` user, not by root.
E2E_NETWORK="$(docker network ls --filter "label=com.docker.compose.project=${E2E_PROJECT}" --format '{{.Name}}')"
[ "$(printf '%s' "$E2E_NETWORK" | grep -c .)" -eq 1 ] \
    || fail "docker names ${E2E_PROJECT} exactly one network or the browser joins the wrong one; it answered: ${E2E_NETWORK:-nothing}"

# Unanswered on this network, the name falls through to public DNS and the live
# site's Cloudflare address: the alias has to be what answers it.
WEB_ADDRESS="$(docker inspect --format "{{ (index .NetworkSettings.Networks \"${E2E_NETWORK}\").IPAddress }}" "$("${COMPOSE[@]}" ps -q web)" || true)"
RESOLVED="$("${COMPOSE[@]}" exec -T app getent hosts "$E2E_HOST" | awk '{ print $1; exit }' || true)"
[ -n "$WEB_ADDRESS" ] && [ "$RESOLVED" = "$WEB_ADDRESS" ] \
    || fail "${E2E_HOST} resolves to ${RESOLVED:-nothing} on ${E2E_NETWORK}, not to the web container (${WEB_ADDRESS:-no address})"

step 'Running Playwright'
note "browser network ${E2E_NETWORK}, app at http://${E2E_HOST}:${E2E_APP_PORT} (${RESOLVED})"
set +e
docker run --rm \
    --network "$E2E_NETWORK" \
    --shm-size=512m \
    --memory=2g \
    -u "${APP_UID}:${APP_GID}" \
    -e HOME=/tmp \
    -e npm_config_cache=/tmp/.npm \
    -e CI=1 \
    -e ORBIT_E2E_ENV=/run/orbit-e2e.env \
    -v "$ROOT":/work \
    -v "${E2E_ENV_MOUNT}":/run/orbit-e2e.env:ro \
    -w /work \
    "$PLAYWRIGHT_IMAGE" \
    node_modules/.bin/playwright test --config=e2e/playwright.config.js "${PW_ARGS[@]}"
PW_STATUS=$?
set -e

step 'Artifacts'
note "screenshots  e2e/artifacts/screens/"
note "html report  e2e/artifacts/report/index.html"
note "traces       e2e/artifacts/test-results/"

if [ "$PW_STATUS" -ne 0 ]; then
    fail "playwright failed (exit ${PW_STATUS})"
fi

printf '\n\033[1;32m==> browser gate passed\033[0m\n'

# The ledger records the SUITE, and it is written after teardown rather than from a
# trap: a teardown that fails must not make 156 green tests read as a red gate and
# send the next deploy back to a re-run it does not need.
GATE_SUITE_PASSED=1
trap - EXIT
trap - ERR
TEARDOWN_STATUS=0
teardown || TEARDOWN_STATUS=$?
gate_record 0
if [ "$TEARDOWN_STATUS" -ne 0 ]; then
    printf '\n\033[1;31m==> the suite passed but teardown failed (exit %s): the sandbox may still be up — %s\033[0m\n' "$TEARDOWN_STATUS" "$DOWN_LINE" >&2
fi
exit "$TEARDOWN_STATUS"
