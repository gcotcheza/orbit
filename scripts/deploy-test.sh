#!/usr/bin/env bash
# Guards scripts/deploy.sh and the deploy lib it sources: every refusal,
# both landing paths, every conditional step and the ledger writer, against
# the committed fakes in scripts/test-bin/.
#
#   scripts/deploy-test.sh          the whole list, as root, one run at a time
#   cp -r scripts <dir> && <dir>/deploy-test.sh
#                                   the same list against a mutated copy (red proofs);
#                                   a lib/deploy/ beside that deploy.sh is the lib under test
#                                   DEPLOY_MD=<file> reads that runbook instead
#
# Every case is laid under the one root /srv/deploy-test/orbit, made fresh by each run and
# removed after it, and each program root runs there is named by literal text at its call
# site, PATH included. decision: deploy-test-runs-literal-paths-under-one-root
# It never reads /var/www/orbit, never runs docker, never runs gh and never runs
# git-as: every one of those is a fake whose argv is what the assertions read.
set -uo pipefail
[ -z "${DEPLOY_SH+x}${GATE_LEDGER_LIB+x}${DEPLOY_TEST_ROOT+x}${DEPLOY_TEST_TEMPLATES+x}" ] || { printf 'deploy-test: REFUSED: DEPLOY_SH, GATE_LEDGER_LIB, DEPLOY_TEST_ROOT and DEPLOY_TEST_TEMPLATES are no longer read; to test a mutated copy, copy scripts/ and run the copy.\n' >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { printf 'deploy-test: REFUSED: run as root; the deploy library refuses any copy root does not own alone.\n' >&2; exit 1; }
umask 022

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "${SCRIPT_DIR}/lib/gate/deploy-lib.sh"
deploy_lib_ready || exit 1
# shellcheck source=scripts/lib/gate/deploy-test-guards.sh
. "${SCRIPT_DIR}/lib/gate/deploy-test-guards.sh"
# shellcheck source=scripts/lib/gate/check-filter.sh
. "${SCRIPT_DIR}/lib/gate/check-filter.sh"
cf_parse_args "$@" || exit 2
LIB_UNDER_TEST="${SCRIPT_DIR}/lib/deploy"
[ -d "${LIB_UNDER_TEST}" ] || LIB_UNDER_TEST="${DEPLOY_LIB}"
# Copy sources only: nothing is run from either.
FAKES="${SCRIPT_DIR}/test-bin"
DEPLOY_SRC="${SCRIPT_DIR}/deploy.sh"
CHECK_SH="${CHECK_SH:-${SCRIPT_DIR}/check.sh}"
E2E_SH="${E2E_SH:-${SCRIPT_DIR}/e2e.sh}"
PR_NUMBER=90

fails=0
pass() { printf 'ok   %s\n' "$*"; cf_ok "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); cf_failed "$*"; }
refuse() { printf 'deploy-test: REFUSED: %s\n' "$*" >&2; exit 1; }

contains() {
    case "$2" in
        *"$3"*) pass "$1" ;;
        *) fail "$1 — no [$3] in:"$'\n'"$2" ;;
    esac
}

absent() {
    case "$2" in
        *"$3"*) fail "$1 — [$3] is there and must not be:"$'\n'"$2" ;;
        *) pass "$1" ;;
    esac
}

equals() {
    if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi
}

CASE_DRIFT="$(dt_case_list "${BASH_SOURCE[0]}" "${SCRIPT_DIR}/deploy-test-cases.txt")"
[ -z "${CASE_DRIFT}" ] || { fail "the cases laid here and those scripts/deploy-test-cases.txt lists differ:"$'\n'"${CASE_DRIFT}"; exit 1; }
SITE_DRIFT="$(dt_call_sites "${BASH_SOURCE[0]}")"
[ -z "${SITE_DRIFT}" ] || { fail "a run line names another case's directory:"$'\n'"${SITE_DRIFT}"; exit 1; }
WRAP_DRIFT="$(cf_unwrapped_cases "${BASH_SOURCE[0]}")"
[ -z "${WRAP_DRIFT}" ] || { fail "a case is not wrapped so it can be skipped alone:"$'\n'"${WRAP_DRIFT}"; exit 1; }

if ! dt_present /srv/deploy-test; then
    mkdir -m 0755 /srv/deploy-test || refuse 'could not make /srv/deploy-test'
fi
dt_dir_is_roots /srv/deploy-test 755 || refuse '/srv/deploy-test is not a real directory, root-owned and mode 0755'
exec 9>>/srv/deploy-test/orbit.lock || refuse 'could not open /srv/deploy-test/orbit.lock'
# One Orbit deploy-test per box: a second run waits for the first, then gives up and names it.
wait_for_lock() {
    flock -w 900 9 || refuse 'another deploy-test run still holds /srv/deploy-test/orbit.lock after 900 s; /srv/deploy-test/orbit.holder names it'
    note_holder
}
note_holder() {
    printf 'pid %s, tree %s, since %s\n' "$$" "${SCRIPT_DIR}" "$(date -u +%FT%TZ)" >/srv/deploy-test/orbit.holder \
        || refuse 'could not write /srv/deploy-test/orbit.holder'
}
refuse_a_left_root() {
    if dt_present /srv/deploy-test/orbit; then
        refuse '/srv/deploy-test/orbit already exists, so an earlier run left it: count it with `find /srv/deploy-test/orbit | wc -l`, then remove it by hand as decision deploy-test-runs-literal-paths-under-one-root says'
    fi
}
wait_for_lock
refuse_a_left_root
# The deny control's target, kept outside the run root: laid once from the committed copy, then only compared.
lay_deny_control() {
    if ! dt_present /srv/deploy-test/deny-control; then
        mkdir -m 0700 /srv/deploy-test/deny-control || refuse 'could not make /srv/deploy-test/deny-control'
    fi
    dt_dir_is_roots /srv/deploy-test/deny-control 700 || refuse '/srv/deploy-test/deny-control is not a real directory, root-owned and mode 0700'
    if ! dt_present /srv/deploy-test/deny-control/orbit-target.sh; then
        install -o root -g root -m 0755 "${FAKES}/deny-control/target.sh" /srv/deploy-test/deny-control/orbit-target.sh \
            || refuse 'could not lay /srv/deploy-test/deny-control/orbit-target.sh'
    elif [ -L /srv/deploy-test/deny-control/orbit-target.sh ] \
        || ! /usr/bin/cmp -s "${FAKES}/deny-control/target.sh" /srv/deploy-test/deny-control/orbit-target.sh; then
        refuse '/srv/deploy-test/deny-control/orbit-target.sh differs from scripts/test-bin/deny-control/target.sh: read both with `cmp scripts/test-bin/deny-control/target.sh /srv/deploy-test/deny-control/orbit-target.sh`, then, as root, `rm /srv/deploy-test/deny-control/orbit-target.sh`, and the next run lays it again'
    fi
}
lay_deny_control
# 0700: nothing but root passes through the run root.
mkdir -m 0700 /srv/deploy-test/orbit || refuse 'could not make /srv/deploy-test/orbit'
if ! dt_dir_is_roots /srv/deploy-test/orbit 700; then
    rmdir /srv/deploy-test/orbit
    fail '/srv/deploy-test/orbit is not a real directory, root-owned and mode 0700'
    exit 1
fi
wipe_root() {
    trap '' TERM INT
    dt_wipe_root /srv/deploy-test /srv/deploy-test/orbit
}
trap wipe_root EXIT
# A stop can send TERM more than once (pkill, then timeout); a later one must not cut the wipe. decision: deploy-test-runs-literal-paths-under-one-root
trap 'trap "" TERM INT; exit 143' TERM
trap 'trap "" TERM INT; exit 130' INT

mkdir -m 0755 /srv/deploy-test/orbit/.template-bin
install -m 0755 "${FAKES}/deploy/gpg" /srv/deploy-test/orbit/.template-bin/gpg
BREACH_LOG=/srv/deploy-test/orbit/checkout-helpers.argv
: >"${BREACH_LOG}"
export DEPLOY_RECORD_ROOT=/srv/deploy-test/orbit/no-record GATE_LEDGER=/srv/deploy-test/orbit/no-ledger DEPLOY_LOG_ROOT=/srv/deploy-test/orbit/no-logs

git_at() { git -C "$ROOT" -c user.name=t -c user.email=t@example.invalid "$@"; }

# Committed, like the real checkout's own: an untracked file would make every
# fixture dirty and every case would stop at the dirty-tree refusal.
write_checkout() {
    printf 'lock\n' >"${ROOT}/composer.lock"
    printf 'lock\n' >"${ROOT}/package-lock.json"
    printf 'base\n' >"${ROOT}/app/base.txt"
    printf 'FROM php\n' >"${ROOT}/docker/app/Dockerfile"
    printf 'FROM nginx\n' >"${ROOT}/docker/web/Dockerfile"
    printf 'server {}\n' >"${ROOT}/deploy/nginx/flights-ghiecode.conf"
    printf 'export default {}\n' >"${ROOT}/resources/js/app.js"
    printf 'export default {}\n' >"${ROOT}/vite.config.js"
    printf '<svg/>\n' >"${ROOT}/public/icons/pin.svg"
    printf '{"name":"orbit"}\n' >"${ROOT}/package.json"
    printf 'audit=false\n' >"${ROOT}/.npmrc"
    printf '%s\n' 'name: orbit' 'services:' '  postgres:' '    image: postgres:1.2.3@sha256:pg-pin' \
        '  redis-data-owner:' '    image: redis:4.5.6@sha256:redis-pin' \
        '  redis:' '    image: redis:4.5.6@sha256:redis-pin' >"${ROOT}/docker-compose.yml"
    # Like the real checkout: public/build is the build's OUTPUT and .gitignore holds
    # it, which is why the front-end pathspec needs no exclusion for it.
    printf '/public/build\n' >"${ROOT}/.gitignore"
    # A deployed checkout carries helpers of its own that record a breach if reached.
    install -m 0755 -t "${ROOT}/scripts" "${FAKES}/checkout/docs-only.sh" "${FAKES}/checkout/verify.sh"
}

# deploy.sh runs from here and reads these, never the checkout's pair: root runs only
# fleet-deploy's export, and the checkout's helpers are the app user's to edit.
lay_case_files() {
    mkdir -m 0755 "${CASE}/scripts" "${CASE}/bin"
    install -m 0755 "${DEPLOY_SRC}" "${CASE}/scripts/deploy.sh"
    cp -r "${SCRIPT_DIR}/lib" "${CASE}/scripts/lib"
    mkdir -p "${CASE}/scripts/lib/deploy"
    cp "${LIB_UNDER_TEST}"/*.sh "${CASE}/scripts/lib/deploy/"
    install -m 0755 -t "${CASE}/scripts" "${FAKES}/helpers/docs-only.sh" "${FAKES}/helpers/verify.sh"
    install -m 0755 -t "${CASE}/bin" "${FAKES}/deploy/"*
    chmod -R go-w "${CASE}/scripts" "${CASE}/bin"
}

now_us() { printf '%s' "$((10#${EPOCHREALTIME//[!0-9]/}))"; }
seconds() { printf '%s.%s' "$(($1 / 1000000))" "$(($1 / 100000 % 10))"; }
TEMPLATE_US=0
CASES_START=$(now_us)

# <name> [moved...]: a checkout on L, origin/main on the merge M of the pull
# request head H. Each `moved` word adds one file to the release.
# Cases asking for the same `moved` words get the same tree, so it is built once
# and copied. docs/DECISIONS.md, the-mutant-harness-is-a-gate-step
fixture() {
    local name=$1 key template
    shift
    key=${*:-plain}
    key=${key// /-}
    template="/srv/deploy-test/orbit/.template/${key}"
    if [ ! -d "${template}" ]; then
        [ ! -e "${template}.part" ] || { fail "the template ${key} was left half built"; exit 1; }
        TEMPLATE_START=$(now_us)
        build_fixture "${template}.part" "$@"
        mv "${template}.part" "${template}"
        TEMPLATE_US=$((TEMPLATE_US + $(now_us) - TEMPLATE_START))
    fi

    CASE="/srv/deploy-test/orbit/${name}"
    [ ! -e "${CASE}" ] || { fail "the case ${name} is laid twice"; exit 1; }
    ROOT="${CASE}/orbit"
    BIN="${CASE}/bin"
    LEDGER="${CASE}/ledger"
    LOGS="${CASE}/logs"
    cp -a "${template}/case" "${CASE}"
    lay_case_files
    . "${template}/shas"
    git_at config remote.origin.url "${CASE}/origin.git"
}

build_fixture() {
    local template=$1
    shift
    mkdir -p "${template}"
    CASE="${template}/case"
    ROOT="${CASE}/orbit"
    LEDGER="${CASE}/ledger"
    LOGS="${CASE}/logs"
    mkdir -p "${ROOT}/scripts" "${ROOT}/app" "${ROOT}/docker/app" "${ROOT}/docker/web" "${ROOT}/deploy/nginx" \
        "${ROOT}/resources/js" "${ROOT}/public/icons" "${ROOT}/public/build" "${LOGS}"
    : >"${LEDGER}"
    git init -q -b main "${ROOT}"
    write_checkout
    git_at add -A
    git_at commit -q -m base
    LIVE_SHA="$(git_at rev-parse HEAD)"

    git_at checkout -q -b pr
    if [ "${1:-}" = docs ]; then
        mkdir -p "${ROOT}/docs"
        printf 'feature\n' >"${ROOT}/docs/feature.md"
    else
        printf 'feature\n' >"${ROOT}/app/feature.txt"
    fi
    local moved
    for moved in "$@"; do
        case "${moved}" in
            composer)    printf 'moved\n' >>"${ROOT}/composer.lock" ;;
            npm)         printf 'moved\n' >>"${ROOT}/package-lock.json" ;;
            docker)      printf 'RUN true\n' >>"${ROOT}/docker/app/Dockerfile" ;;
            webimage)    printf 'RUN true\n' >>"${ROOT}/docker/web/Dockerfile" ;;
            nginx)       printf '# moved\n' >>"${ROOT}/deploy/nginx/flights-ghiecode.conf" ;;
            frontend)    printf '// moved\n' >>"${ROOT}/resources/js/app.js" ;;
            vite)        printf '// moved\n' >>"${ROOT}/vite.config.js" ;;
            publicasset) printf '<!-- moved -->\n' >>"${ROOT}/public/icons/pin.svg" ;;
            publicbuild) printf '{"moved":1}\n' >>"${ROOT}/public/build/manifest.json" ;;
            pkgjson)     printf '{"name":"orbit","scripts":{"build":"vite build"}}\n' >"${ROOT}/package.json" ;;
            npmrc)       printf 'fund=false\n' >>"${ROOT}/.npmrc" ;;
            compose)     printf '  app: {}\n' >>"${ROOT}/docker-compose.yml" ;;
        esac
    done
    git_at add -A
    git_at commit -q -m feature
    HEAD_SHA="$(git_at rev-parse HEAD)"

    git_at checkout -q main
    if [ "${1:-}" = 'trees-differ' ]; then
        git_at merge -q --no-ff --no-commit pr >/dev/null 2>&1
        printf 'smuggled\n' >"${ROOT}/app/smuggled.txt"
        git_at add -A
        git_at commit -q -m merge
    else
        git_at merge -q --no-ff -m merge pr
    fi
    MERGE_SHA="$(git_at rev-parse HEAD)"
    MERGE_SHORT="$(git_at rev-parse --short HEAD)"
    [ "${1:-}" != frommain ] || from_main_merges

    git clone -q --bare "${ROOT}" "${CASE}/origin.git"
    git_at remote add origin "${CASE}/origin.git"
    git_at reset -q --hard "${LIVE_SHA}"
    git_at fetch -q origin
    # Every copy of this template lives somewhere else, so neither repository
    # keeps a URL: the case that copies it writes the one it needs.
    git_at config --unset remote.origin.url
    git -C "${CASE}/origin.git" config --unset remote.origin.url
    rm -f "${ROOT}/.git/FETCH_HEAD"

    # What fleet-deploy exports beside scripts/ at the merge, and root's env file (packet 320).
    mkdir -p "${CASE}/compose" "${CASE}/buildcheck"
    git_at show "${MERGE_SHA}:docker-compose.yml" >"${CASE}/compose/docker-compose.yml"
    git_at archive "${MERGE_SHA}" docker | tar -x -C "${CASE}/buildcheck"
    printf '%s\n' "${MERGE_SHA}" >"${CASE}/export-sha"
    mkdir -m 700 "${CASE}/app-env"
    ( umask 077; printf 'DB_PASSWORD=fixture\n' >"${CASE}/app-env/orbit.env" )

    printf '{"headRefOid":"%s","mergeCommit":{"oid":"%s"},"state":"MERGED"}\n' \
        "${HEAD_SHA}" "${MERGE_SHA}" >"${CASE}/gh.json"
    printf '%s ci 2026-09-19T06:00:00Z 0 -\n%s e2e 2026-09-19T06:30:00Z 0 -\n' \
        "${HEAD_SHA}" "${HEAD_SHA}" >"${LEDGER}"

    printf 'LIVE_SHA=%s\nHEAD_SHA=%s\nMERGE_SHA=%s\nMERGE_SHORT=%s\nFM_GOOD=%s\nFM_UNSIGNED=%s\nFM_MOVED=%s\nFM_LOCAL=%s\n' \
        "${LIVE_SHA}" "${HEAD_SHA}" "${MERGE_SHA}" "${MERGE_SHORT}" "${FM_GOOD:-}" "${FM_UNSIGNED:-}" "${FM_MOVED:-}" "${MERGE_SHA}" >"${template}/shas"
}

# From-main shapes, as branches origin carries: GitHub's signed merge of pr, unsigned, moved tree.
FM_TS=1790000000
as_github() {
    GIT_COMMITTER_NAME=GitHub GIT_COMMITTER_EMAIL=noreply@github.com GIT_COMMITTER_DATE="@${FM_TS} +0000" \
        git_at -c gpg.program=/srv/deploy-test/orbit/.template-bin/gpg -c user.signingkey=B5690EEEBB952194 "$@"
}
from_main_merges() {
    local subject="Merge pull request #${PR_NUMBER} from gcotcheza/pr"
    git_at checkout -q -b fm-good "${LIVE_SHA}"
    as_github merge -q --no-ff -S -m "${subject}" pr
    FM_GOOD="$(git_at rev-parse HEAD)"
    git_at checkout -q -b fm-unsigned "${LIVE_SHA}"
    as_github merge -q --no-ff -m "${subject}" pr
    FM_UNSIGNED="$(git_at rev-parse HEAD)"
    git_at checkout -q -b fm-moved "${LIVE_SHA}"
    as_github merge -q --no-ff --no-commit pr
    printf 'never gated\n' >"${ROOT}/app/extra.txt"
    git_at add app/extra.txt
    as_github commit -q -S -m "${subject}"
    FM_MOVED="$(git_at rev-parse HEAD)"
    git_at checkout -q main
    [[ "${FM_GOOD} ${FM_UNSIGNED} ${FM_MOVED}" =~ ^[0-9a-f]{40}\ [0-9a-f]{40}\ [0-9a-f]{40}$ ]] \
        || { fail 'the from-main fixture could not be committed; git said why above'; exit 1; }
}

# A run line is deploy_ready, then OUT from a subshell that calls deploy_env and runs a literal PATH and
# a literal /bin/bash <case>/scripts/deploy.sh, then deploy_done. deploy_env closes the lock's fd 9 and exports what deploy.sh reads.
deploy_env() {
    exec 9>&-
    export FAKE_LOG_DIR="${CASE}" \
        FAKE_GH_JSON="${CASE}/gh.json" \
        FAKE_CLASSIFY_RC="${CLASSIFY_RC:-1}" \
        FAKE_COMPOSE_FAIL="${COMPOSE_FAIL:-}" \
        FAKE_PULL_FAIL="${PULL_FAIL:-}" \
        FAKE_PULL_HANG="${PULL_HANG:-}" \
        FAKE_GONE="${GONE:-}" \
        FAKE_OFF_PIN="${OFF_PIN:-}" \
        DEPLOY_PULL_TIMEOUT="${PULL_TIMEOUT:-300}" \
        FAKE_CURL_CODE="${CURL_CODE:-200}" \
        FAKE_EDGE_CODE="${EDGE_CODE:-200}" \
        FAKE_ROOT_OWNED="${ROOT_OWNED:-0}" \
        FAKE_ROOT_OWNED_FROM="${ROOT_OWNED_FROM:-1}" \
        FAKE_BASELINE_RC="${BASELINE_RC:-0}" \
        FAKE_VERIFY_RC="${VERIFY_RC:-0}" \
        FAKE_BREACH_LOG="${BREACH_LOG}" \
        FAKE_HEALTHCHECKED="${HEALTHCHECKED:-horizon}" \
        FAKE_HEALTHY_AFTER="${HEALTHY_AFTER:-0}" \
        FAKE_UNHEALTHY="${UNHEALTHY:-}" \
        DEPLOY_ROOT="${ROOT}" \
        DEPLOY_GIT="${CASE_GIT:-/usr/bin/git -C ${ROOT}}" \
        DEPLOY_GIT_AS="${BIN}/git-as-sandbox" \
        DEPLOY_GIT_TIMEOUT="${GIT_TIMEOUT:-300}" \
        STALL_ON="${STALL_ON:-@@}" STALL_SKIP="${STALL_SKIP:-0}" FAIL_ON="${FAIL_ON:-@@}" \
        DEPLOY_GITHUB_E2E_DIR="${CASE}/no-github-e2e" \
        DEPLOY_GH="${BIN}/gh" \
        FLEET_DEPLOY_REPO="${FLEET_REPO-gcotcheza/orbit}" \
        FLEET_DEPLOY_MERGE_SHA="${MERGE_SHA}" \
        DEPLOY_RECORD_ROOT="${CASE}/records" \
        DEPLOY_HEAVY="${BIN}/heavy-work" \
        DEPLOY_APP_ENV_DIR="${CASE}/app-env" \
        DEPLOY_APP_BINDS_DIR="${CASE}/no-app-binds" \
        DEPLOY_DOCKER="${BIN}/docker" \
        DEPLOY_HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-2}" \
        DEPLOY_HEALTH_INTERVAL="${HEALTH_INTERVAL:-1}" \
        DEPLOY_LEDGER="${LEDGER}" \
        DEPLOY_LOG_DIR="${LOGS}" \
        ORBIT_PUBLIC='https://orbit.test' \
        ORBIT_BASE='http://127.0.0.1:3085' \
        DEPLOY_LOCK="${CASE}/deploy.lock" \
        DEPLOY_MIRROR="${CASE}/mirror.git" \
        DEPLOY_MIRROR_URL="${CASE}/origin.git" \
        DEPLOY_MIRROR_HOME="${CASE}/root-home" \
        DEPLOY_GNUPGHOME="${CASE}/gnupg" \
        DEPLOY_GPG="${BIN}/gpg" \
        DEPLOY_SSH_KEY="${CASE}/deploy-key" \
        DEPLOY_CLOCK="${BIN}/clock" \
        DEPLOY_MIRROR_GIT=/usr/bin/git
    [ -z "${MIRROR_GIT}" ] || DEPLOY_MIRROR_GIT="${BIN}/${MIRROR_GIT}"
}

# [dir...]: root runs nothing in this case that another uid owns or can write,
# and no program seam deploy_env sets is unset or in a dir another uid can write.
deploy_ready() {
    local bad
    bad="$(dt_not_roots_alone "${CASE}/scripts" "${CASE}/bin" "$@")"
    [ -z "${bad}" ] || { fail "REFUSED: root runs nothing another uid owns or can write: ${bad}"; exit 1; }
    bad="$(deploy_env; dt_program_seams; echo end)"
    [ "${bad}" = end ] || { fail "REFUSED: a program seam is unsafe: ${bad%end}"; exit 1; }
}

# seam...: the same refusal, for a seam the suite sets itself outside deploy_env.
seams_ready() {
    local bad
    bad="$(dt_program_seams "$@")"
    [ -z "${bad}" ] || { fail "REFUSED: a program seam is unsafe: ${bad}"; exit 1; }
}

deploy_done() {
    RUN_RC=$?
    unset FLEET_REPO
    CLASSIFY_RC=''
    COMPOSE_FAIL=''
    PULL_FAIL=''
    PULL_HANG=''
    GONE=''
    OFF_PIN=''
    PULL_TIMEOUT=''
    CURL_CODE=''
    EDGE_CODE=''
    ROOT_OWNED=''
    ROOT_OWNED_FROM=''
    BASELINE_RC=''
    VERIFY_RC=''
    HEALTHCHECKED=''
    HEALTHY_AFTER=''
    UNHEALTHY=''
    HEALTH_TIMEOUT=''
    HEALTH_INTERVAL=''
    CASE_GIT=''
    GIT_TIMEOUT=''
    STALL_ON=''
    STALL_SKIP=''
    FAIL_ON=''
    MIRROR_GIT=''
}


logged() {
    if [ -f "${CASE}/$1" ]; then cat "${CASE}/$1"; fi
}

log_file() { printf '%s\n' "${OUT}" | sed -n 's/^DONE .* log \(.*\)$/\1/p'; }

recorded() { cat "${CASE}/records/orbit.record" 2>/dev/null; }


# Every knob a case sets starts empty.
deploy_done

# --- 0. only root runs it, and only from a copy root alone can write ----------
OUT="$(runuser -u nobody -- bash -s <"${BASH_SOURCE[0]}" 2>&1 9>&-)"
RC=$?
if [ "${RC}" -eq 1 ] && [ "${OUT}" = 'deploy-test: REFUSED: run as root; the deploy library refuses any copy root does not own alone.' ]; then
    pass 'a run as anyone but root refuses in one line'
else
    fail "a run as anyone but root refuses in one line — it exited ${RC} with:"$'\n'"${OUT}"
fi
OUT="$(runuser -u nobody -- env DEPLOY_SH=/nonexistent/deploy.sh bash -s <"${BASH_SOURCE[0]}" 2>&1 9>&-)"
equals 'a caller'"'"'s DEPLOY_SH is refused, never quietly ignored' "$?:${OUT%%;*}" \
    '2:deploy-test: REFUSED: DEPLOY_SH, GATE_LEDGER_LIB, DEPLOY_TEST_ROOT and DEPLOY_TEST_TEMPLATES are no longer read'

# --- 0. root runs nothing in a case that another uid owns or can write ---------
mkdir -p /srv/deploy-test/orbit/ready-probe/scripts /srv/deploy-test/orbit/ready-probe/bin
: >/srv/deploy-test/orbit/ready-probe/scripts/data
/usr/bin/chown 65534 /srv/deploy-test/orbit/ready-probe/scripts/data
PROBE_OUT="$(CASE=/srv/deploy-test/orbit/ready-probe; deploy_ready 2>&1)"
contains 'a case holding a file another uid owns is refused before root runs anything in it' "${PROBE_OUT}" \
    'REFUSED: root runs nothing another uid owns or can write: /srv/deploy-test/orbit/ready-probe/scripts/data'
mkdir -p /srv/deploy-test/orbit/seam-probe/scripts /srv/deploy-test/orbit/seam-probe/bin
PROBE_OUT="$(CASE=/srv/deploy-test/orbit/seam-probe BIN=/tmp ROOT=/x MERGE_SHA=x LEDGER=x LOGS=x; deploy_ready 2>&1)"
contains 'a case whose fakes sit where others can write is refused before root runs anything in it' "${PROBE_OUT}" \
    "REFUSED: a program seam is unsafe: DEPLOY_GIT_AS runs /tmp/git-as-sandbox, in a dir that is not root's alone"

# The old habit, `cd /var/www/orbit && scripts/deploy.sh`: a copy inside the checkout it deploys.
if cf_case_wanted inside-root; then
fixture inside-root
install -m 0755 "${DEPLOY_SRC}" "${ROOT}/scripts/deploy.sh"
cp -r "${CASE}/scripts/lib" "${ROOT}/scripts/lib"
deploy_ready "${ROOT}/scripts"
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/inside-root/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/inside-root/orbit/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "the checkout's own copy refuses and names fleet-deploy" "${OUT}" \
    "is at or inside ROOT ${ROOT}, so root does not run it. Deploy with: fleet-deploy <app> <PR#>"
equals 'and it asks gh nothing' "$(logged gh.argv)" ''
cf_case_end
fi # inside-root

# Only the case dir is handed to 65534, which cannot reach it through the 0700 run root; everything root runs stays root's.
if cf_case_wanted app-owned; then
fixture app-owned
dt_dir_is_roots /srv/deploy-test/orbit 700 || { fail 'the run root is not root 0700, so no case dir is handed to another uid'; exit 1; }
/usr/bin/chown 65534 /srv/deploy-test/orbit/app-owned || { fail 'the app-owned case dir could not be handed to 65534'; exit 1; }
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/app-owned/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/app-owned/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a copy the app user owns refuses before anything runs' "${OUT}" \
    "REFUSED: /srv/deploy-test/orbit/app-owned is not owned by root, so root does not run it. Deploy with: fleet-deploy <app> <PR#>"
equals 'and the app-owned copy exits' "${RUN_RC}" 1
equals 'and it asks gh nothing' "$(logged gh.argv)" ''
cf_case_end
fi # app-owned

if cf_case_wanted no-repo; then
fixture no-repo
FLEET_REPO=''
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/no-repo/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/no-repo/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'no FLEET_DEPLOY_REPO is refused, never read off the checkout' "${OUT}" \
    "REFUSED: FLEET_DEPLOY_REPO is unset: root names the repository, never the checkout's origin. Deploy with: fleet-deploy <app> <PR#>"
equals 'and it asks gh nothing' "$(logged gh.argv)" ''
cf_case_end
fi # no-repo

if cf_case_wanted export-elsewhere; then
fixture export-elsewhere
printf '%s\n' "${LIVE_SHA}" >"${CASE}/export-sha"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/export-elsewhere/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/export-elsewhere/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'compose files exported at another commit are refused' "${OUT}" \
    "the compose files were exported at ${LIVE_SHA}, not the merge ${MERGE_SHA} this deploy lands."
equals 'and docker is asked nothing' "$(logged docker.argv)" ''
cf_case_end
fi # export-elsewhere

# --- 0. no lib beside deploy.sh refuses, whatever DEPLOY_LIB the caller set ----
if cf_case_wanted no-lib; then
fixture no-lib
rm -r /srv/deploy-test/orbit/no-lib/scripts/lib/deploy
deploy_ready
OUT="$(deploy_env; export DEPLOY_LIB
    PATH=/srv/deploy-test/orbit/no-lib/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/no-lib/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a deploy.sh with no lib beside it refuses and names fleet-deploy' "${OUT}" \
    'REFUSED: run this only as fleet-deploy orbit <PR#>, which lays the deploy lib beside it'
equals 'and a caller'"'"'s DEPLOY_LIB reaches no fake' "$(logged gh.argv)" ''
cf_case_end
fi # no-lib

# --- 1. the arguments ---------------------------------------------------------
if cf_case_wanted usage; then
fixture usage
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/usage/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/usage/scripts/deploy.sh 2>&1)"; deploy_done
contains 'no pull request number is a usage error' "${OUT}" 'usage: fleet-deploy orbit <PR#>'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/usage/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/usage/scripts/deploy.sh 90x 2>&1)"; deploy_done
contains 'a pull request number that is not digits is a usage error' "${OUT}" 'usage: fleet-deploy orbit <PR#>'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/usage/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/usage/scripts/deploy.sh 90 91 2>&1)"; deploy_done
contains 'two pull request numbers deploy neither' "${OUT}" 'usage: fleet-deploy orbit <PR#>'
equals 'a usage error reaches no fake' "$(logged gh.argv)" ''
cf_case_end
fi # usage

# --- 2. gh says the pull request is not merged --------------------------------
if cf_case_wanted not-merged; then
fixture not-merged
sed -i 's/"MERGED"/"OPEN"/' "${CASE}/gh.json"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/not-merged/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/not-merged/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'an unmerged PR is refused' "${OUT}" \
    "REFUSED: PR #90 is OPEN, not MERGED. Only a merged pull request deploys."
cf_case_end
fi # not-merged

if cf_case_wanted main-moved; then
fixture main-moved
git_at checkout -q -b later "${MERGE_SHA}"
git_at commit -q --allow-empty -m later
git_at push -q origin later:main
git_at checkout -q main
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/main-moved/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/main-moved/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a merge behind the tip is refused' "${OUT}" \
    'REFUSED: main moved since the merge: re-gate.'
cf_case_end
fi # main-moved

# An ordinary merge commit has a tree of its own, and that tree is what deploys, so
# it is the commit the ledger must hold; the branch head's greens say nothing about it.
if cf_case_wanted trees-differ-ungated; then
fixture trees-differ-ungated trees-differ
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/trees-differ-ungated/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/trees-differ-ungated/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a merge tree that is not the head tree names the merge as the commit to gate' "${OUT}" \
    "RESOLVED #90 merge ${MERGE_SHA:0:7} is origin/main and its tree is not head ${HEAD_SHA:0:7}'s, so the merge commit itself is what must be gated"
contains 'and a green head does not deploy a merge the ledger never saw' "${OUT}" \
    "REFUSED: the ledger holds no green ci for ${MERGE_SHA:0:7} (ci absent, e2e absent, e2e github: off (no config))"
contains 'and the recipe says it is the merge that wants gating' "${OUT}" \
    "NOT GATED ${MERGE_SHA:0:7}: gate that merge in a worktree"
contains 'and the recipe names the merge commit' "${OUT}" \
    "worktree add /srv/worker-scratch/orbit-gate-pr90/repo ${MERGE_SHA}"
absent 'never the branch head, gating which would change nothing' "${OUT}" \
    "worktree add /srv/worker-scratch/orbit-gate-pr90/repo ${HEAD_SHA}"
equals 'an ungated merge builds nothing' "$(logged heavy.argv)" ''
absent 'and an ungated merge never says DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # trees-differ-ungated

if cf_case_wanted trees-differ-gated; then
fixture trees-differ-gated trees-differ
printf '%s ci 2026-09-19T07:00:00Z 0 -\n%s e2e 2026-09-19T07:30:00Z 0 -\n' \
    "${MERGE_SHA}" "${MERGE_SHA}" >"${LEDGER}"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/trees-differ-gated/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/trees-differ-gated/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a gated merge commit deploys' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
contains 'and the ledger read is the merge commit, not the branch head' "${OUT}" \
    "GATED ${MERGE_SHA:0:7} ci and e2e both green"
contains 'and DONE says the merge was the commit that was gated' "${OUT}" \
    "gated ledger merge ${MERGE_SHA:0:7}"
absent 'and a gated merge is never sent to the recipe' "${OUT}" 'worktree add'
cf_case_end
fi # trees-differ-gated

# --- 3. the ledger ------------------------------------------------------------
if cf_case_wanted no-ledger; then
fixture no-ledger
rm -f "${LEDGER}"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/no-ledger/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/no-ledger/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a missing ledger is refused' "${OUT}" 'REFUSED: no gate ledger at'
cf_case_end
fi # no-ledger

if cf_case_wanted head-absent; then
fixture head-absent
: >"${LEDGER}"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/head-absent/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/head-absent/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a head absent from the ledger is refused' "${OUT}" 'the ledger holds no green ci for'
contains 'and the refusal is preceded by the worktree recipe' "${OUT}" \
    'worktree add /srv/worker-scratch/orbit-gate-pr90/repo'
contains 'which gates outside the served checkout, and says why' "${OUT}" \
    'never in this checkout — it is bind-mounted into the running containers'
contains 'and names both gates' "${OUT}" 'bash scripts/check.sh overlay'
contains 'including the browser one' "${OUT}" 'bash scripts/e2e.sh'
equals 'an ungated head builds nothing' "$(logged heavy.argv)" ''
cf_case_end
fi # head-absent

if cf_case_wanted ci-only; then
fixture ci-only
printf '%s ci 2026-09-19T06:00:00Z 0 -\n' "${HEAD_SHA}" >"${LEDGER}"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/ci-only/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/ci-only/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'ci without e2e is refused' "${OUT}" 'the ledger holds no green e2e for'
cf_case_end
fi # ci-only

if cf_case_wanted by-hand; then
fixture by-hand
: >"${LEDGER}"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/by-hand/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/by-hand/scripts/deploy.sh "${PR_NUMBER}" --gated-by-hand 2>&1)"; deploy_done
contains '--gated-by-hand says so out loud' "${OUT}" \
    "GATED BY HAND: #90 deploys on a human's word over the verdict above — transition and rescue only."
contains 'and prints the verdict it overrides' "${OUT}" "GATE NOT GREEN head ${HEAD_SHA:0:7}: ci absent, e2e absent"
contains 'and DONE records that verdict' "${OUT}" "gated by hand over [NOT GREEN head ${HEAD_SHA:0:7}: ci absent, e2e absent, e2e github: off (no config)]"
absent 'and the recipe is not printed at it' "${OUT}" 'worktree add'
cf_case_end
fi # by-hand

# --- 4. a dirty checkout ------------------------------------------------------
if cf_case_wanted dirty-tree; then
fixture dirty-tree
printf 'uncommitted\n' >>"${ROOT}/app/base.txt"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/dirty-tree/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/dirty-tree/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a dirty checkout is refused' "${OUT}" \
    'REFUSED: the checkout is dirty; a deploy never fast-forwards over uncommitted work.'
equals 'heavy-work argv after the dirty refusal' "$(logged heavy.argv)" ''
cf_case_end
fi # dirty-tree

if cf_case_wanted dirty-docs-only; then
fixture dirty-docs-only
CLASSIFY_RC=0
printf 'uncommitted\n' >>"${ROOT}/app/base.txt"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/dirty-docs-only/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/dirty-docs-only/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a dirty docs-only merge is refused before it lands' "${OUT}" \
    'REFUSED: the checkout is dirty; a deploy never fast-forwards over uncommitted work.'
absent 'and a docs-only landing never fast-forwards over the dirt' "${OUT}" 'LANDED docs-only'
equals 'and the checkout is where it was' "$(git_at rev-parse HEAD)" "${LIVE_SHA}"
cf_case_end
fi # dirty-docs-only

# --- 5. the classifier decides ------------------------------------------------
if cf_case_wanted docs-only; then
fixture docs-only
CLASSIFY_RC=0
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/docs-only/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/docs-only/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a docs-only merge lands' "${OUT}" "LANDED docs-only ${MERGE_SHA:0:7}"
contains 'the landing proves the site at both ends' "${OUT}" 'up 200 edge 200 root-owned 0'
contains 'the landing stops with DONE' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
contains "and the landing writes root's record row with the full merge sha" "$(recorded)" "DONE ${MERGE_SHA} "
equals 'a landing runs no heavy-work job' "$(logged heavy.argv)" ''
equals 'a landing runs no baseline and no verification' "$(logged verify.argv)" ''
equals 'a landing asks docker for nothing but the stack it left alone' "$(logged compose.argv)" 'ps'
equals 'a landing moves the checkout' "$(git_at rev-parse HEAD)" "${MERGE_SHA}"
cf_case_end
fi # docs-only

if cf_case_wanted docs-only-dead-site; then
fixture docs-only-dead-site
CLASSIFY_RC=0
CURL_CODE=502
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/docs-only-dead-site/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/docs-only-dead-site/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a landing onto a site that stopped answering is a failure' "${OUT}" 'LANDING FAILED: /up answered 502'
absent 'and it never says DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # docs-only-dead-site

if cf_case_wanted docs-only-root-owned; then
fixture docs-only-root-owned
CLASSIFY_RC=0
ROOT_OWNED=1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/docs-only-root-owned/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/docs-only-root-owned/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a landing onto a root-owned tree is not a clean landing' "${OUT}" 'NOT LANDED CLEANLY: 1 path(s)'
absent 'and the repair is the reader"s, not a blanket chown' "$(logged chown.argv)" '-R'
cf_case_end
fi # docs-only-root-owned

# fleet-deploy exports scripts/ outside the checkout; the real classifier must still read it.
REAL_CLASSIFIER="${SCRIPT_DIR}/docs-only.sh"
if cf_case_wanted real-classifier-docs; then
fixture real-classifier-docs docs
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/real-classifier-docs/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/real-classifier-docs/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'the real classifier run from the export lands a docs-only merge' "${OUT}" "LANDED docs-only ${MERGE_SHA:0:7}"
contains 'and it read the checkout, not the export' "$(cat "$(log_file)")" 'DOCS-ONLY: 1 file(s)'
cf_case_end
fi # real-classifier-docs

if cf_case_wanted real-classifier-code; then
fixture real-classifier-code
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/real-classifier-code/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/real-classifier-code/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'the real classifier run from the export sends a code merge down the full path' "${OUT}" 'CLASSIFIED code: the full deploy path'
contains 'and names the code it found' "$(cat "$(log_file)")" 'CODE: app/feature.txt'
cf_case_end
fi # real-classifier-code

if cf_case_wanted real-classifier-seam; then
fixture real-classifier-seam
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
deploy_ready
DOCS_ONLY_GIT="/usr/bin/git -C ${CASE}/origin.git"
seams_ready DOCS_ONLY_GIT
OUT="$(cd "${ROOT}" && export DOCS_ONLY_GIT && \
    PATH=/srv/deploy-test/orbit/real-classifier-seam/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/real-classifier-seam/scripts/docs-only.sh "${MERGE_SHA}" 2>&1 9>&-)"
equals 'a seam naming another tree than the caller stands in exits' "$?" 3
contains 'and the classifier refuses it' "${OUT}" "DOCS_ONLY_GIT points at ${CASE}/origin.git but this script runs in ${ROOT}."
unset DOCS_ONLY_GIT
cf_case_end
fi # real-classifier-seam

if cf_case_wanted nothing-to-land; then
fixture nothing-to-land
CLASSIFY_RC=2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/nothing-to-land/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/nothing-to-land/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'rc 2 says nothing to land' "${OUT}" 'STOP: NOTHING TO LAND — the merge changes nothing here.'
cf_case_end
fi # nothing-to-land

if cf_case_wanted classifier-refused; then
fixture classifier-refused
CLASSIFY_RC=3
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/classifier-refused/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/classifier-refused/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'rc 3 stops the deploy' "${OUT}" 'STOP: the classifier refused.'
cf_case_end
fi # classifier-refused

if cf_case_wanted classifier-misused; then
fixture classifier-misused
CLASSIFY_RC=64
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/classifier-misused/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/classifier-misused/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'rc 64 stops the deploy' "${OUT}" 'STOP: the classifier was called wrong; nothing was classified.'
cf_case_end
fi # classifier-misused

if cf_case_wanted classifier-broke; then
fixture classifier-broke
CLASSIFY_RC=9
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/classifier-broke/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/classifier-broke/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'any other rc is git failing, never a landing' "${OUT}" 'STOP: git itself failed (rc=9)'
cf_case_end
fi # classifier-broke

# --- 6. the ordinary deploy ---------------------------------------------------
if cf_case_wanted deploy; then
fixture deploy
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/deploy/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/deploy/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'code takes the full path' "${OUT}" 'CLASSIFIED code: the full deploy path'
contains 'the deploy finishes' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
contains "and root's record holds the full merge sha" "$(recorded)" "DONE ${MERGE_SHA} "
contains 'the deploy is gated by the ledger' "${OUT}" 'gated ledger'
contains 'identical trees gate the branch head' "${OUT}" \
    "RESOLVED #90 head ${HEAD_SHA:0:7} merge ${MERGE_SHA:0:7} is origin/main, trees identical"
contains 'and DONE says the head was the commit that was gated' "${OUT}" \
    "gated ledger head ${HEAD_SHA:0:7}"
contains 'DONE carries the root-owned count and the verify mode' "${OUT}" 'root-owned 0 verify backend-only'
equals 'the steps are ONE heavy-work job' "$(logged heavy.argv | grep -c '^orbit-deploy -- ')" '1'
equals 'nothing reached the real git-as wrapper' "$(logged git-as.argv)" ''
ROOT_ARGV="compose --project-directory ${ROOT} -p orbit -f ${CASE}/compose/docker-compose.yml --env-file ${CASE}/app-env/orbit.env "
contains "compose runs as root's argv over fleet-deploy's export" "$(logged docker.argv)" \
    "${ROOT_ARGV}exec -T app php artisan migrate --force"
equals 'and no compose call goes around it' \
    "$(logged docker.argv | grep '^compose ' | grep -vcF -- "${ROOT_ARGV}")" '0'
equals 'migrate is the first command the job asks of compose when no lockfile moved' \
    "$(logged compose.argv | grep -v '^ps$' | head -1)" 'exec -T app php artisan migrate --force'
contains 'horizon is drained IN the horizon container' "$(logged compose.argv)" \
    'exec -T horizon php artisan horizon:terminate'
absent 'never in app, where it exits 0 having terminated nothing' "$(logged compose.argv)" \
    'exec -T app php artisan horizon:terminate'
equals 'view:clear, then the drain, then the four restarts, in that order' \
    "$(logged compose.argv | grep -E 'view:clear|horizon:terminate|^restart' | tr '\n' '|')" \
    'exec -T app php artisan view:clear|exec -T horizon php artisan horizon:terminate|restart app horizon scheduler web|'
absent 'postgres and redis are never restarted' "$(logged compose.argv)" 'restart app horizon scheduler web postgres'
contains 'the record the parent parses cannot be forged by a dedent' "$(cat "${CASE}/logs/"*.log 2>/dev/null)" '@@ROOT-OWNED 0'
contains 'the ownership proof carves out the agent runtime' "$(logged find.argv)" \
    "${ROOT} -user root -not -path ${ROOT}/.claude/*"
equals 'a good run stays inside 40 lines of stdout' \
    "$(printf '%s\n' "${OUT}" | wc -l | awk '{print ($1 <= 40) ? "yes" : $1}')" 'yes'
LOGFILE="$(log_file)"
if [ -f "${LOGFILE}" ]; then
    pass 'the log named in DONE exists'
    contains 'the job fast-forwards to the resolved merge, never to origin/main' \
        "$(cat "${LOGFILE}")" "merge --ff-only ${MERGE_SHA}"
    absent 'nothing in the job merges origin/main' "$(cat "${LOGFILE}")" 'merge --ff-only origin/main'
    contains 'the job asserts what it landed' "$(cat "${LOGFILE}")" 'is not the resolved merge'
    equals 'the steps ran in the runbook order' \
        "$(grep -oE '^(step [0-9.]+|@@STEP [0-9.]+ RAN)' "${LOGFILE}" | sed 's/^@@//' | tr '\n' ' ')" \
        'step 1 step 2 step 3 step 4 step 5 step 8 '
else
    fail "the log named in DONE does not exist: [${LOGFILE}]"
fi
contains 'the baseline is taken before anything moves' "$(logged verify.argv)" '--before'
contains 'an unmoved front end verifies with --backend-only' "$(logged verify.argv)" '--backend-only'
equals 'and the baseline comes before the verification' \
    "$(logged verify.argv | tr '\n' '|')" '--before|--backend-only|'
equals 'and each call names the checkout being deployed, not the battery default' \
    "$(logged verify.env | sort -u)" "ORBIT_DIR=${ROOT}"
cf_case_end
fi # deploy

# --- 6b. the docker fake refuses an exec naming no service, as compose does -----
if cf_case_wanted docker-service; then
fixture docker-service
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/docker-service/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/docker-service/bin/docker compose --project-directory "${ROOT}" -p orbit exec -T php true 2>&1)"; deploy_done
contains 'the docker fake refuses an exec naming no service, as compose does' "${OUT}" 'no such service: php'
equals 'and exits 2 for it' "${RUN_RC}" 2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/docker-service/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/docker-service/bin/docker compose --project-directory "${ROOT}" -p orbit exec -T app true 2>&1)"; deploy_done
equals 'the docker fake lets an exec naming app through' "${RUN_RC}" 0
absent 'and refuses nothing there' "${OUT}" 'no such service'
cf_case_end
fi # docker-service

# --- 7. each moved file turns its own step on --------------------------------
if cf_case_wanted moved-composer; then
fixture moved-composer composer
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-composer/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-composer/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'composer.lock moving runs composer' "${OUT}" 'conditional steps ran: 3'
contains 'and the install is the runbook line' "$(logged compose.argv)" \
    'exec -T app composer install --no-dev --optimize-autoloader --no-interaction'
contains 'and the permission repair follows it' "$(logged compose.argv)" 'exec -T app chmod -R go-w vendor'
equals 'composer runs before migrate when the lockfile moved' \
    "$(logged compose.argv | grep -E 'composer install|artisan migrate' | tr '\n' '|')" \
    'exec -T app composer install --no-dev --optimize-autoloader --no-interaction|exec -T app php artisan migrate --force|'
cf_case_end
fi # moved-composer

# --- no deploy and no rollback recreates a database. docs/DECISIONS.md, databases-move-by-hand ---
ups_and_runs() { logged compose.argv | grep -E '(^| )(up|run) ' | tr '\n' '|'; }
UPS_45='up -d --no-deps app horizon scheduler|up -d --no-deps --force-recreate web|'
if cf_case_wanted moved-docker; then
fixture moved-docker docker
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-docker/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-docker/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "docker moving recreates rather than restarts" "${OUT}" 'conditional steps ran: 4.5'
contains 'and every built image is rebuilt' "$(logged compose.argv)" 'build --pull=false app horizon scheduler web'
contains 'and the three containers on that image are recreated' "$(logged compose.argv)" 'up -d --no-deps app horizon scheduler'
contains 'and web after them' "$(logged compose.argv)" 'up -d --no-deps --force-recreate web'
equals 'and with images built, no up or run can recreate a database' "$(ups_and_runs)" "${UPS_45}"
cf_case_end
fi # moved-docker

if cf_case_wanted moved-compose; then
fixture moved-compose compose
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-compose/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-compose/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "compose moving recreates rather than restarts" "${OUT}" 'conditional steps ran: 4.5'
contains 'and every built image is rebuilt' "$(logged compose.argv)" 'build --pull=false app horizon scheduler web'
contains 'and the three containers on that image are recreated' "$(logged compose.argv)" 'up -d --no-deps app horizon scheduler'
contains 'and web after them' "$(logged compose.argv)" 'up -d --no-deps --force-recreate web'
equals 'and with images built, no up or run can recreate a database' "$(ups_and_runs)" "${UPS_45}"
cf_case_end
fi # moved-compose

if cf_case_wanted moved-webimage; then
fixture moved-webimage webimage
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-webimage/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-webimage/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "webimage moving recreates rather than restarts" "${OUT}" 'conditional steps ran: 4.5'
contains 'and every built image is rebuilt' "$(logged compose.argv)" 'build --pull=false app horizon scheduler web'
contains 'and the three containers on that image are recreated' "$(logged compose.argv)" 'up -d --no-deps app horizon scheduler'
contains 'and web after them' "$(logged compose.argv)" 'up -d --no-deps --force-recreate web'
equals 'and with images built, no up or run can recreate a database' "$(ups_and_runs)" "${UPS_45}"
cf_case_end
fi # moved-webimage

if cf_case_wanted moved-docker-order; then
fixture moved-docker-order docker
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-docker-order/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-docker-order/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'docker/app moving rebuilds the image' "${OUT}" 'conditional steps ran: 4.5'
contains 'and the three containers on that image are recreated, never restarted alone' \
    "$(logged compose.argv)" 'up -d --no-deps app horizon scheduler'
contains 'and web is recreated after them, because nginx resolves app once at start' \
    "$(logged compose.argv)" 'up -d --no-deps --force-recreate web'
equals 'the images are built before anything is recreated' \
    "$(logged compose.argv | grep -E '^(build|up -d)' | tr '\n' '|')" \
    'build --pull=false app horizon scheduler web|up -d --no-deps app horizon scheduler|up -d --no-deps --force-recreate web|'
equals 'and with images built, no up or run can recreate a database' "$(ups_and_runs)" "${UPS_45}"
cf_case_end
fi # moved-docker-order

if cf_case_wanted moved-frontend; then
fixture moved-frontend frontend
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-frontend/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-frontend/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "frontend moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
equals 'the ups and runs of a deploy that builds the front end alone' "$(ups_and_runs)" '--profile build run --rm assets|'
contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
equals 'and build:retain follows the build and precedes the restart' \
    "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
    '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # moved-frontend

if cf_case_wanted moved-npm; then
fixture moved-npm npm
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-npm/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-npm/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "npm moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
equals 'and build:retain follows the build and precedes the restart' \
    "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
    '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # moved-npm

if cf_case_wanted moved-vite; then
fixture moved-vite vite
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-vite/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-vite/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "vite moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
equals 'and build:retain follows the build and precedes the restart' \
    "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
    '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # moved-vite

if cf_case_wanted moved-publicasset; then
fixture moved-publicasset publicasset
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-publicasset/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-publicasset/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "publicasset moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
equals 'and build:retain follows the build and precedes the restart' \
    "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
    '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # moved-publicasset

if cf_case_wanted moved-pkgjson; then
fixture moved-pkgjson pkgjson
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-pkgjson/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-pkgjson/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "pkgjson moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
equals 'and build:retain follows the build and precedes the restart' \
    "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
    '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # moved-pkgjson

if cf_case_wanted moved-npmrc; then
fixture moved-npmrc npmrc
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-npmrc/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-npmrc/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "npmrc moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
equals 'and build:retain follows the build and precedes the restart' \
    "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
    '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # moved-npmrc

if cf_case_wanted moved-publicbuild; then
fixture moved-publicbuild publicbuild
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-publicbuild/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-publicbuild/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a write under the ignored public/build is not a change at all' "${OUT}" 'conditional steps ran: none'
absent 'no asset build' "$(logged compose.argv)" 'assets'
absent 'and no retain, which would snapshot the build already on disk' "$(logged compose.argv)" 'build:retain'
contains 'so an unchanged bundle is what the verification expects' "${OUT}" 'VERIFY --backend-only'
cf_case_end
fi # moved-publicbuild

if cf_case_wanted moved-nothing; then
fixture moved-nothing
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-nothing/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-nothing/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'nothing moved, so no conditional step ran' "${OUT}" 'conditional steps ran: none'
absent 'no composer install' "$(logged compose.argv)" 'composer install'
absent 'no image build' "$(logged compose.argv)" 'build --pull=false app'
absent 'and nothing is said about the host vhost' "${OUT}" 'HOST VHOST NEEDED'
absent 'which DONE does not carry either' "${OUT}" 'vhost-needed'
contains 'the restart still happens, because the code moved' "$(logged compose.argv)" \
    'restart app horizon scheduler web'
equals 'a deploy that builds no image pulls no base' "$(logged docker.argv | grep '^pull ')" ''
contains 'and says why' "${OUT}" 'BASES not pulled: STEP 4.5 builds no image in this deploy'
equals 'and a deploy in which nothing moved ups and runs nothing' "$(ups_and_runs)" ''
contains 'a postgres on its pin is a VERIFY line' "${OUT}" 'VERIFY postgres runs its pin postgres:1.2.3@sha256:pg-pin'
contains 'a redis on its pin is a VERIFY line' "${OUT}" 'VERIFY redis runs its pin redis:4.5.6@sha256:redis-pin'
contains 'and with both on their pins DONE ends at the verify mode' "${OUT}" ' verify backend-only log '
cf_case_end
fi # moved-nothing

# --- a database that is not on its pin, or cannot be compared with it, is said on DONE ---
off_pin() { # service, its pin
    equals "$1 on an older image, by hand, exits" "${RUN_RC}" 0
    contains "$1 on an older image is named with its pin" "${OUT}" "NOT ON ITS PIN $1: it runs [sha256:older-$1], docker-compose.yml names [$2]"
    contains "$1 on an older image points at its step" "${OUT}" "see .claude/commands/$1-step.md"
    contains "$1 on an older image is on DONE, alone" "${OUT}" " verify backend-only $1-not-on-its-pin log "
}
pin_unknown() { # what, service, what it runs, what is pinned
    equals "$1, by hand, exits" "${RUN_RC}" 0
    contains "$1 is a red line" "${OUT}" "RED: PIN UNKNOWN $2: it runs [$3], docker-compose.yml names [$4]"
    contains "$1 is red on DONE, alone" "${OUT}" " verify backend-only RED $2-pin-unknown log "
}
if cf_case_wanted postgres-off-pin; then
fixture postgres-off-pin
OFF_PIN=postgres
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/postgres-off-pin/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/postgres-off-pin/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
off_pin postgres 'postgres:1.2.3@sha256:pg-pin'
cf_case_end
fi # postgres-off-pin

if cf_case_wanted redis-off-pin; then
fixture redis-off-pin
OFF_PIN=redis
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/redis-off-pin/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/redis-off-pin/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
off_pin redis 'redis:4.5.6@sha256:redis-pin'
cf_case_end
fi # redis-off-pin

if cf_case_wanted postgres-gone; then
fixture postgres-gone
GONE=postgres
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/postgres-gone/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/postgres-gone/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_unknown 'a postgres with no container' postgres unknown 'postgres:1.2.3@sha256:pg-pin'
cf_case_end
fi # postgres-gone

if cf_case_wanted redis-gone; then
fixture redis-gone
GONE=redis
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/redis-gone/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/redis-gone/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_unknown 'a redis with no container' redis unknown 'redis:4.5.6@sha256:redis-pin'
cf_case_end
fi # redis-gone

if cf_case_wanted postgres-unnamed; then
fixture postgres-unnamed
sed -i '/image: postgres:/d' "${CASE}/compose/docker-compose.yml"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/postgres-unnamed/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/postgres-unnamed/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_unknown 'an export naming no postgres' postgres sha256:pinned-postgres nothing
cf_case_end
fi # postgres-unnamed

if cf_case_wanted redis-unnamed; then
fixture redis-unnamed
sed -i '/image: redis:/d' "${CASE}/compose/docker-compose.yml"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/redis-unnamed/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/redis-unnamed/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_unknown 'an export naming no redis' redis sha256:pinned-redis nothing
cf_case_end
fi # redis-unnamed

if cf_case_wanted gone-and-off-pin; then
fixture gone-and-off-pin
GONE=postgres
OFF_PIN=redis
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/gone-and-off-pin/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/gone-and-off-pin/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'with one database gone and the other off its pin, the RED word is last on DONE' "${OUT}" \
    ' verify backend-only redis-not-on-its-pin RED postgres-pin-unknown log '
equals "and root's record holds the RED word alone" "$(recorded | tail -n 1 | sed 's/^.*\.log//')" ' RED postgres-pin-unknown'
cf_case_end
fi # gone-and-off-pin

# --- the bases a rebuild uses are pulled before STEP 1, logged, and never needed after it ---
pulls() { logged docker.argv | grep '^pull '; }
PIN_PULLS=$'pull postgres:1.2.3@sha256:pg-pin\npull redis:4.5.6@sha256:redis-pin'
if cf_case_wanted base-pull; then
fixture base-pull docker
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-pull/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-pull/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
equals 'a rebuild pulls every base its Dockerfiles name' "$(pulls)" $'pull nginx\npull php\n'"${PIN_PULLS}"
equals 'and pulls them before STEP 1 moves the tree' \
    "$(printf '%s\n' "${OUT}" | grep -E '^(BASE|STEP 1 rollback) ' | cut -d' ' -f1-2 | tr '\n' '|')" \
    'BASE nginx|BASE php|BASE postgres:1.2.3@sha256:pg-pin|BASE redis:4.5.6@sha256:redis-pin|STEP 1|'
contains 'each base digest is logged on its BASE line' "${OUT}" 'BASE php php@sha256:digest-of-php'
cf_case_end
fi # base-pull

if cf_case_wanted base-pull-fails; then
fixture base-pull-fails docker
PULL_FAIL=1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-pull-fails/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-pull-fails/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a failed base pull is refused' "${OUT}" 'REFUSED: pulling the base nginx failed, so nothing moved'
equals 'a failed base pull exits as a refusal' "${RUN_RC}" 1
equals 'a failed base pull: the checkout did not move' "$(git_at rev-parse HEAD)" "${LIVE_SHA}"
equals 'a failed base pull: STEP 1 never ran' "$(logged heavy.argv)" ''
cf_case_end
fi # base-pull-fails

if cf_case_wanted base-arg; then
fixture base-arg docker
printf 'ARG BASE\nFROM $BASE\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-arg/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-arg/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a base named by a build argument is refused' "${OUT}" 'REFUSED: the base $BASE names a build argument'
equals 'a base named by a build argument: STEP 1 never ran' "$(logged heavy.argv)" ''
cf_case_end
fi # base-arg

if cf_case_wanted base-no-digest; then
fixture base-no-digest docker
printf 'FROM nodigest:1\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-no-digest/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-no-digest/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a pulled base with no digest is refused' "${OUT}" 'REFUSED: the base nodigest:1 was pulled but docker names no digest'
cf_case_end
fi # base-no-digest

if cf_case_wanted base-stages; then
fixture base-stages docker
printf 'FROM --platform=linux/amd64 php:1 AS build\nFROM build\nFROM scratch\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-stages/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-stages/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
equals 'a build stage, scratch and a --platform flag are not pulled as bases' "$(pulls)" $'pull nginx\npull php:1\n'"${PIN_PULLS}"
cf_case_end
fi # base-stages

if cf_case_wanted base-refs; then
fixture base-refs docker
# shellcheck disable=SC1003  # the backslash ending a fixture line is the continuation under test
printf '%s\n' 'FROM php:1 AS build' 'FROM php:1' 'COPY --from=composer:2 /a /b' 'COPY --from=build /c /d' 'COPY --from=0 /e /f' \
    'RUN --mount=type=cache,target=/x --mount=type=bind,from=node:22,source=/s,target=/t true' \
    'RUN --mount=type=bind,from=build,target=/u --mount=from=1,target=/v true' \
    'RUN --mount=type=cache,target=/y \  ' '# a comment inside the instruction' '' \
    '    --mount=type=bind,from=example/mounted:1,target=/w true' \
    'COPY \' '    --from=example/copied:1 /g /h' >"${CASE}/buildcheck/docker/app/Dockerfile"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-refs/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-refs/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
equals 'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not' "$(pulls)" \
    $'pull composer:2\npull example/copied:1\npull example/mounted:1\npull nginx\npull node:22\npull php:1\n'"${PIN_PULLS}"
cf_case_end
fi # base-refs

if cf_case_wanted base-none; then
fixture base-none docker
printf 'FROM scratch\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-none/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-none/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a Dockerfile naming no base is refused' "${OUT}" 'buildcheck/docker/app/Dockerfile names no base, so nothing moved'
equals 'a Dockerfile naming no base: STEP 1 never ran' "$(logged heavy.argv)" ''
cf_case_end
fi # base-none

pin_refused() { # what, database
    contains "$1 is refused" "${OUT}" "REFUSED: the exported docker-compose.yml does not name one $2 image, so nothing moved"
    equals "$1: exits as a refusal" "${RUN_RC}" 1
    equals "$1: STEP 1 never ran" "$(logged heavy.argv)" ''
}
if cf_case_wanted pin-missing-postgres; then
fixture pin-missing-postgres docker
sed -i '/image: postgres:/d' "${CASE}/compose/docker-compose.yml"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/pin-missing-postgres/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/pin-missing-postgres/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_refused 'a rebuild whose export names no postgres' postgres
cf_case_end
fi # pin-missing-postgres

if cf_case_wanted pin-missing-redis; then
fixture pin-missing-redis docker
sed -i '/image: redis:/d' "${CASE}/compose/docker-compose.yml"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/pin-missing-redis/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/pin-missing-redis/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_refused 'a rebuild whose export names no redis' redis
cf_case_end
fi # pin-missing-redis

if cf_case_wanted pin-twice; then
fixture pin-twice docker
sed -i '0,/redis:4.5.6/s//redis:4.5.7/' "${CASE}/compose/docker-compose.yml"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/pin-twice/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/pin-twice/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
pin_refused 'a rebuild whose export names two redis images' redis
cf_case_end
fi # pin-twice

if cf_case_wanted base-pull-hangs; then
fixture base-pull-hangs docker
PULL_TIMEOUT=1
PULL_HANG=1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-pull-hangs/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-pull-hangs/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a hung base pull is refused' "${OUT}" 'REFUSED: pulling the base'
equals 'a hung base pull: STEP 1 never ran' "$(logged heavy.argv)" ''
cf_case_end
fi # base-pull-hangs

if cf_case_wanted base-no-export; then
fixture base-no-export docker
rm -rf /srv/deploy-test/orbit/base-no-export/buildcheck/docker
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-no-export/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-no-export/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'an export with no Dockerfile is refused' "${OUT}" 'holds no docker/*/Dockerfile, so no base could be named'
cf_case_end
fi # base-no-export

if cf_case_wanted base-diff-fails; then
fixture base-diff-fails docker
CASE_GIT="${BIN}/git-stalls -C ${ROOT}" FAIL_ON='diff --name-only'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-diff-fails/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-diff-fails/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'an unreadable image diff is refused' "${OUT}" 'so no base was pulled and nothing moved'
equals 'an unreadable image diff pulls nothing' "$(pulls)" ''
cf_case_end
fi # base-diff-fails

if cf_case_wanted base-by-hand; then
fixture base-by-hand docker
: >"${LEDGER}"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/base-by-hand/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/base-by-hand/scripts/deploy.sh "${PR_NUMBER}" --gated-by-hand 2>&1)"; deploy_done
equals 'a --gated-by-hand rescue pulls no base' "$(pulls)" ''
contains 'and rebuilds on the bases the box has' "$(logged compose.argv)" 'build --pull=false app horizon scheduler web'
RUNBOOK="${DEPLOY_MD:-${SCRIPT_DIR}/../.claude/commands/deploy.md}"
contains 'the runbook rollback rebuilds without pulling' "$(sed -n '/^## Rollback/,$p' "${RUNBOOK}")" 'build --pull=false'
equals 'a rescue that rebuilds cannot recreate a database either' "$(ups_and_runs)" "${UPS_45}"
equals 'nor can the runbook rollback, by the ups it names' \
    "$(sed -n '/^## Rollback/,$p' "${RUNBOOK}" | sed 's/^ *//' | grep -E '^docker compose .* up ' | tr '\n' '|')" \
    'docker compose -f docker-compose.yml up -d --no-deps app horizon scheduler || exit 1|docker compose -f docker-compose.yml up -d --no-deps --force-recreate web|'
cf_case_end
fi # base-by-hand

if cf_case_wanted moved-nginx; then
fixture moved-nginx nginx
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/moved-nginx/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/moved-nginx/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'deploy/nginx moving says the host vhost is still a hand step' "${OUT}" \
    'HOST VHOST NEEDED, NOT RUN (deploy/nginx moved: deploy/nginx/flights-ghiecode.conf)'
contains 'and names the runbook row, copy step included' "${OUT}" \
    'by hand, in order: nginx -t · copy the file · nginx -t · systemctl reload nginx only if both said syntax is ok'
contains 'and DONE carries it, because one line mid-run is missable' "${OUT}" \
    'root-owned 0 verify backend-only vhost-needed'
absent 'and the script never touches the host file itself' "$(logged compose.argv)" 'nginx'
cf_case_end
fi # moved-nginx

# --- 8. the root-owned count --------------------------------------------------
if cf_case_wanted root-owned-before; then
fixture root-owned-before
ROOT_OWNED=1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/root-owned-before/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/root-owned-before/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a root-owned path before anything is built stops the job' "${OUT}" 'STEPS 1-10 FAILED'
absent 'and nothing is built on it' "$(logged compose.argv)" 'migrate'
cf_case_end
fi # root-owned-before

if cf_case_wanted root-owned-during; then
fixture root-owned-during
ROOT_OWNED=2
ROOT_OWNED_FROM=2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/root-owned-during/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/root-owned-during/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'root-owned paths that appear during the deploy are repaired narrowly' "$(logged find.argv)" \
    "-P ${ROOT} -user root -not -path ${ROOT}/.claude/* -exec chown -h orbit:orbit {} +"
absent 'never with a blanket chown over the tree' "$(logged chown.argv)" "-R orbit:orbit ${ROOT}"
contains 'and the deploy finishes once the count is 0' "${OUT}" 'root-owned 0 verify'
cf_case_end
fi # root-owned-during

# --- 8b. a run that died after the fast-forward -------------------------------
if cf_case_wanted half-finished; then
fixture half-finished
git_at merge -q --ff-only "${MERGE_SHA}"
CLASSIFY_RC=2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/half-finished/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/half-finished/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a checkout already on the merge with no finished deploy is refused, not called nothing to land' \
    "${OUT}" "REFUSED: ${MERGE_SHORT} is on disk and no log in"
contains 'and it says what is live and what may not be' "${OUT}" 'the containers may still be booted on the previous release'
contains 'and which records say what ran' "${OUT}" "'@@STEP n RAN' lines are what did run"
contains 'and the steps left, in order' "${OUT}" 'horizon:terminate IN the horizon container'
contains 'and the rollback' "${OUT}" 'roll back with the block in .claude/commands/deploy.md'
equals 'and it builds nothing' "$(logged heavy.argv)" ''
absent 'and it never says DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # half-finished

if cf_case_wanted already-deployed; then
fixture already-deployed
git_at merge -q --ff-only "${MERGE_SHA}"
printf 'DONE #90 live %s was 1234567 gated ledger root-owned 0 verify full log x\n' \
    "${MERGE_SHA}" >"${LOGS}/20261004T000000Z-pr90.log"
CLASSIFY_RC=2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/already-deployed/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/already-deployed/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a full merge sha an earlier log says DONE for is nothing to land' "${OUT}" 'is already deployed'
absent 'and that is not a refusal' "${OUT}" 'REFUSED'
equals 'and it builds nothing' "$(logged heavy.argv)" ''
cf_case_end
fi # already-deployed

if cf_case_wanted already-deployed-short; then
fixture already-deployed-short
git_at merge -q --ff-only "${MERGE_SHA}"
printf 'DONE #90 live %s was 1234567 gated ledger root-owned 0 verify full log x\n' \
    "$(git_at rev-parse --short HEAD)" >"${LOGS}/20260918T000000Z-pr90.log"
CLASSIFY_RC=2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/already-deployed-short/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/already-deployed-short/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a sha an earlier log says DONE for is nothing to land' "${OUT}" 'is already deployed'
absent 'and a short-sha log from before 2026-10-03 is not a refusal' "${OUT}" 'REFUSED'
cf_case_end
fi # already-deployed-short

if cf_case_wanted head-absent-from-checkout; then
fixture head-absent-from-checkout
sed -i 's/"headRefOid":"[0-9a-f]*"/"headRefOid":"0123456789abcdef0123456789abcdef01234567"/' "${CASE}/gh.json"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/head-absent-from-checkout/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/head-absent-from-checkout/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a head this checkout never had is named, not blamed on the tree' "${OUT}" \
    "REFUSED: PR #90's head 0123456 is not a commit in this checkout"
contains 'and it names the shape that causes it' "${OUT}" 'a squash or a rebase merge'
absent 'and it is not quietly gated as a merge commit instead' "${OUT}" \
    'so the merge commit itself is what must be gated'
cf_case_end
fi # head-absent-from-checkout

# --- 9. a phase that fails ----------------------------------------------------
if cf_case_wanted failing-baseline; then
fixture failing-baseline
BASELINE_RC=1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/failing-baseline/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/failing-baseline/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a baseline that cannot be taken stops the deploy' "${OUT}" 'STEP 0 FAILED rc=1'
equals 'and nothing is built' "$(logged heavy.argv)" ''
absent 'and it never says DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # failing-baseline

if cf_case_wanted failing-step; then
fixture failing-step composer
COMPOSE_FAIL=composer
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/failing-step/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/failing-step/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a failing step says which rc' "${OUT}" 'STEPS 1-10 FAILED rc=1'
contains 'a failing step prints the tail of its log' "${OUT}" 'the last 20 lines of'
absent 'a failing deploy never says DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # failing-step

if cf_case_wanted failing-verify; then
fixture failing-verify
VERIFY_RC=1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/failing-verify/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/failing-verify/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a red verification is a failed deploy' "${OUT}" 'VERIFY FAILED rc=1'
contains 'and it names the rollback' "${OUT}" 'Roll back to'
absent 'and it never says DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # failing-verify

# --- 10. the job lands the merge that was gated, never what main became -------
if cf_case_wanted checkout-ahead; then
fixture checkout-ahead
git_at merge -q --ff-only "${MERGE_SHA}"
git_at commit -q --allow-empty -m 'committed on the box'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/checkout-ahead/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/checkout-ahead/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a checkout ahead of the gated merge fails the job' "${OUT}" 'STEPS 1-10 FAILED'
contains 'and says HEAD is not the resolved merge' "${OUT}" 'is not the resolved merge'
absent 'and never reaches DONE' "${OUT}" 'DONE #90'
cf_case_end
fi # checkout-ahead

if cf_case_wanted main-moves-late; then
fixture main-moves-late
git_at checkout -q -b later "${MERGE_SHA}"
printf 'late\n' >"${ROOT}/app/late.txt"
git_at add -A
git_at commit -q -m late
LATE_SHA="$(git_at rev-parse HEAD)"
git_at checkout -q main
git_at push -q origin later:refs/heads/later
git_at branch -q -D later
printf '%s\n' "${LATE_SHA}" >"${CASE}/prejob-main"
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/main-moves-late/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/main-moves-late/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'main moving under the lock changes nothing' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
equals 'the job lands the resolved merge' "$(git_at rev-parse HEAD)" "${MERGE_SHA}"
absent 'the commit that arrived late never reaches the disk' "$(ls "${ROOT}/app")" 'late.txt'
cf_case_end
fi # main-moves-late

# --- 11. the gates record, and only for a whole run ---------------------------
if grep -q 'PW_ARGS\[@\]}" -eq 0' "${E2E_SH}"; then
    pass 'the browser gate records nothing when it was handed a filter'
else
    fail 'scripts/e2e.sh records a filtered run as a full green, which a deploy would then accept'
fi
# check.sh takes its runner as its one argument, so what it may not record is a
# run that never reached the list: the usage error and the two refusals.
CHECK_CLEARED="$(grep -n '^GATE_FILTERED=0$' "${CHECK_SH}" | head -1 | cut -d: -f1)"
CHECK_LAST_REFUSAL="$(grep -n '^ *exit 2$' "${CHECK_SH}" | tail -1 | cut -d: -f1)"
if [ -n "${CHECK_CLEARED}" ] && [ -n "${CHECK_LAST_REFUSAL}" ] && [ "${CHECK_CLEARED}" -gt "${CHECK_LAST_REFUSAL}" ]; then
    pass "the check gate clears GATE_FILTERED at line ${CHECK_CLEARED}, below its last refusal at ${CHECK_LAST_REFUSAL}"
else
    fail "scripts/check.sh records a run that never reached the list (cleared at [${CHECK_CLEARED}], last refusal at [${CHECK_LAST_REFUSAL}])"
fi
if grep -qE '^gate_record 0$' "${E2E_SH}" && grep -qE '^exit "\$TEARDOWN_STATUS"$' "${E2E_SH}"; then
    pass 'the browser gate records the SUITE and still fails the run on a bad teardown'
else
    fail 'scripts/e2e.sh records teardown status as the suite result: a down -v that fails then writes a red line for a green suite, last-line-wins makes deploy.sh refuse, and an operator re-runs six minutes of browsers for nothing'
fi
for gate in "${CHECK_SH}" "${E2E_SH}"; do
    if grep -q '^gate_ledger_arm$' "${gate}"; then
        pass "$(basename "${gate}") arms the ledger"
    else
        fail "$(basename "${gate}") never arms the ledger, so every run it makes records nothing and every deploy is refused"
    fi
    if grep -q '^set -Eeuo pipefail' "${gate}"; then
        pass "$(basename "${gate}") fires its ERR trap from inside a function"
    else
        fail "$(basename "${gate}") loses errexit failures: without set -E a step that fails inside a function exits the shell without firing the ERR trap, so the red is never recorded"
    fi
done
if grep -qE "trap .*gate_record.* EXIT" "${CHECK_SH}" "${E2E_SH}"; then
    fail 'a gate records from an EXIT trap, which records the teardown and not the suite'
else
    pass 'neither gate records from an EXIT trap'
fi

# --- 11b. the browser gate refuses a tree uid 115 does not own, before docker -----
# The committed e2e.sh, root's, in a case dir only 65534 owns; its ledger arm reaches the fake git-as.
if cf_case_wanted e2e-preflight; then
fixture e2e-preflight
install -m 0755 "${SCRIPT_DIR}/e2e.sh" "${CASE}/scripts/e2e.sh"
: >"${CASE}/e2e-ledger"
dt_dir_is_roots /srv/deploy-test/orbit 700 || { fail 'the run root is not root 0700, so no case dir is handed to another uid'; exit 1; }
chmod 0700 /srv/deploy-test/orbit/e2e-preflight || { fail 'the e2e-preflight case dir could not be made 0700'; exit 1; }
/usr/bin/chown 65534 /srv/deploy-test/orbit/e2e-preflight || { fail 'the e2e-preflight case dir could not be handed to 65534'; exit 1; }
deploy_ready
OUT="$(deploy_env; unset E2E_LANE_TREE DEPLOY_LIB_TEST_CLONE
    GATE_LEDGER=/srv/deploy-test/orbit/e2e-preflight/e2e-ledger \
    PATH=/srv/deploy-test/orbit/e2e-preflight/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/e2e-preflight/scripts/e2e.sh 2>&1)"; deploy_done
contains 'a tree owned by neither root nor 115 is refused for its owner before docker is asked anything' "${OUT}" \
    'this tree must be owned by uid 115'
contains 'and the refusal names the owner it found' "${OUT}" \
    '/srv/deploy-test/orbit/e2e-preflight is owned by uid 65534'
equals 'and the refused browser gate exits' "${RUN_RC}" 1
equals 'and docker is asked nothing' "$(logged docker.argv)" ''
equals 'and its ledger arm asked only the fake git-as' "$(logged git-as.argv)" \
    'orbit -C /srv/deploy-test/orbit/e2e-preflight rev-parse HEAD'
equals 'and the ledger holds no line for a refused tree' "$(wc -l <"${CASE}/e2e-ledger")" '0'
cf_case_end
fi # e2e-preflight

# --- 12. the ledger writer ----------------------------------------------------
if cf_case_wanted ledger-writer; then
fixture ledger-writer
deploy_ready
GATE_LEDGER_GIT="/usr/bin/git -C ${ROOT}"
seams_ready GATE_LEDGER_GIT
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/ledger.sh
. /srv/deploy-test/orbit/ledger-writer/scripts/lib/deploy/ledger.sh
LEDGER_OUT="${CASE}/written"
: >"${LEDGER_OUT}"
gate_ledger_arm
GATE_SUITE_PASSED=1 GATE_LEDGER="${LEDGER_OUT}" \
    gate_ledger_record ci 0 /tmp/ci.log >/dev/null
CLEAN_LINE="$(tail -1 "${LEDGER_OUT}")"
if printf '%s' "${CLEAN_LINE}" | grep -qE "^${LIVE_SHA} ci [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z 0 /tmp/ci\.log $(git_at rev-parse "${LIVE_SHA}^{tree}")$"; then
    pass "the ledger line is <sha> <kind> <utc> <rc> <log> <tree>: ${CLEAN_LINE}"
else
    fail "the ledger line is not <sha> <kind> <utc> <rc> <log> <tree>: ${CLEAN_LINE}"
fi
unset GATE_SUITE_PASSED
GATE_LEDGER="${LEDGER_OUT}" \
    gate_ledger_record ci 0 /tmp/ci.log >/dev/null 2>&1
contains 'rc 0 without the suite saying so is recorded red' "$(tail -1 "${LEDGER_OUT}")" ' ci '
equals 'and the rc recorded is 1' "$(tail -1 "${LEDGER_OUT}" | awk '{print $4}')" '1'
printf 'uncommitted\n' >>"${ROOT}/app/base.txt"
DIRTY_ERR="$(GATE_LEDGER="${LEDGER_OUT}" \
    gate_ledger_record e2e 1 /tmp/e2e.log 2>&1 >/dev/null)"
equals 'a dirty tree writes no row' "$(wc -l <"${LEDGER_OUT}")" '2'
contains 'and says to commit first' "${DIRTY_ERR}" 'gate-ledger: dirty tree: no ledger row — commit, then gate the tip'
unset GATE_LEDGER_GIT
cf_case_end
fi # ledger-writer

# --- 13. a restart is not readiness ------------------------------------------
if cf_case_wanted health-immediate; then
fixture health-immediate
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-immediate/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-immediate/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a container already healthy is waited on for no time at all' "${OUT}" \
    'HEALTH horizon healthy 0s after the restart'
contains 'and the battery still runs' "$(logged verify.argv)" '--backend-only'
contains 'and the deploy finishes' "${OUT}" 'DONE #'
cf_case_end
fi # health-immediate

if cf_case_wanted health-slow; then
fixture health-slow
HEALTHY_AFTER=2
HEALTH_TIMEOUT=9
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-slow/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-slow/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a container that reports healthy late is waited for, not failed' "${OUT}" \
    'HEALTH horizon healthy 1s after the restart'
contains 'and the battery runs once it is healthy' "$(logged verify.argv)" '--backend-only'
contains 'and a slow healthcheck still finishes the deploy' "${OUT}" 'DONE #'
cf_case_end
fi # health-slow

if cf_case_wanted health-never; then
fixture health-never
HEALTHY_AFTER=999
HEALTH_TIMEOUT=2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-never/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-never/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a container that never reports healthy stops before the battery' "${OUT}" \
    'HEALTH TIMEOUT: horizon is (health: starting) 2s after its restart'
contains 'and the timeout says the release is landed and serving' "${OUT}" \
    'THE RELEASE IS LANDED AND SERVING and this is NOT a rollback'
contains 'and it prints the last healthchecks the container itself recorded' "${OUT}" \
    'exit 1: horizon:status said inactive'
absent 'and it never sends the operator to the rollback block' "${OUT}" 'rollback block'
absent 'the battery is not run against a stack that is still starting' "$(logged verify.argv)" '--backend-only'
absent 'and a deploy that stopped there never says DONE' "${OUT}" 'DONE #'
cf_case_end
fi # health-never

if cf_case_wanted health-unreadable; then
fixture health-unreadable
COMPOSE_FAIL='ps horizon'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-unreadable/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-unreadable/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'docker refusing to say is not the same as no healthcheck' "${OUT}" 'HEALTH UNKNOWN'
absent 'and a docker that will not answer is never read as nothing to wait for' "${OUT}" \
    'HEALTH nothing to wait for'
absent 'and the battery is not run on a stack nothing could read' "$(logged verify.argv)" '--backend-only'
absent 'and a deploy that could not read docker never says DONE' "${OUT}" 'DONE #'
cf_case_end
fi # health-unreadable

if cf_case_wanted health-unhealthy; then
fixture health-unhealthy
UNHEALTHY=horizon
HEALTH_TIMEOUT=9
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-unhealthy/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-unhealthy/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a container that is definitively unhealthy is not polled to the timeout' "${OUT}" \
    'HEALTH UNHEALTHY: horizon is (unhealthy) 0s after its restart'
contains 'and it says the release is landed and serving' "${OUT}" \
    'THE RELEASE IS LANDED AND SERVING and this is NOT a rollback'
absent 'and the battery is not run against it' "$(logged verify.argv)" '--backend-only'
cf_case_end
fi # health-unhealthy

if cf_case_wanted health-none; then
fixture health-none
HEALTHCHECKED=none
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-none/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-none/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'the set waited for is what docker reports, not a list in the script' "${OUT}" \
    'HEALTH nothing to wait for'
contains 'and a stack docker never checks still deploys' "${OUT}" 'DONE #'
cf_case_end
fi # health-none

if cf_case_wanted health-elsewhere; then
fixture health-elsewhere
HEALTHCHECKED='app web'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/health-elsewhere/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/health-elsewhere/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a healthcheck on another service moves the wait onto it' "${OUT}" 'HEALTH app web healthy'
absent 'and horizon is not waited for where docker does not check it' "${OUT}" 'HEALTH app horizon'
cf_case_end
fi # health-elsewhere

# --- 14. the helpers deploy.sh reads -----------------------------------------
HELPER_RULE='a helper is read from the script directory, never from the checkout being deployed'
if [ -s "${BREACH_LOG}" ]; then
    fail "${HELPER_RULE} — the script cannot land itself:"$'\n'"$(cat "${BREACH_LOG}")"
else
    pass "${HELPER_RULE}"
fi

# --- 15. every git the deploy runs is bounded: one that never answers is refused, not waited on ---
stalled() { # fixture, STALL_ON argv, [STALL_SKIP earlier matches], [classifier rc]; its run line follows
    fixture "$1"
    CLASSIFY_RC=${4:-1}
    CASE_GIT="${BIN}/git-stalls -C ${ROOT}" GIT_TIMEOUT=1 STALL_ON="$2" STALL_SKIP="${3:-0}"
}
untouched() { # name
    equals "$1: the checkout did not move" "$(git_at rev-parse HEAD)" "${LIVE_SHA}"
    equals "$1: no heavy-work job ran" "$(logged heavy.argv)" ''
}
job_stalled() { # name, log line
    contains "$1 fails the job" "${OUT}" 'STEPS 1-10 FAILED rc=1'
    contains "$1 is named as a timeout" "${OUT}" "$2"
    absent "$1: nothing is DONE" "${OUT}" 'DONE #'
}
TIMED_OUT='REFUSED: git did not answer in 1s:'

if cf_case_wanted stall-branch; then
stalled stall-branch 'rev-parse --abbrev-ref HEAD'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-branch/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-branch/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
equals 'a branch read that never answers exits' "${RUN_RC}" 1
contains 'and is refused as a timeout' "${OUT}" "${TIMED_OUT} ${BIN}/git-stalls -C ${CASE}/orbit rev-parse --abbrev-ref HEAD"
untouched 'a branch read that never answers'
cf_case_end
fi # stall-branch

if cf_case_wanted fail-branch; then
fixture fail-branch
CASE_GIT="${BIN}/git-stalls -C ${ROOT}" FAIL_ON='rev-parse --abbrev-ref HEAD'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/fail-branch/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 60 /bin/bash /srv/deploy-test/orbit/fail-branch/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a branch read git fails is named as that failure' "${OUT}" "reading the branch of ${ROOT} exited 128"
absent 'not as a checkout off main' "${OUT}" 'is not on main'
cf_case_end
fi # fail-branch

if cf_case_wanted stall-log; then
stalled stall-log 'log --oneline -3'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-log/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-log/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a history read that never answers is refused' "${OUT}" "${TIMED_OUT} ${BIN}/git-stalls -C ${CASE}/orbit log --oneline -3"
untouched 'a history read that never answers'
cf_case_end
fi # stall-log

if cf_case_wanted stall-head-fetch; then
stalled stall-head-fetch 'fetch origin'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-head-fetch/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-head-fetch/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "the head check's fetch that never answers is refused" "${OUT}" "${TIMED_OUT} ${BIN}/git-stalls -C ${CASE}/orbit fetch origin"
untouched "the head check's fetch that never answers"
cf_case_end
fi # stall-head-fetch

if cf_case_wanted stall-head-cat; then
stalled stall-head-cat 'cat-file -e'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-head-cat/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-head-cat/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains "the head check's commit read that never answers is refused" "${OUT}" "${TIMED_OUT} ${BIN}/git-stalls -C ${CASE}/orbit cat-file -e"
untouched "the head check's commit read that never answers"
cf_case_end
fi # stall-head-cat

if cf_case_wanted stall-before; then
stalled stall-before 'rev-parse --short HEAD'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-before/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-before/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a rollback-target read that never answers is refused' "${OUT}" "${TIMED_OUT} ${BIN}/git-stalls -C ${CASE}/orbit rev-parse --short HEAD"
absent 'and nothing reaches STEP 1' "${OUT}" 'STEP 1 rollback target'
untouched 'a rollback-target read that never answers'
cf_case_end
fi # stall-before

if cf_case_wanted stall-job-status; then
stalled stall-job-status 'status --short'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-job-status/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-job-status/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
job_stalled "the job's status that never answers" 'STEP 1 FAILED: git did not answer in 1s, and the live tree did not move'
equals "the job's status that never answers: the checkout did not move" "$(git_at rev-parse HEAD)" "${LIVE_SHA}"
cf_case_end
fi # stall-job-status

if cf_case_wanted stall-job-fetch; then
stalled stall-job-fetch 'fetch origin' 2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-job-fetch/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-job-fetch/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
job_stalled "the job's fetch that never answers" 'STEP 1 FAILED: git did not answer in 1s, and the live tree did not move'
equals "the job's fetch that never answers: the checkout did not move" "$(git_at rev-parse HEAD)" "${LIVE_SHA}"
cf_case_end
fi # stall-job-fetch

if cf_case_wanted stall-job-merge; then
stalled stall-job-merge 'merge --ff-only'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-job-merge/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-job-merge/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
job_stalled "the job's fast-forward that never answers" "STEP 1 FAILED: git did not answer in 1s merging ${MERGE_SHA}"
absent 'and no migration runs after it' "$(logged compose.argv)" 'migrate --force'
cf_case_end
fi # stall-job-merge

if cf_case_wanted stall-job-landed; then
stalled stall-job-landed 'rev-parse HEAD' 2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-job-landed/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-job-landed/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
job_stalled "the job's landed-head read that never answers" 'STEP 1 FAILED: git did not answer in 1s, so the landed commit is unknown'
absent 'and no migration runs after it' "$(logged compose.argv)" 'migrate --force'
cf_case_end
fi # stall-job-landed

if cf_case_wanted stall-base-diff; then
stalled stall-base-diff 'diff --name-only'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-base-diff/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-base-diff/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a base read that never answers is refused' "${OUT}" 'REFUSED: git did not answer in 1s'
untouched 'a base read that never answers'
cf_case_end
fi # stall-base-diff

if cf_case_wanted stall-job-diff; then
stalled stall-job-diff 'diff --name-only' 1
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-job-diff/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-job-diff/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
job_stalled "the job's what-moved read that never answers" 'STEP 3 FAILED: git did not answer in 1s reading what moved'
absent 'and no migration runs after it' "$(logged compose.argv)" 'migrate --force'
cf_case_end
fi # stall-job-diff

if cf_case_wanted stall-vhost; then
stalled stall-vhost 'diff --name-only' 4
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-vhost/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-vhost/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a vhost read that never answers is announced' "${OUT}" 'HOST VHOST UNKNOWN: git did not answer in 1s'
contains 'and DONE carries it' "${OUT}" 'vhost-unknown'
cf_case_end
fi # stall-vhost

if cf_case_wanted stall-land-merge; then
stalled stall-land-merge 'merge --ff-only' 0 0
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-land-merge/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-land-merge/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
equals 'a landing whose fast-forward never answers exits' "${RUN_RC}" 4
contains 'and is not called unchanged' "${OUT}" "NOT LANDED: git did not answer in 1s merging ${MERGE_SHA}"
absent 'and it never says DONE' "${OUT}" 'DONE #'
cf_case_end
fi # stall-land-merge

if cf_case_wanted stall-land-head; then
stalled stall-land-head 'rev-parse --short HEAD' 1 0
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-land-head/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-land-head/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a landing whose head read never answers says the head is unknown' "${OUT}" 'head unknown (git did not answer in 1s)'
contains 'and DONE carries it as RED' "${OUT}" 'RED head unknown'
cf_case_end
fi # stall-land-head

if cf_case_wanted stall-nothing; then
stalled stall-nothing 'rev-parse HEAD' 0 2
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-nothing/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-nothing/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
contains 'a nothing-to-land head read that never answers is refused' "${OUT}" "${TIMED_OUT} ${BIN}/git-stalls -C ${CASE}/orbit rev-parse HEAD"
absent 'and it is not called nothing to land' "${OUT}" 'NOTHING TO LAND'
cf_case_end
fi # stall-nothing

if cf_case_wanted stall-classifier; then
fixture stall-classifier
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
CASE_GIT="${BIN}/git-stalls -C ${ROOT}" GIT_TIMEOUT=1 STALL_ON='merge-base --is-ancestor'
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/stall-classifier/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 20 /bin/bash /srv/deploy-test/orbit/stall-classifier/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
equals 'a classifier whose git never answers exits' "${RUN_RC}" 1
contains 'and is stopped as a timeout' "${OUT}" "STOP: git did not answer in 1s while the classifier read ${ROOT}"
absent 'and it is not read as git failing' "${OUT}" 'STOP: git itself failed'
untouched 'a classifier whose git never answers'
cf_case_end
fi # stall-classifier

# --- 16. from main: deploy-on-merge's judge (card 614) ------------------------
if cf_case_wanted fm-usage; then
fixture fm-usage frommain
for bad in '--from-main 90' '--decide-only' '90 --decide-only' '--from-main --gated-by-hand'; do
    deploy_ready
    # shellcheck disable=SC2086
    OUT="$(deploy_env
        PATH=/srv/deploy-test/orbit/fm-usage/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        /bin/bash /srv/deploy-test/orbit/fm-usage/scripts/deploy.sh ${bad} 2>&1)"; deploy_done
    equals "the words [${bad}] exit" "${RUN_RC}" 64
done
contains 'they print the usage, naming --from-main' "${OUT}" \
    'usage: fleet-deploy orbit <PR#> [--gated-by-hand] | scripts/deploy.sh --from-main [--decide-only]'
cf_case_end
fi # fm-usage

record_row() {
    install -d -m 700 "${CASE}/records"
    ( umask 077; printf '%s\n' "$1" >>"${CASE}/records/orbit.record" )
}
fm_case() { # name, the commit origin's main names, as a word read from this template's shas, [moved...]
    fixture "$1" frommain "${@:3}"
    case $2 in
        good) MERGE_SHA=${FM_GOOD} ;;
        unsigned) MERGE_SHA=${FM_UNSIGNED} ;;
        moved) MERGE_SHA=${FM_MOVED} ;;
        local) MERGE_SHA=${FM_LOCAL} ;;
        head) MERGE_SHA=${HEAD_SHA} ;;
        *) fail "fm_case $1: [$2] names no commit of the template"; exit 1 ;;
    esac
    printf '%s\n' "${MERGE_SHA}" >"${CASE}/export-sha"
    git -C "${CASE}/origin.git" update-ref refs/heads/main "${MERGE_SHA}"
    git init -q --bare "${CASE}/mirror.git"
    mkdir -m 700 "${CASE}/gnupg"
    printf 'good\n' >"${CASE}/gnupg/fake-mode"
    : >"${CASE}/deploy-key"
    record_row "DONE ${LIVE_SHA} 2026-10-01T00:00:00Z fixture"
    printf '%s\n' "$(( FM_TS + 60 ))" >"${CASE}/now"
}
live_is() { # name, sha
    if [ "$(git_at rev-parse HEAD)" = "$2" ]; then pass "$1"; else fail "$1 — the checkout is at $(git_at rev-parse --short HEAD)"; fi
}
refused_untouched() { # name
    equals "$1 exits" "${RUN_RC}" 2
    absent "$1: nothing reaches STEP 1" "${OUT}" 'STEP 1 rollback target'
    absent "$1: no heavy-work job" "$(logged heavy.argv)" 'orbit-deploy'
    absent "$1: no DONE line" "${OUT}" 'DONE #'
    live_is "$1: the live tree did not move" "${LIVE_SHA}"
}

if cf_case_wanted fm-good; then
fm_case fm-good good
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-good/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-good/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a signed, gated, fresh merge deploys and exits' "${RUN_RC}" 0
contains 'it names the main it judges first' "${OUT}" "JUDGING main ${FM_GOOD} from ${CASE}/mirror.git"
contains 'it judges main from the mirror' "${OUT}" "JUDGED #${PR_NUMBER} main ${FM_GOOD}: GitHub's signed merge of head ${HEAD_SHA}"
contains 'the lock is held' "${OUT}" "LOCK ${CASE}/deploy.lock held"
equals 'and the job does not inherit the lock' "$(logged lock-fd)" ''
contains 'the DONE line carries the merge' "${OUT}" "DONE #${PR_NUMBER} live ${FM_GOOD}"
contains 'and says deploy-on-merge deployed it' "${OUT}" '; deployed by deploy-on-merge'
live_is 'and the checkout is on the merge' "${FM_GOOD}"
contains "root's record ends on the merge" "$(recorded | tail -n 1)" "DONE ${FM_GOOD} "
contains 'the signature is checked against the pinned keyring' "$(cat "${CASE}/gnupg/verify-calls" 2>/dev/null)" "${CASE}/gnupg"
contains 'heavy-work waits no longer than the freshness window left' "$(logged heavy.maxwait)" "$(( 1800 - 60 ))"
contains 'the job re-judges freshness once it has the slot' "$(cat "${LOGS}"/*.log 2>/dev/null)" "-le $(( FM_TS + 1800 )) ] || { echo \"TOO LATE:"
cf_case_end
fi # fm-good

if cf_case_wanted fm-off-pin; then
fm_case fm-off-pin good
OFF_PIN=redis
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-off-pin/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-off-pin/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a database off its pin still exits' "${RUN_RC}" 0
contains 'from main, a database off its pin is on DONE' "$(printf '%s\n' "${OUT}" | grep '^DONE #')" ' redis-not-on-its-pin'
cf_case_end
fi # fm-off-pin

if cf_case_wanted fm-pin-unknown; then
fm_case fm-pin-unknown good
GONE=redis
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-pin-unknown/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-pin-unknown/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a pin that cannot be compared exits' "${RUN_RC}" 3
contains 'from main, a pin that cannot be compared is red on DONE' "$(printf '%s\n' "${OUT}" | grep '^DONE #')" ' RED redis-pin-unknown'
cf_case_end
fi # fm-pin-unknown

if cf_case_wanted fm-docs; then
fm_case fm-docs good
CLASSIFY_RC=0
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-docs/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-docs/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a docs-only merge lands and exits' "${RUN_RC}" 0
contains 'it lands without the job' "${OUT}" "LANDED docs-only ${FM_GOOD:0:7}"
contains "and root's record ends on it" "$(recorded | tail -n 1)" "DONE ${FM_GOOD} "
cf_case_end
fi # fm-docs

if cf_case_wanted fm-docs-down; then
fm_case fm-docs-down good
CLASSIFY_RC=0
CURL_CODE=500
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-docs-down/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-docs-down/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a docs-only landing onto a site that stopped answering exits' "${RUN_RC}" 4
cf_case_end
fi # fm-docs-down

if cf_case_wanted fm-docs-noff; then
fm_case fm-docs-noff good
CLASSIFY_RC=0
CASE_GIT="${BIN}/git-stalls -C ${ROOT}" FAIL_ON='merge --ff-only'
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-docs-noff/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-docs-noff/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a refused fast-forward, which moves nothing, exits' "${RUN_RC}" 2
live_is 'and the live tree did not move' "${LIVE_SHA}"
cf_case_end
fi # fm-docs-noff

if cf_case_wanted fm-no-fetch; then
fm_case fm-no-fetch good
CASE_GIT="${BIN}/git-stalls -C ${ROOT}" FAIL_ON='fetch origin'
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-no-fetch/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-no-fetch/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a live checkout that cannot fetch main is refused before the classifier' "${OUT}" \
    "REFUSED: fetching origin into ${ROOT} failed, so the classifier could not read main ${FM_GOOD}"
refused_untouched 'a live checkout that cannot fetch'
cf_case_end
fi # fm-no-fetch

if cf_case_wanted fm-late; then
fm_case fm-late good
printf '%s\n' "$(( FM_TS + 1801 ))" >"${CASE}/slot-at"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-late/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-late/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'a slot won after the window closed is refused and exits' "${RUN_RC}" 2
contains 'it says TOO LATE' "${OUT}" "TOO LATE: main ${FM_GOOD} did not get the heavy-work slot"
absent 'and names no rollback target' "${OUT}" 'ROLLBACK TARGET'
live_is 'and the live tree did not move' "${LIVE_SHA}"
cf_case_end
fi # fm-late

if cf_case_wanted fm-giveup; then
fm_case fm-giveup good
: >"${CASE}/heavy-giveup"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-giveup/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-giveup/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'a heavy-work give-up is refused and exits' "${RUN_RC}" 2
contains 'as too late' "${OUT}" 'did not get the heavy-work slot inside its freshness window'
cf_case_end
fi # fm-giveup

if cf_case_wanted fm-dirtied; then
fm_case fm-dirtied good
: >"${CASE}/heavy-giveup"
: >"${CASE}/heavy-dirties"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-dirtied/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-dirtied/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'a failed job that left a file in the live tree is a failure after STEP 1 and exits' "${RUN_RC}" 4
contains 'and names the rollback target' "${OUT}" "ROLLBACK TARGET ${LIVE_SHA}"
cf_case_end
fi # fm-dirtied

if cf_case_wanted fm-migrate; then
fm_case fm-migrate good
COMPOSE_FAIL=migrate
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-migrate/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-migrate/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, a step that fails after the fast-forward exits' "${RUN_RC}" 4
contains 'and names the rollback target' "${OUT}" "ROLLBACK TARGET ${LIVE_SHA}"
cf_case_end
fi # fm-migrate

if cf_case_wanted fm-decide; then
fm_case fm-decide good
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-decide/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-decide/scripts/deploy.sh --from-main --decide-only 2>&1)"; deploy_done
equals '--decide-only on a deployable merge exits' "${RUN_RC}" 0
contains 'it says what it would deploy' "${OUT}" "WOULD DEPLOY #${PR_NUMBER} ${FM_GOOD} head ${HEAD_SHA} was ${LIVE_SHA}"
absent 'and stops before STEP 1' "${OUT}" 'STEP 1 rollback target'
live_is '--decide-only: the live tree did not move' "${LIVE_SHA}"
cf_case_end
fi # fm-decide

if cf_case_wanted fm-decide-classifier-stops; then
fm_case fm-decide-classifier-stops good
CLASSIFY_RC=3
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-decide-classifier-stops/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-decide-classifier-stops/scripts/deploy.sh --from-main --decide-only 2>&1)"; deploy_done
equals '--decide-only on a merge the classifier refuses exits' "${RUN_RC}" 2
contains 'it is the classifier STOP' "${OUT}" 'STOP: the classifier refused.'
absent 'and never says it would deploy' "${OUT}" 'WOULD DEPLOY'
cf_case_end
fi # fm-decide-classifier-stops

if cf_case_wanted fm-live; then
fm_case fm-live good
record_row "DONE ${FM_GOOD} 2026-10-02T00:00:00Z fixture"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-live/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-live/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'main that is already root record exits' "${RUN_RC}" 0
contains 'is already live' "${OUT}" "ALREADY LIVE main ${FM_GOOD}"
absent 'and nothing runs' "$(logged heavy.argv)" 'orbit-deploy'
cf_case_end
fi # fm-live

if cf_case_wanted fm-red-e2e; then
fm_case fm-red-e2e good
printf '%s ci 2026-10-15T20:00:00Z 0 -\n%s e2e 2026-10-15T20:30:00Z 1 -\n' "${HEAD_SHA}" "${HEAD_SHA}" >"${LEDGER}"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-red-e2e/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-red-e2e/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'from main, a red e2e row is refused' "${OUT}" "REFUSED: the ledger holds no green e2e for ${HEAD_SHA:0:7}"
refused_untouched 'from main, red e2e'
cf_case_end
fi # fm-red-e2e

if cf_case_wanted fm-unsigned; then
fm_case fm-unsigned unsigned
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-unsigned/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-unsigned/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'an unsigned merge is refused' "${OUT}" 'carries no good GitHub signature (%G? N)'
refused_untouched 'an unsigned merge'
cf_case_end
fi # fm-unsigned

if cf_case_wanted fm-wrong-key; then
fm_case fm-wrong-key good
printf 'wrong-key\n' >"${CASE}/gnupg/fake-mode"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-wrong-key/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-wrong-key/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a merge signed by another key is refused' "${OUT}" "not GitHub's web-flow key 968479A1AFF927E37D1A566BB5690EEEBB952194"
refused_untouched 'another key'
cf_case_end
fi # fm-wrong-key

if cf_case_wanted fm-moved; then
fm_case fm-moved moved
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-moved/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-moved/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a merge whose tree is not its head is refused' "${OUT}" "is not the tree of its head ${HEAD_SHA}"
refused_untouched 'a moved tree'
cf_case_end
fi # fm-moved

if cf_case_wanted fm-one-parent; then
fm_case fm-one-parent head
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-one-parent/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-one-parent/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a one-parent main is refused' "${OUT}" "main ${HEAD_SHA} has 1 parent(s)"
refused_untouched 'a one-parent main'
cf_case_end
fi # fm-one-parent

if cf_case_wanted fm-local; then
fm_case fm-local local
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-local/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a merge someone else committed is refused' "${OUT}" 'was not committed by GitHub <noreply@github.com>'
refused_untouched 'a local merge'
cf_case_end
fi # fm-local

if cf_case_wanted fm-stale; then
fm_case fm-stale good
printf '%s\n' "$(( FM_TS + 1801 ))" >"${CASE}/now"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-stale/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-stale/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a merge older than 30 minutes is refused' "${OUT}" 'past the 30-min window an unattended deploy has'
refused_untouched 'a stale merge'
cf_case_end
fi # fm-stale

if cf_case_wanted fm-no-record; then
fm_case fm-no-record good
rm -f "${CASE}/records/orbit.record"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-no-record/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-no-record/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'no live record is refused' "${OUT}" 'so root has no live record: fleet-deploy-on-merge --seed orbit writes the first one.'
refused_untouched 'no record'
cf_case_end
fi # fm-no-record

if cf_case_wanted fm-tree-moved; then
fm_case fm-tree-moved good
record_row "DONE ${FM_UNSIGNED} 2026-10-02T00:00:00Z fixture"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-tree-moved/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-tree-moved/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains "a live tree that is not root's record is refused loudly" "${OUT}" "LIVE TREE MOVED: ${ROOT}/.git/HEAD is ${LIVE_SHA}"
refused_untouched 'a moved live tree'
cf_case_end
fi # fm-tree-moved

if cf_case_wanted fm-open-record; then
fm_case fm-open-record good
chmod 644 "${CASE}/records/orbit.record"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-open-record/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-open-record/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a record others can read is refused' "${OUT}" "root's record ${CASE}/records/orbit.record is not a 600 file in a 700 directory, both owned by uid $(id -u): nothing is judged"
refused_untouched 'an unsafe record'
cf_case_end
fi # fm-open-record

if cf_case_wanted fm-short-record; then
fm_case fm-short-record good
record_row "DONE ${LIVE_SHA:0:12} 2026-10-02T00:00:00Z fixture"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-short-record/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-short-record/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a short-sha record is refused, never expanded' "${OUT}" "(${LIVE_SHA:0:12} in ${CASE}/records/orbit.record) is not a full sha"
refused_untouched 'a short-sha record'
cf_case_end
fi # fm-short-record

if cf_case_wanted fm-not-ancestor; then
fm_case fm-not-ancestor good
git_at reset -q --hard "${FM_UNSIGNED}"
record_row "DONE ${FM_UNSIGNED} 2026-10-02T00:00:00Z fixture"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-not-ancestor/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-not-ancestor/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a record main does not descend from is refused' "${OUT}" "root's record ${FM_UNSIGNED} is not an ancestor of main ${FM_GOOD}"
equals 'a record main does not descend from exits' "${RUN_RC}" 2
absent 'a record main does not descend from: nothing reaches STEP 1' "${OUT}" 'STEP 1 rollback target'
live_is 'a record main does not descend from: the live tree did not move' "${FM_UNSIGNED}"
cf_case_end
fi # fm-not-ancestor

if cf_case_wanted fm-no-key; then
fm_case fm-no-key good
rm -f "${CASE}/deploy-key"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-no-key/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-no-key/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a missing deploy key is refused' "${OUT}" "the deploy key ${CASE}/deploy-key is not a regular file"
refused_untouched 'no deploy key'
cf_case_end
fi # fm-no-key

if cf_case_wanted fm-mirror-stalls; then
fm_case fm-mirror-stalls good
MIRROR_GIT='git-mirror-stalls'
GIT_TIMEOUT=1
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-mirror-stalls/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 60 /bin/bash /srv/deploy-test/orbit/fm-mirror-stalls/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a mirror fetch that never answers is refused as a timeout' "${OUT}" "REFUSED: git did not answer in 1s in the mirror ${CASE}/mirror.git: git fetch"
refused_untouched 'a stalled mirror'
cf_case_end
fi # fm-mirror-stalls

if cf_case_wanted fm-red; then
fm_case fm-red good
CLASSIFY_RC=0
CASE_GIT="${BIN}/git-stalls -C ${ROOT}" STALL_ON='rev-parse --short HEAD' GIT_TIMEOUT=1
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-red/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/bin/timeout 60 /bin/bash /srv/deploy-test/orbit/fm-red/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'from main, live with a RED, exits' "${RUN_RC}" 3
contains 'and the DONE line carries it' "$(printf '%s\n' "${OUT}" | grep '^DONE #')" 'RED head unknown'
cf_case_end
fi # fm-red

if cf_case_wanted fm-vhost; then
fm_case fm-vhost good nginx
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-vhost/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-vhost/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'from main, a moved deploy/nginx is a RED line naming the sha' "${OUT}" "RED: HOST VHOST NEEDED ${FM_GOOD}: deploy by the runbook"
equals 'a moved vhost, the alarm code, exits' "${RUN_RC}" 6
absent 'a moved vhost: nothing reaches STEP 1' "${OUT}" 'STEP 1 rollback target'
absent 'a moved vhost: no heavy-work job' "$(logged heavy.argv)" 'orbit-deploy'
live_is 'a moved vhost: the live tree did not move' "${LIVE_SHA}"
equals 'and the alarmed sha is kept beside the lock' "$(cat "${CASE}/deploy.vhost-red" 2>/dev/null)" "${FM_GOOD}"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-vhost/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-vhost/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'the same moved vhost again exits' "${RUN_RC}" 2
contains 'refuses without a second alarm' "${OUT}" "REFUSED: HOST VHOST NEEDED ${FM_GOOD}, alarmed once already"
absent 'and prints no second RED line' "${OUT}" 'RED: HOST VHOST'
cf_case_end
fi # fm-vhost

if cf_case_wanted fm-vhost-new-sha; then
fm_case fm-vhost-new-sha good nginx
printf '%s\n' "${LIVE_SHA}" >"${CASE}/deploy.vhost-red"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-vhost-new-sha/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-vhost-new-sha/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'a moved vhost on a sha not yet alarmed, the alarm code, exits' "${RUN_RC}" 6
contains 'an earlier sha alarmed still leaves a RED line naming the new one' "${OUT}" "RED: HOST VHOST NEEDED ${FM_GOOD}: deploy by the runbook"
equals 'and the new sha is kept after the earlier one' "$(cat "${CASE}/deploy.vhost-red" 2>/dev/null)" "$(printf '%s\n%s' "${LIVE_SHA}" "${FM_GOOD}")"
cf_case_end
fi # fm-vhost-new-sha

if cf_case_wanted fm-vhost-shadow; then
fm_case fm-vhost-shadow good nginx
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-vhost-shadow/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-vhost-shadow/scripts/deploy.sh --from-main --decide-only 2>&1)"; deploy_done
equals '--decide-only on a moved vhost, the alarm code, exits' "${RUN_RC}" 6
contains '--decide-only on a moved vhost is the same RED line' "${OUT}" "RED: HOST VHOST NEEDED ${FM_GOOD}: deploy by the runbook"
absent '--decide-only on a moved vhost never says it would deploy' "${OUT}" 'WOULD DEPLOY'
cf_case_end
fi # fm-vhost-shadow

if cf_case_wanted fm-vhost-unnoted; then
fm_case fm-vhost-unnoted good nginx
mkdir "${CASE}/deploy.vhost-red"
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-vhost-unnoted/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-vhost-unnoted/scripts/deploy.sh --from-main 2>&1)"; deploy_done
equals 'a vhost marker that cannot be written, the alarm code, exits' "${RUN_RC}" 6
contains 'and says it cannot note the sha' "${OUT}" "cannot note ${FM_GOOD} in ${CASE}/deploy.vhost-red, so the next tick alarms again"
cf_case_end
fi # fm-vhost-unnoted

if cf_case_wanted fm-vhost-nodiff; then
fm_case fm-vhost-nodiff good nginx
MIRROR_GIT='git-mirror-nodiff'
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-vhost-nodiff/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-vhost-nodiff/scripts/deploy.sh --from-main 2>&1)"; deploy_done
contains 'a vhost diff the mirror cannot answer is refused' "${OUT}" 'the mirror cannot say whether deploy/nginx moved'
refused_untouched 'no vhost answer'
cf_case_end
fi # fm-vhost-nodiff

if cf_case_wanted fm-lock; then
fm_case fm-lock good
exec 7>>"${CASE}/deploy.lock"
flock -n 7
deploy_ready
OUT="$(MERGE_SHA=''; deploy_env
    PATH=/srv/deploy-test/orbit/fm-lock/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/fm-lock/scripts/deploy.sh --from-main 2>&1)"; deploy_done
exec 7>&-
contains 'a held deploy lock is refused' "${OUT}" "REFUSED: another deploy holds ${CASE}/deploy.lock"
equals 'lock busy, a code of its own, exits' "${RUN_RC}" 5
live_is 'lock busy: the live tree did not move' "${LIVE_SHA}"
cf_case_end
fi # fm-lock

if cf_case_wanted hand-lock; then
fixture hand-lock
exec 7>>"${CASE}/deploy.lock"
flock -n 7
deploy_ready
OUT="$(deploy_env
    PATH=/srv/deploy-test/orbit/hand-lock/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash /srv/deploy-test/orbit/hand-lock/scripts/deploy.sh "${PR_NUMBER}" 2>&1)"; deploy_done
exec 7>&-
contains 'a hand deploy takes the same lock' "${OUT}" "REFUSED: another deploy holds ${CASE}/deploy.lock"
equals 'and a busy lock exits' "${RUN_RC}" 5
cf_case_end
fi # hand-lock

LEFT="$(sed -n 's/^-\([a-z0-9-]*\).*/\1/p' "${SCRIPT_DIR}/deploy-test-cases.txt")"
printf '\ndeploy-test: %s cases left the root-run suite: %s\n' "$(printf '%s\n' "${LEFT}" | grep -c .)" \
    "$(printf '%s\n' "${LEFT}" | paste -sd, - | sed 's/,/, /g')"

while IFS= read -r line; do
    [ -z "${line}" ] || fail "check-filter: ${line}"
done <<<"$(cf_finish)"
printf 'TIMING templates=%s cases=%s\n' "$(seconds "${TEMPLATE_US}")" "$(seconds "$(($(now_us) - CASES_START - TEMPLATE_US))")"

if [ "${fails}" -eq 0 ]; then
    printf '\ndeploy-test: all checks passed\n'
    exit 0
fi
printf '\ndeploy-test: %s check(s) failed\n' "${fails}" >&2
exit 1