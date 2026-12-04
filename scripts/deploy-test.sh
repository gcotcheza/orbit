#!/usr/bin/env bash
# Guards scripts/deploy.sh and the deploy lib it sources: every refusal,
# both landing paths, every conditional step and the ledger writer, against
# fakes in a temp directory.
#
#   scripts/deploy-test.sh          the whole list, as root
#   cp -r scripts <dir> && DEPLOY_SH=<dir>/deploy.sh scripts/deploy-test.sh
#                                   same list against a mutated copy (red proofs);
#                                   GATE_LEDGER_LIB= does the same for the writer;
#                                   a lib/deploy/ beside that deploy.sh is the lib under test
#                                   DEPLOY_TEST_TEMPLATES=<dir> keeps the fixture repos
#                                   there, built once for every run that shares it
#                                   DEPLOY_MD=<file> reads that runbook instead
#
# Each case runs a root 700 copy of deploy.sh and lib/ under DEPLOY_TEST_ROOT (default: the
# tree's lane), because the library refuses a copy below any dir root does not own alone.
# It never reads /var/www/orbit, never runs docker, never runs gh and never runs
# git-as: every one of those is a fake whose argv is what the assertions read.
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { printf 'deploy-test: REFUSED: run as root; the deploy library refuses any copy root does not own alone.\n' >&2; exit 1; }
umask 022

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
DEPLOY_SH="${DEPLOY_SH:-${SCRIPT_DIR}/deploy.sh}"
# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "${SCRIPT_DIR}/lib/gate/deploy-lib.sh"
deploy_lib_ready || exit 1
LIB_UNDER_TEST="$(dirname -- "${DEPLOY_SH}")/lib/deploy"
[ -d "${LIB_UNDER_TEST}" ] || LIB_UNDER_TEST="${DEPLOY_LIB}"
LEDGER_LIB="${GATE_LEDGER_LIB:-${LIB_UNDER_TEST}/ledger.sh}"
CHECK_SH="${CHECK_SH:-${SCRIPT_DIR}/check.sh}"
E2E_SH="${E2E_SH:-${SCRIPT_DIR}/e2e.sh}"
PR_NUMBER=90

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }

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

# shellcheck source=scripts/lib/gate/lane-work-dir.sh
. "${SCRIPT_DIR}/lib/gate/lane-work-dir.sh"
if [ -n "${DEPLOY_TEST_ROOT:-}" ]; then
    WORK="$(mktemp -d "${DEPLOY_TEST_ROOT}/orbit-deploy-test.XXXXXXXX")" || exit 1
else
    WORK="$(gate_lane_work_dir "${SCRIPT_DIR}/.." orbit-deploy-test)" || exit 1
fi
trap 'rm -rf "${WORK:?}"' EXIT
# Bare fake names resolve through the committed shim, which runs only FAKE_BIN under WORK. decision: deploy-test-fakes-go-through-a-committed-shim
PATH="${SCRIPT_DIR}/test-bin:${PATH}"
BREACH_LOG="${WORK}/checkout-helpers.argv"
: >"${BREACH_LOG}"
# Belt and braces: run_deploy names every one of these per case, and nothing falls back to root's.
export DEPLOY_RECORD_ROOT="${WORK}/no-record" GATE_LEDGER="${WORK}/no-ledger" DEPLOY_LOG_ROOT="${WORK}/no-logs"

git_at() { git -C "$ROOT" -c user.name=t -c user.email=t@example.invalid "$@"; }

# --- 0. the test-bin shim -------------------------------------------------------
if bash -- "${SCRIPT_DIR}/test-bin-test.sh"; then
    pass 'the test-bin shim confines itself (scripts/test-bin-test.sh)'
else
    fail 'scripts/test-bin-test.sh failed, so the shim every fake goes through is not proved confined'
fi

write_fakes() {
    cat >"${BIN}/gh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/gh.argv"
case " $* " in
    *' -R '*) : ;;
    *) echo 'gh: no repository resolved (use -R owner/repo)' >&2; exit 1 ;;
esac
cat "${FAKE_GH_JSON}"
SH
    # Nothing may reach the real wrapper: DEPLOY_GIT is the seam, and this proves it.
    cat >"${BIN}/git-as" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/git-as.argv"
echo 'git-as: this test must never reach the real checkout' >&2
exit 99
SH
    # DEPLOY_GIT_AS: the library's own app-user reads; the sandbox is root's, so the user is not switched.
    cat >"${BIN}/git-as-sandbox" <<'SH'
#!/bin/sh
printf '%s\n' "$1" >> "${FAKE_LOG_DIR}/git-as-sandbox.users"
shift
exec git "$@"
SH
    # A git that never answers (STALL_ON, after STALL_SKIP matches) or fails (FAIL_ON) on one argv.
    cat >"${BIN}/git-stalls" <<'SH'
#!/bin/sh
case " $* " in
    *" ${STALL_ON:-@@} "*)
        n=$(cat "${FAKE_LOG_DIR}/stall.n" 2>/dev/null || echo 0)
        echo $((n + 1)) >"${FAKE_LOG_DIR}/stall.n"
        [ "$n" -lt "${STALL_SKIP:-0}" ] || exec sleep 600 >/dev/null 2>&1 ;;
    *" ${FAIL_ON:-@@} "*) echo 'fatal: fake failure' >&2; exit 128 ;;
esac
exec git "$@"
SH
    cat >"${BIN}/heavy-work" <<'SH'
#!/bin/sh
[ "$1" = '--status' ] && { echo 'free'; exit 0; }
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/heavy.argv"
printf '%s\n' "${HEAVY_WORK_MAX_WAIT:-unset}" >> "${FAKE_LOG_DIR}/heavy.maxwait"
[ -n "${FAKE_HEAVY_PREJOB:-}" ] && "${FAKE_HEAVY_PREJOB}"
[ ! -e "${FAKE_LOG_DIR}/heavy-dirties" ] || : >"${DEPLOY_ROOT}/half-written.txt"
if [ -e "${FAKE_LOG_DIR}/heavy-giveup" ]; then
    echo "heavy-work: waited ${HEAVY_WORK_MAX_WAIT}s for the lock, giving up on '$1'" >&2
    exit 75
fi
[ ! -e "${FAKE_LOG_DIR}/slot-at" ] || cp -- "${FAKE_LOG_DIR}/slot-at" "${FAKE_LOG_DIR}/now"
[ ! -e /proc/self/fd/8 ] || echo 'fd 8 open' >> "${FAKE_LOG_DIR}/lock-fd"
shift
[ "$1" = '--' ] && shift
exec "$@"
SH
    # FAKE_HEALTHCHECKED is which services docker checks at all; FAKE_HEALTHY_AFTER is
    # how many `ps` calls each answers `health: starting` before it turns healthy.
    cat >"${BIN}/compose" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/compose.argv"
if [ -n "${FAKE_COMPOSE_FAIL:-}" ]; then
    case "$*" in
        *"${FAKE_COMPOSE_FAIL}"*) printf 'compose: %s failed\n' "${FAKE_COMPOSE_FAIL}" >&2; exit 1 ;;
    esac
fi
health_of() {
    case " ${FAKE_HEALTHCHECKED} " in
        *" $1 "*) ;;
        *) return 0 ;;
    esac
    case " ${FAKE_UNHEALTHY} " in *" $1 "*) printf ' (unhealthy)'; return 0 ;; esac
    seen=$(( $(cat "${FAKE_LOG_DIR}/health.$1" 2>/dev/null || echo 0) + 1 ))
    printf '%s' "${seen}" > "${FAKE_LOG_DIR}/health.$1"
    if [ "${seen}" -gt "${FAKE_HEALTHY_AFTER}" ]; then printf ' (healthy)'; else printf ' (health: starting)'; fi
}
case "$*" in
    'ps -q '*) printf 'cid-%s\n' "${*##* }" ;;
    'ps '*) printf 'NAME STATUS\norbit-%s-1 Up 2 seconds%s\n' "${*##* }" "$(health_of "${*##* }")" ;;
    *ps*) printf 'NAME STATUS\norbit-app-1 Up 2 hours\n' ;;
esac
exit 0
SH
    # compose.sh's argv reaches this; what follows its fixed prefix goes to the compose fake.
    cat >"${BIN}/docker" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/docker.argv"
case "$1" in
    inspect) printf 'exit 1: horizon:status said inactive\n' ;;
    pull) [ -z "${FAKE_PULL_FAIL:-}" ] || { printf 'Error response from daemon: registry down\n' >&2; exit 1; }
        [ -z "${FAKE_PULL_HANG:-}" ] || exec sleep 3; exit 0 ;;
    image) case "$5" in nodigest*) ;; *) printf '%s@sha256:digest-of-%s\n' "${5%%[:@]*}" "$5" ;; esac; exit 0 ;;
    compose) shift ;;
    *) exit 0 ;;
esac
dir=''
while :; do
    case "$1" in
        --project-directory) dir=$2; shift 2 ;;
        -p|-f|--env-file) shift 2 ;;
        *) break ;;
    esac
done
case " $* " in
    *' config '*) printf '{"name":"orbit","services":{"app":{"image":"orbit/app:latest","build":{"context":"%s","dockerfile":"docker/app/Dockerfile"},"volumes":[{"type":"bind","source":"%s","target":"/var/www/html"}]}}}\n' "${dir}" "${dir}"; exit 0 ;;
esac
exec "$(dirname -- "$0")/compose" "$@"
SH
    cat >"${BIN}/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/curl.argv"
case " $* " in
    *'Host: '*) printf '%s' "${FAKE_CURL_CODE:-200}" ;;
    *) printf '%s' "${FAKE_EDGE_CODE:-200}" ;;
esac
exit 0
SH
    cat >"${BIN}/chown" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/chown.argv"
exit 0
SH
    # The fixture tree is root-owned, so the count is faked. FAKE_ROOT_OWNED_FROM is
    # which call starts reporting, so the mid-deploy repair can be told from the
    # before-anything proof; the -exec arm is what turns the reporting off.
    cat >"${BIN}/find" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/find.argv"
case " $* " in
    *' -exec '*) : >"${FAKE_LOG_DIR}/repaired"; exit 0 ;;
esac
calls=$(( $(cat "${FAKE_LOG_DIR}/find.calls" 2>/dev/null || echo 0) + 1 ))
printf '%s' "${calls}" > "${FAKE_LOG_DIR}/find.calls"
[ -f "${FAKE_LOG_DIR}/repaired" ] && exit 0
[ "${calls}" -ge "${FAKE_ROOT_OWNED_FROM:-1}" ] || exit 0
i=1
while [ "$i" -le "${FAKE_ROOT_OWNED:-0}" ]; do
    printf 'root-owned-%s\n' "$i"
    i=$((i + 1))
done
exit 0
SH
    # The mirror's git runs under env -i, so it stalls on its fetch by name, not by variable.
    cat >"${BIN}/git-mirror-stalls" <<'SH'
#!/bin/sh
case " $* " in *' fetch '*) exec sleep 600 >/dev/null 2>&1 ;; esac
exec git "$@"
SH
    cat >"${BIN}/git-mirror-nodiff" <<'SH'
#!/bin/sh
case " $* " in *' diff --name-only '*) exit 128 ;; esac
exec git "$@"
SH
    # Signs for the fixture, and verifies by the mode file in the pinned GNUPGHOME.
    cat >"${BIN}/gpg" <<'SH'
#!/bin/sh
case " $* " in
    *' --verify '*)
        cat >/dev/null
        printf '%s\n' "${GNUPGHOME:-unset}" >>"${GNUPGHOME:-/nonexistent}/verify-calls"
        fpr=968479A1AFF927E37D1A566BB5690EEEBB952194
        case "$(cat "${GNUPGHOME:-/nonexistent}/fake-mode" 2>/dev/null)" in
            good)
                printf '[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG B5690EEEBB952194 GitHub <noreply@github.com>\n'
                printf '[GNUPG:] VALIDSIG %s 2026-10-02 1790000000 0 4 0 1 8 00 %s\n[GNUPG:] TRUST_UNDEFINED 0 pgp\n' "$fpr" "$fpr"
                exit 0 ;;
            wrong-key)
                fpr=0123456789ABCDEF0123456789ABCDEF01234567
                printf '[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG 0123456789ABCDEF Someone <someone@example.invalid>\n'
                printf '[GNUPG:] VALIDSIG %s 2026-10-02 1790000000 0 4 0 1 8 00 %s\n[GNUPG:] TRUST_UNDEFINED 0 pgp\n' "$fpr" "$fpr"
                exit 0 ;;
        esac
        exit 2 ;;
esac
cat >/dev/null
printf -- '-----BEGIN PGP SIGNATURE-----\n\nZml4dHVyZQ==\n-----END PGP SIGNATURE-----\n'
printf '[GNUPG:] SIG_CREATED D 1 8 00 1790000000 968479A1AFF927E37D1A566BB5690EEEBB952194\n' >&2
SH
    cat >"${BIN}/clock" <<'SH'
#!/bin/sh
cat "${FAKE_LOG_DIR}/now"
SH
    chmod 0755 "${BIN}"/*
}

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
    printf 'name: orbit\n' >"${ROOT}/docker-compose.yml"
    # Like the real checkout: public/build is the build's OUTPUT and .gitignore holds
    # it, which is why the front-end pathspec needs no exclusion for it.
    printf '/public/build\n' >"${ROOT}/.gitignore"
    # A deployed checkout carries helpers of its own. These behave exactly like the
    # pair beside deploy.sh, so reaching one costs nothing but the recorded breach.
    cat >"${ROOT}/scripts/docs-only.sh" <<'SH'
#!/bin/sh
printf 'docs-only %s\n' "$*" >> "${FAKE_BREACH_LOG}"
printf 'fake classifier: rc=%s for %s\n' "${FAKE_CLASSIFY_RC}" "$1"
exit "${FAKE_CLASSIFY_RC}"
SH
    cat >"${ROOT}/scripts/verify.sh" <<'SH'
#!/bin/sh
printf 'verify %s\n' "$*" >> "${FAKE_BREACH_LOG}"
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/verify.argv"
printf 'ORBIT_DIR=%s\n' "${ORBIT_DIR:-unset}" >> "${FAKE_LOG_DIR}/verify.env"
case "$*" in
    *--before*) exit "${FAKE_BASELINE_RC:-0}" ;;
esac
exit "${FAKE_VERIFY_RC:-0}"
SH
    chmod 0755 "${ROOT}/scripts/docs-only.sh" "${ROOT}/scripts/verify.sh"
}

# deploy.sh runs from here and reads these, never the checkout's pair: root runs only
# fleet-deploy's export, and the checkout's helpers are the app user's to edit.
write_own_helpers() {
    cp "${DEPLOY_SH}" "${CASE}/scripts/deploy.sh"
    cp -r "$(dirname -- "${DEPLOY_SH}")/lib" "${CASE}/scripts/lib"
    mkdir -p "${CASE}/scripts/lib/deploy"
    cp "${LIB_UNDER_TEST}"/*.sh "${CASE}/scripts/lib/deploy/"
    chmod -R go-w "${CASE}/scripts"
    cat >"${CASE}/scripts/docs-only.sh" <<'SH'
#!/bin/sh
printf 'fake classifier: rc=%s for %s\n' "${FAKE_CLASSIFY_RC}" "$1"
exit "${FAKE_CLASSIFY_RC}"
SH
    cat >"${CASE}/scripts/verify.sh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR}/verify.argv"
printf 'ORBIT_DIR=%s\n' "${ORBIT_DIR:-unset}" >> "${FAKE_LOG_DIR}/verify.env"
case "$*" in
    *--before*) exit "${FAKE_BASELINE_RC:-0}" ;;
esac
exit "${FAKE_VERIFY_RC:-0}"
SH
    chmod 0755 "${CASE}/scripts/docs-only.sh" "${CASE}/scripts/verify.sh"
}

# <name> [moved...]: a checkout on L, origin/main on the merge M of the pull
# request head H. Each `moved` word adds one file to the release.
# Cases asking for the same `moved` words get the same tree, so it is built once
# and copied: 36 of the 51 ask for none. docs/DECISIONS.md, the-mutant-harness-is-a-gate-step
fixture() {
    local name=$1 key template
    shift
    key=${*:-plain}
    key=${key// /-}
    template="${DEPLOY_TEST_TEMPLATES:-${WORK}/.template}/${key}"
    if [ ! -d "${template}" ]; then
        rm -rf "${template:?}.part"
        build_fixture "${template}.part" "$@"
        mv "${template}.part" "${template}"
    fi

    CASE="${WORK}/${name}"
    ROOT="${CASE}/orbit"
    BIN="${CASE}/bin"
    LEDGER="${CASE}/ledger"
    LOGS="${CASE}/logs"
    cp -a "${template}/case" "${CASE}"
    rm -rf "${CASE:?}/scripts"
    mkdir "${CASE}/scripts"
    write_own_helpers
    . "${template}/shas"
    git_at config remote.origin.url "${CASE}/origin.git"
}

build_fixture() {
    local template=$1
    shift
    mkdir -p "${template}"
    CASE="${template}/case"
    ROOT="${CASE}/orbit"
    BIN="${CASE}/bin"
    LEDGER="${CASE}/ledger"
    LOGS="${CASE}/logs"
    mkdir -p "${ROOT}/scripts" "${ROOT}/app" "${ROOT}/docker/app" "${ROOT}/docker/web" "${ROOT}/deploy/nginx" \
        "${ROOT}/resources/js" "${ROOT}/public/icons" "${ROOT}/public/build" \
        "${CASE}/scripts" "${BIN}" "${LOGS}"
    : >"${LEDGER}"
    write_own_helpers
    write_fakes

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
        git_at -c gpg.program="${BIN}/gpg" -c user.signingkey=B5690EEEBB952194 "$@"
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

run_deploy() {
    printf '#!/bin/bash\nexec /bin/bash -- "${DEPLOY_UNDER_TEST:?}" "$@"\n' >"${BIN}/deploy-under-test" || return 1
    chmod 0755 "${BIN}/deploy-under-test" || return 1
    OUT="$(${RUN_CAP:-} env \
        FAKE_BIN="${BIN}" FAKE_BIN_ROOT="${WORK}" \
        DEPLOY_UNDER_TEST="${DEPLOY_COPY:-${CASE}/scripts/deploy.sh}" \
        FAKE_LOG_DIR="${CASE}" \
        FAKE_GH_JSON="${CASE}/gh.json" \
        FAKE_CLASSIFY_RC="${CLASSIFY_RC:-1}" \
        FAKE_COMPOSE_FAIL="${COMPOSE_FAIL:-}" \
        FAKE_PULL_FAIL="${PULL_FAIL:-}" \
        FAKE_PULL_HANG="${PULL_HANG:-}" \
        DEPLOY_PULL_TIMEOUT="${PULL_TIMEOUT:-300}" \
        FAKE_CURL_CODE="${CURL_CODE:-200}" \
        FAKE_EDGE_CODE="${EDGE_CODE:-200}" \
        FAKE_ROOT_OWNED="${ROOT_OWNED:-0}" \
        FAKE_ROOT_OWNED_FROM="${ROOT_OWNED_FROM:-1}" \
        FAKE_BASELINE_RC="${BASELINE_RC:-0}" \
        FAKE_VERIFY_RC="${VERIFY_RC:-0}" \
        FAKE_HEAVY_PREJOB="${HEAVY_PREJOB:-}" \
        FAKE_BREACH_LOG="${BREACH_LOG}" \
        FAKE_HEALTHCHECKED="${HEALTHCHECKED:-horizon}" \
        FAKE_HEALTHY_AFTER="${HEALTHY_AFTER:-0}" \
        FAKE_UNHEALTHY="${UNHEALTHY:-}" \
        DEPLOY_ROOT="${ROOT}" \
        DEPLOY_GIT="${CASE_GIT:-git -C ${ROOT}}" \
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
        "${FM_ENV[@]}" \
        /bin/bash "${SCRIPT_DIR}/test-bin/deploy-under-test" "$@" 2>&1)"
    RUN_RC=$?
    unset FLEET_REPO DEPLOY_COPY
    CLASSIFY_RC=''
    COMPOSE_FAIL=''
    PULL_FAIL=''
    PULL_HANG=''
    PULL_TIMEOUT=''
    CURL_CODE=''
    EDGE_CODE=''
    ROOT_OWNED=''
    ROOT_OWNED_FROM=''
    BASELINE_RC=''
    VERIFY_RC=''
    HEAVY_PREJOB=''
    HEALTHCHECKED=''
    HEALTHY_AFTER=''
    UNHEALTHY=''
    HEALTH_TIMEOUT=''
    HEALTH_INTERVAL=''
}

logged() {
    if [ -f "${CASE}/$1" ]; then cat "${CASE}/$1"; fi
}

log_file() { printf '%s\n' "${OUT}" | sed -n 's/^DONE .* log \(.*\)$/\1/p'; }

recorded() { cat "${CASE}/records/orbit.record" 2>/dev/null; }

CLASSIFY_RC=''
COMPOSE_FAIL=''
CURL_CODE=''
EDGE_CODE=''
ROOT_OWNED=''
ROOT_OWNED_FROM=''
BASELINE_RC=''
VERIFY_RC=''
HEAVY_PREJOB=''
HEALTHCHECKED=''
HEALTHY_AFTER=''
UNHEALTHY=''
HEALTH_TIMEOUT=''
HEALTH_INTERVAL=''
FM_ENV=()

# --- 0. only root runs it, and only from a copy root alone can write ----------
OUT="$(runuser -u nobody -- bash -s <"${BASH_SOURCE[0]}" 2>&1)"
RC=$?
if [ "${RC}" -eq 1 ] && [ "${OUT}" = 'deploy-test: REFUSED: run as root; the deploy library refuses any copy root does not own alone.' ]; then
    pass 'a run as anyone but root refuses in one line'
else
    fail "a run as anyone but root refuses in one line — it exited ${RC} with:"$'\n'"${OUT}"
fi

# The old habit, `cd /var/www/orbit && scripts/deploy.sh`: a copy inside the checkout it deploys.
fixture inside-root
cp "${CASE}/scripts/deploy.sh" "${ROOT}/scripts/deploy.sh"
cp -r "${CASE}/scripts/lib" "${ROOT}/scripts/lib"
DEPLOY_COPY="${ROOT}/scripts/deploy.sh"
run_deploy "${PR_NUMBER}"
contains "the checkout's own copy refuses and names fleet-deploy" "${OUT}" \
    "is at or inside ROOT ${ROOT}, so root does not run it. Deploy with: fleet-deploy <app> <PR#>"
equals 'and it asks gh nothing' "$(logged gh.argv)" ''

fixture app-owned
/usr/bin/chown -R nobody "${CASE}/scripts"
run_deploy "${PR_NUMBER}"
contains 'a copy the app user owns refuses before anything runs' "${OUT}" \
    "is not owned by root, so root does not run it. Deploy with: fleet-deploy <app> <PR#>"
equals 'and it asks gh nothing' "$(logged gh.argv)" ''

fixture no-repo
FLEET_REPO=''
run_deploy "${PR_NUMBER}"
contains 'no FLEET_DEPLOY_REPO is refused, never read off the checkout' "${OUT}" \
    "REFUSED: FLEET_DEPLOY_REPO is unset: root names the repository, never the checkout's origin. Deploy with: fleet-deploy <app> <PR#>"
equals 'and it asks gh nothing' "$(logged gh.argv)" ''

fixture export-elsewhere
printf '%s\n' "${LIVE_SHA}" >"${CASE}/export-sha"
run_deploy "${PR_NUMBER}"
contains 'compose files exported at another commit are refused' "${OUT}" \
    "the compose files were exported at ${LIVE_SHA}, not the merge ${MERGE_SHA} this deploy lands."
equals 'and docker is asked nothing' "$(logged docker.argv)" ''

# --- 0. no lib beside deploy.sh refuses, whatever DEPLOY_LIB the caller set ----
fixture no-lib
rm -r "${CASE}/scripts/lib/deploy"
DEPLOY_LIB="${DEPLOY_LIB}" run_deploy "${PR_NUMBER}"
contains 'a deploy.sh with no lib beside it refuses and names fleet-deploy' "${OUT}" \
    'REFUSED: run this only as fleet-deploy orbit <PR#>, which lays the deploy lib beside it'
equals 'and a caller'"'"'s DEPLOY_LIB reaches no fake' "$(logged gh.argv)" ''

# --- 1. the arguments ---------------------------------------------------------
fixture usage
run_deploy
contains 'no pull request number is a usage error' "${OUT}" 'usage: fleet-deploy orbit <PR#>'
run_deploy 90x
contains 'a pull request number that is not digits is a usage error' "${OUT}" 'usage: fleet-deploy orbit <PR#>'
run_deploy 90 91
contains 'two pull request numbers deploy neither' "${OUT}" 'usage: fleet-deploy orbit <PR#>'
equals 'a usage error reaches no fake' "$(logged gh.argv)" ''

# --- 2. gh says the pull request is not merged --------------------------------
fixture not-merged
sed -i 's/"MERGED"/"OPEN"/' "${CASE}/gh.json"
run_deploy "${PR_NUMBER}"
contains 'an unmerged PR is refused' "${OUT}" \
    "REFUSED: PR #90 is OPEN, not MERGED. Only a merged pull request deploys."

fixture main-moved
git_at checkout -q -b later "${MERGE_SHA}"
git_at commit -q --allow-empty -m later
git_at push -q origin later:main
git_at checkout -q main
run_deploy "${PR_NUMBER}"
contains 'a merge behind the tip is refused' "${OUT}" \
    'REFUSED: main moved since the merge: re-gate.'

# An ordinary merge commit has a tree of its own, and that tree is what deploys, so
# it is the commit the ledger must hold; the branch head's greens say nothing about it.
fixture trees-differ-ungated trees-differ
run_deploy "${PR_NUMBER}"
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

fixture trees-differ-gated trees-differ
printf '%s ci 2026-09-19T07:00:00Z 0 -\n%s e2e 2026-09-19T07:30:00Z 0 -\n' \
    "${MERGE_SHA}" "${MERGE_SHA}" >"${LEDGER}"
run_deploy "${PR_NUMBER}"
contains 'a gated merge commit deploys' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
contains 'and the ledger read is the merge commit, not the branch head' "${OUT}" \
    "GATED ${MERGE_SHA:0:7} ci and e2e both green"
contains 'and DONE says the merge was the commit that was gated' "${OUT}" \
    "gated ledger merge ${MERGE_SHA:0:7}"
absent 'and a gated merge is never sent to the recipe' "${OUT}" 'worktree add'

# --- 3. the ledger ------------------------------------------------------------
fixture no-ledger
rm -f "${LEDGER}"
run_deploy "${PR_NUMBER}"
contains 'a missing ledger is refused' "${OUT}" 'REFUSED: no gate ledger at'

fixture head-absent
: >"${LEDGER}"
run_deploy "${PR_NUMBER}"
contains 'a head absent from the ledger is refused' "${OUT}" 'the ledger holds no green ci for'
contains 'and the refusal is preceded by the worktree recipe' "${OUT}" \
    'worktree add /srv/worker-scratch/orbit-gate-pr90/repo'
contains 'which gates outside the served checkout, and says why' "${OUT}" \
    'never in this checkout — it is bind-mounted into the running containers'
contains 'and names both gates' "${OUT}" 'bash scripts/check.sh overlay'
contains 'including the browser one' "${OUT}" 'bash scripts/e2e.sh'
equals 'an ungated head builds nothing' "$(logged heavy.argv)" ''

fixture ci-only
printf '%s ci 2026-09-19T06:00:00Z 0 -\n' "${HEAD_SHA}" >"${LEDGER}"
run_deploy "${PR_NUMBER}"
contains 'ci without e2e is refused' "${OUT}" 'the ledger holds no green e2e for'

fixture by-hand
: >"${LEDGER}"
run_deploy "${PR_NUMBER}" --gated-by-hand
contains '--gated-by-hand says so out loud' "${OUT}" \
    "GATED BY HAND: #90 deploys on a human's word over the verdict above — transition and rescue only."
contains 'and prints the verdict it overrides' "${OUT}" "GATE NOT GREEN head ${HEAD_SHA:0:7}: ci absent, e2e absent"
contains 'and DONE records that verdict' "${OUT}" "gated by hand over [NOT GREEN head ${HEAD_SHA:0:7}: ci absent, e2e absent, e2e github: off (no config)]"
absent 'and the recipe is not printed at it' "${OUT}" 'worktree add'

# --- 4. a dirty checkout ------------------------------------------------------
fixture dirty-tree
printf 'uncommitted\n' >>"${ROOT}/app/base.txt"
run_deploy "${PR_NUMBER}"
contains 'a dirty checkout is refused' "${OUT}" \
    'REFUSED: the checkout is dirty; a deploy never fast-forwards over uncommitted work.'
equals 'heavy-work argv after the dirty refusal' "$(logged heavy.argv)" ''

fixture dirty-docs-only
CLASSIFY_RC=0
printf 'uncommitted\n' >>"${ROOT}/app/base.txt"
run_deploy "${PR_NUMBER}"
contains 'a dirty docs-only merge is refused before it lands' "${OUT}" \
    'REFUSED: the checkout is dirty; a deploy never fast-forwards over uncommitted work.'
absent 'and a docs-only landing never fast-forwards over the dirt' "${OUT}" 'LANDED docs-only'
equals 'and the checkout is where it was' "$(git_at rev-parse HEAD)" "${LIVE_SHA}"

# --- 5. the classifier decides ------------------------------------------------
fixture docs-only
CLASSIFY_RC=0
run_deploy "${PR_NUMBER}"
contains 'a docs-only merge lands' "${OUT}" "LANDED docs-only ${MERGE_SHA:0:7}"
contains 'the landing proves the site at both ends' "${OUT}" 'up 200 edge 200 root-owned 0'
contains 'the landing stops with DONE' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
contains "and the landing writes root's record row with the full merge sha" "$(recorded)" "DONE ${MERGE_SHA} "
equals 'a landing runs no heavy-work job' "$(logged heavy.argv)" ''
equals 'a landing runs no baseline and no verification' "$(logged verify.argv)" ''
equals 'a landing asks docker for nothing but the stack it left alone' "$(logged compose.argv)" 'ps'
equals 'a landing moves the checkout' "$(git_at rev-parse HEAD)" "${MERGE_SHA}"

fixture docs-only-dead-site
CLASSIFY_RC=0
CURL_CODE=502
run_deploy "${PR_NUMBER}"
contains 'a landing onto a site that stopped answering is a failure' "${OUT}" 'LANDING FAILED: /up answered 502'
absent 'and it never says DONE' "${OUT}" 'DONE #90'

fixture docs-only-root-owned
CLASSIFY_RC=0
ROOT_OWNED=1
run_deploy "${PR_NUMBER}"
contains 'a landing onto a root-owned tree is not a clean landing' "${OUT}" 'NOT LANDED CLEANLY: 1 path(s)'
absent 'and the repair is the reader"s, not a blanket chown' "$(logged chown.argv)" '-R'

# fleet-deploy exports scripts/ outside the checkout; the real classifier must still read it.
REAL_CLASSIFIER="$(dirname -- "${DEPLOY_SH}")/docs-only.sh"
fixture real-classifier-docs docs
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
run_deploy "${PR_NUMBER}"
contains 'the real classifier run from the export lands a docs-only merge' "${OUT}" "LANDED docs-only ${MERGE_SHA:0:7}"
contains 'and it read the checkout, not the export' "$(cat "$(log_file)")" 'DOCS-ONLY: 1 file(s)'

fixture real-classifier-code
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
run_deploy "${PR_NUMBER}"
contains 'the real classifier run from the export sends a code merge down the full path' "${OUT}" 'CLASSIFIED code: the full deploy path'
contains 'and names the code it found' "$(cat "$(log_file)")" 'CODE: app/feature.txt'

fixture real-classifier-seam
OUT="$(cd "${ROOT}" && DOCS_ONLY_GIT="git -C ${CASE}/origin.git" "${REAL_CLASSIFIER}" "${MERGE_SHA}" 2>&1)"
equals 'a seam naming another tree than the caller stands in exits' "$?" 3
contains 'and the classifier refuses it' "${OUT}" "DOCS_ONLY_GIT points at ${CASE}/origin.git but this script runs in ${ROOT}."

fixture nothing-to-land
CLASSIFY_RC=2
run_deploy "${PR_NUMBER}"
contains 'rc 2 says nothing to land' "${OUT}" 'STOP: NOTHING TO LAND — the merge changes nothing here.'

fixture classifier-refused
CLASSIFY_RC=3
run_deploy "${PR_NUMBER}"
contains 'rc 3 stops the deploy' "${OUT}" 'STOP: the classifier refused.'

fixture classifier-misused
CLASSIFY_RC=64
run_deploy "${PR_NUMBER}"
contains 'rc 64 stops the deploy' "${OUT}" 'STOP: the classifier was called wrong; nothing was classified.'

fixture classifier-broke
CLASSIFY_RC=9
run_deploy "${PR_NUMBER}"
contains 'any other rc is git failing, never a landing' "${OUT}" 'STOP: git itself failed (rc=9)'

# --- 6. the ordinary deploy ---------------------------------------------------
fixture deploy
run_deploy "${PR_NUMBER}"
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

# --- 7. each moved file turns its own step on --------------------------------
fixture moved-composer composer
run_deploy "${PR_NUMBER}"
contains 'composer.lock moving runs composer' "${OUT}" 'conditional steps ran: 3'
contains 'and the install is the runbook line' "$(logged compose.argv)" \
    'exec -T app composer install --no-dev --optimize-autoloader --no-interaction'
contains 'and the permission repair follows it' "$(logged compose.argv)" 'exec -T app chmod -R go-w vendor'
equals 'composer runs before migrate when the lockfile moved' \
    "$(logged compose.argv | grep -E 'composer install|artisan migrate' | tr '\n' '|')" \
    'exec -T app composer install --no-dev --optimize-autoloader --no-interaction|exec -T app php artisan migrate --force|'

for moved in docker compose webimage; do
    fixture "moved-${moved}" "${moved}"
    run_deploy "${PR_NUMBER}"
    contains "${moved} moving recreates rather than restarts" "${OUT}" 'conditional steps ran: 4.5'
    contains 'and every built image is rebuilt' "$(logged compose.argv)" 'build --pull=false app horizon scheduler web'
    contains 'and the three containers on that image are recreated' "$(logged compose.argv)" 'up -d app horizon scheduler'
    contains 'and web after them' "$(logged compose.argv)" 'up -d --force-recreate web'
done

fixture moved-docker-order docker
run_deploy "${PR_NUMBER}"
contains 'docker/app moving rebuilds the image' "${OUT}" 'conditional steps ran: 4.5'
contains 'and the three containers on that image are recreated, never restarted alone' \
    "$(logged compose.argv)" 'up -d app horizon scheduler'
contains 'and web is recreated after them, because nginx resolves app once at start' \
    "$(logged compose.argv)" 'up -d --force-recreate web'
equals 'the images are built before anything is recreated' \
    "$(logged compose.argv | grep -E '^(build|up -d)' | tr '\n' '|')" \
    'build --pull=false app horizon scheduler web|up -d app horizon scheduler|up -d --force-recreate web|'

for moved in frontend npm vite publicasset pkgjson npmrc; do
    fixture "moved-${moved}" "${moved}"
    run_deploy "${PR_NUMBER}"
    contains "${moved} moving builds the assets" "${OUT}" 'conditional steps ran: 5 7'
    contains 'and the build is the profile-gated task' "$(logged compose.argv)" '--profile build run --rm assets'
    equals 'and build:retain follows the build and precedes the restart' \
        "$(logged compose.argv | grep -E 'assets$|build:retain|^restart' | tr '\n' '|')" \
        '--profile build run --rm assets|exec -T app php artisan build:retain|restart app horizon scheduler web|'
    contains 'so the verification expects the bundle to have moved' "${OUT}" 'VERIFY full'
    absent 'and never passes --backend-only' "$(logged verify.argv)" '--backend-only'
done

fixture moved-publicbuild publicbuild
run_deploy "${PR_NUMBER}"
contains 'a write under the ignored public/build is not a change at all' "${OUT}" 'conditional steps ran: none'
absent 'no asset build' "$(logged compose.argv)" 'assets'
absent 'and no retain, which would snapshot the build already on disk' "$(logged compose.argv)" 'build:retain'
contains 'so an unchanged bundle is what the verification expects' "${OUT}" 'VERIFY --backend-only'

fixture moved-nothing
run_deploy "${PR_NUMBER}"
contains 'nothing moved, so no conditional step ran' "${OUT}" 'conditional steps ran: none'
absent 'no composer install' "$(logged compose.argv)" 'composer install'
absent 'no image build' "$(logged compose.argv)" 'build --pull=false app'
absent 'and nothing is said about the host vhost' "${OUT}" 'HOST VHOST NEEDED'
absent 'which DONE does not carry either' "${OUT}" 'vhost-needed'
contains 'the restart still happens, because the code moved' "$(logged compose.argv)" \
    'restart app horizon scheduler web'
equals 'a deploy that builds no image pulls no base' "$(logged docker.argv | grep '^pull ')" ''
contains 'and says why' "${OUT}" 'BASES not pulled: STEP 4.5 builds no image in this deploy'

# --- the bases a rebuild uses are pulled before STEP 1, logged, and never needed after it ---
pulls() { logged docker.argv | grep '^pull '; }
fixture base-pull docker
run_deploy "${PR_NUMBER}"
equals 'a rebuild pulls every base its Dockerfiles name' "$(pulls)" $'pull nginx\npull php'
equals 'and pulls them before STEP 1 moves the tree' \
    "$(printf '%s\n' "${OUT}" | grep -E '^(BASE|STEP 1 rollback) ' | cut -d' ' -f1-2 | tr '\n' '|')" 'BASE nginx|BASE php|STEP 1|'
contains 'each base digest is logged on its BASE line' "${OUT}" 'BASE php php@sha256:digest-of-php'

fixture base-pull-fails docker
PULL_FAIL=1
run_deploy "${PR_NUMBER}"
contains 'a failed base pull is refused' "${OUT}" 'REFUSED: pulling the base nginx failed, so nothing moved'
equals 'a failed base pull exits as a refusal' "${RUN_RC}" 1
equals 'a failed base pull: the checkout did not move' "$(git_at rev-parse HEAD)" "${LIVE_SHA}"
equals 'a failed base pull: STEP 1 never ran' "$(logged heavy.argv)" ''

fixture base-arg docker
printf 'ARG BASE\nFROM $BASE\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
run_deploy "${PR_NUMBER}"
contains 'a base named by a build argument is refused' "${OUT}" 'REFUSED: the base $BASE names a build argument'
equals 'a base named by a build argument: STEP 1 never ran' "$(logged heavy.argv)" ''

fixture base-no-digest docker
printf 'FROM nodigest:1\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
run_deploy "${PR_NUMBER}"
contains 'a pulled base with no digest is refused' "${OUT}" 'REFUSED: the base nodigest:1 was pulled but docker names no digest'

fixture base-stages docker
printf 'FROM --platform=linux/amd64 php:1 AS build\nFROM build\nFROM scratch\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
run_deploy "${PR_NUMBER}"
equals 'a build stage, scratch and a --platform flag are not pulled as bases' "$(pulls)" $'pull nginx\npull php:1'

fixture base-refs docker
# shellcheck disable=SC1003  # the backslash ending a fixture line is the continuation under test
printf '%s\n' 'FROM php:1 AS build' 'FROM php:1' 'COPY --from=composer:2 /a /b' 'COPY --from=build /c /d' 'COPY --from=0 /e /f' \
    'RUN --mount=type=cache,target=/x --mount=type=bind,from=node:22,source=/s,target=/t true' \
    'RUN --mount=type=bind,from=build,target=/u --mount=from=1,target=/v true' \
    'RUN --mount=type=cache,target=/y \  ' '# a comment inside the instruction' '' \
    '    --mount=type=bind,from=example/mounted:1,target=/w true' \
    'COPY \' '    --from=example/copied:1 /g /h' >"${CASE}/buildcheck/docker/app/Dockerfile"
run_deploy "${PR_NUMBER}"
equals 'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not' "$(pulls)" \
    $'pull composer:2\npull example/copied:1\npull example/mounted:1\npull nginx\npull node:22\npull php:1'

fixture base-none docker
printf 'FROM scratch\n' >"${CASE}/buildcheck/docker/app/Dockerfile"
run_deploy "${PR_NUMBER}"
contains 'a Dockerfile naming no base is refused' "${OUT}" 'buildcheck/docker/app/Dockerfile names no base, so nothing moved'
equals 'a Dockerfile naming no base: STEP 1 never ran' "$(logged heavy.argv)" ''

fixture base-pull-hangs docker
PULL_TIMEOUT=1
PULL_HANG=1
run_deploy "${PR_NUMBER}"
contains 'a hung base pull is refused' "${OUT}" 'REFUSED: pulling the base'
equals 'a hung base pull: STEP 1 never ran' "$(logged heavy.argv)" ''

fixture base-no-export docker
rm -rf "${CASE}/buildcheck/docker"
run_deploy "${PR_NUMBER}"
contains 'an export with no Dockerfile is refused' "${OUT}" 'holds no docker/*/Dockerfile, so no base could be named'

fixture base-diff-fails docker
CASE_GIT="git-stalls -C ${ROOT}" FAIL_ON='diff --name-only' run_deploy "${PR_NUMBER}"
contains 'an unreadable image diff is refused' "${OUT}" 'so no base was pulled and nothing moved'
equals 'an unreadable image diff pulls nothing' "$(pulls)" ''

fixture base-by-hand docker
: >"${LEDGER}"
run_deploy "${PR_NUMBER}" --gated-by-hand
equals 'a --gated-by-hand rescue pulls no base' "$(pulls)" ''
contains 'and rebuilds on the bases the box has' "$(logged compose.argv)" 'build --pull=false app horizon scheduler web'
RUNBOOK="${DEPLOY_MD:-${SCRIPT_DIR}/../.claude/commands/deploy.md}"
contains 'the runbook rollback rebuilds without pulling' "$(sed -n '/^## Rollback/,$p' "${RUNBOOK}")" 'build --pull=false'

RB_A="${WORK}/rollback-fence-a.sh"
RB_B="${WORK}/rollback-fence-b.sh"
RB_SRC="${WORK}/rollback-src"
RB_FILE="${RB_SRC}/orbit-rollback-summary.sh"
rb_fence() {
    awk -v want="$1" '/^```bash$/ { inb = 1; buf = ""; next }
        /^```$/ && inb { inb = 0; if (index(buf, want)) { n++; out = buf }; next }
        inb { buf = buf $0 "\n" }
        END { if (n != 1) exit 1; printf "%s", out }' "${RUNBOOK}"
}
if ! rb_fence 'summary.sh >/var/lib/fleet/deploy-src/orbit-rollback-summary.sh' >"${RB_A}"; then
    fail 'the rollback record copy is not exactly one bash block in deploy.md'
elif ! rb_fence 'deploy_record_rollback' >"${RB_B}"; then
    fail 'the rollback record run is not exactly one bash block in deploy.md'
else
    RB_TEXT=$(cat -- "${RB_A}" "${RB_B}")
    absent 'the rollback record takes no random directory' "${RB_TEXT}" 'mktemp'
    equals 'every path it names under deploy-src is a fixed literal' \
        "$(grep -ohE "/var/lib/fleet/deploy-src[^ '\";)|]*" "${RB_A}" "${RB_B}" | sort -u | tr '\n' ' ')" \
        '/var/lib/fleet/deploy-src /var/lib/fleet/deploy-src/orbit-rollback-summary.sh '
    absent 'the block that writes the copy never runs it' "$(cat -- "${RB_A}")" 'deploy_record_rollback'
    contains 'the other sources it by that path in a child shell' "$(cat -- "${RB_B}")" \
        "bash -c '. /var/lib/fleet/deploy-src/orbit-rollback-summary.sh && deploy_record_rollback"
    absent 'and never through a positional parameter' "${RB_TEXT}" '$1'
    # summary.sh's root-only check judges BASH_SOURCE[last]; sourced from a saved block, that is the block's file.
    printf '%s\n' '[ "${BASH_SOURCE[-1]}" = "${BASH_SOURCE[0]}" ] || { echo "REFUSED: judged ${BASH_SOURCE[-1]}"; return 1; }' \
        'deploy_record_rollback() { echo "RECORDED $1 $2 ${ROOT} $(stat -c %a -- "${BASH_SOURCE[0]}")"; }' \
        >"${WORK}/rollback-summary-stub.sh"
    RB_UID=$(id -u)
    sed -E -i -e "s#git -C / --git-dir=[^ ]+ show [^ ]+#cat -- ${WORK}/rollback-summary-stub.sh#" \
        -e "s#(\\) in .?)0([\\ ])#\\1${RB_UID}\\2#" \
        -e "s#/var/lib/fleet/deploy-src#${RB_SRC}#g" "${RB_A}"
    sed -E -i -e 's#git-as orbit -C /var/www/orbit rev-parse --verify HEAD#printf %s rollbacktarget-sha#' \
        -e "s#(= .)0( 600.)#\\1${RB_UID}\\2#" \
        -e "s#/var/lib/fleet/deploy-src#${RB_SRC}#g" "${RB_B}"
    if grep -qE '/var/lib/fleet|git-as |git -C ' "${RB_A}" "${RB_B}" \
        || ! grep -qF "in ${RB_UID}\\ d" "${RB_A}" || ! grep -qF "= '${RB_UID} 600'" "${RB_B}"; then
        fail 'the rollback record stand-in still names the real folder, git or root, so it was not run'
    else
        mkdir -m 755 -- "${RB_SRC}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1 && bash -- "${RB_B}" 2>&1)
        contains 'the rollback record runs from a 600 copy at its fixed path' "${RB_OUT}" \
            'RECORDED rollbacktarget-sha runbook /var/www/orbit 600'
        equals 'and removes it on the way out' "$(ls -A -- "${RB_SRC}")" ''
        printf 'deploy_record_rollback() { echo PLANTED; }\n' >"${RB_FILE}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1)
        contains 'a copy already there is refused' "${RB_OUT}" \
            'REFUSED: orbit-rollback-summary.sh is already there; read it, remove it, start again'
        equals 'and it is left for a person to read' "$(cat -- "${RB_FILE}")" 'deploy_record_rollback() { echo PLANTED; }'
        rm -f -- "${RB_FILE}"
        ln -s -- "${RB_SRC}/nowhere" "${RB_FILE}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1)
        contains 'a dangling symlink there is refused' "${RB_OUT}" \
            'REFUSED: orbit-rollback-summary.sh is already there; read it, remove it, start again'
        equals 'and it is left, with nothing written through it' "$(ls -A -- "${RB_SRC}")" 'orbit-rollback-summary.sh'
        rm -f -- "${RB_FILE}"
        grep -v '^  umask 077$' "${RB_A}" >"${WORK}/rollback-fence-a-umask.sh"
        RB_OUT=$(umask 022 && bash -- "${WORK}/rollback-fence-a-umask.sh" 2>&1 && bash -- "${RB_B}" 2>&1)
        contains 'a copy that is not root 600 is refused' "${RB_OUT}" 'REFUSED: orbit-rollback-summary.sh is not root 600'
        absent 'and it is not sourced' "${RB_OUT}" 'RECORDED'
        equals 'and it is removed' "$(ls -A -- "${RB_SRC}")" ''
        chmod 775 -- "${RB_SRC}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1)
        contains 'a deploy-src others can write to is refused' "${RB_OUT}" \
            "REFUSED: ${RB_SRC} is not writable by root alone"
        equals 'and nothing is written there' "$(ls -A -- "${RB_SRC}")" ''
    fi
fi

fixture moved-nginx nginx
run_deploy "${PR_NUMBER}"
contains 'deploy/nginx moving says the host vhost is still a hand step' "${OUT}" \
    'HOST VHOST NEEDED, NOT RUN (deploy/nginx moved: deploy/nginx/flights-ghiecode.conf)'
contains 'and names the two commands a person runs' "${OUT}" 'nginx -t, then systemctl reload nginx'
contains 'and DONE carries it, because one line mid-run is missable' "${OUT}" \
    'root-owned 0 verify backend-only vhost-needed'
absent 'and the script never touches the host file itself' "$(logged compose.argv)" 'nginx'

# --- 8. the root-owned count --------------------------------------------------
fixture root-owned-before
ROOT_OWNED=1
run_deploy "${PR_NUMBER}"
contains 'a root-owned path before anything is built stops the job' "${OUT}" 'STEPS 1-10 FAILED'
absent 'and nothing is built on it' "$(logged compose.argv)" 'migrate'

fixture root-owned-during
ROOT_OWNED=2
ROOT_OWNED_FROM=2
run_deploy "${PR_NUMBER}"
contains 'root-owned paths that appear during the deploy are repaired narrowly' "$(logged find.argv)" \
    "-P ${ROOT} -user root -not -path ${ROOT}/.claude/* -exec chown -h orbit:orbit {} +"
absent 'never with a blanket chown over the tree' "$(logged chown.argv)" "-R orbit:orbit ${ROOT}"
contains 'and the deploy finishes once the count is 0' "${OUT}" 'root-owned 0 verify'

# --- 8b. a run that died after the fast-forward -------------------------------
fixture half-finished
git_at merge -q --ff-only "${MERGE_SHA}"
CLASSIFY_RC=2
run_deploy "${PR_NUMBER}"
contains 'a checkout already on the merge with no finished deploy is refused, not called nothing to land' \
    "${OUT}" "REFUSED: ${MERGE_SHORT} is on disk and no log in"
contains 'and it says what is live and what may not be' "${OUT}" 'the containers may still be booted on the previous release'
contains 'and which records say what ran' "${OUT}" "'@@STEP n RAN' lines are what did run"
contains 'and the steps left, in order' "${OUT}" 'horizon:terminate IN the horizon container'
contains 'and the rollback' "${OUT}" 'roll back with the block in .claude/commands/deploy.md'
equals 'and it builds nothing' "$(logged heavy.argv)" ''
absent 'and it never says DONE' "${OUT}" 'DONE #90'

fixture already-deployed
git_at merge -q --ff-only "${MERGE_SHA}"
printf 'DONE #90 live %s was 1234567 gated ledger root-owned 0 verify full log x\n' \
    "${MERGE_SHA}" >"${LOGS}/20261004T000000Z-pr90.log"
CLASSIFY_RC=2
run_deploy "${PR_NUMBER}"
contains 'a full merge sha an earlier log says DONE for is nothing to land' "${OUT}" 'is already deployed'
absent 'and that is not a refusal' "${OUT}" 'REFUSED'
equals 'and it builds nothing' "$(logged heavy.argv)" ''

fixture already-deployed-short
git_at merge -q --ff-only "${MERGE_SHA}"
printf 'DONE #90 live %s was 1234567 gated ledger root-owned 0 verify full log x\n' \
    "$(git_at rev-parse --short HEAD)" >"${LOGS}/20260918T000000Z-pr90.log"
CLASSIFY_RC=2
run_deploy "${PR_NUMBER}"
contains 'a sha an earlier log says DONE for is nothing to land' "${OUT}" 'is already deployed'
absent 'and a short-sha log from before 2026-10-03 is not a refusal' "${OUT}" 'REFUSED'

fixture head-absent-from-checkout
sed -i 's/"headRefOid":"[0-9a-f]*"/"headRefOid":"0123456789abcdef0123456789abcdef01234567"/' "${CASE}/gh.json"
run_deploy "${PR_NUMBER}"
contains 'a head this checkout never had is named, not blamed on the tree' "${OUT}" \
    "REFUSED: PR #90's head 0123456 is not a commit in this checkout"
contains 'and it names the shape that causes it' "${OUT}" 'a squash or a rebase merge'
absent 'and it is not quietly gated as a merge commit instead' "${OUT}" \
    'so the merge commit itself is what must be gated'

# --- 9. a phase that fails ----------------------------------------------------
fixture failing-baseline
BASELINE_RC=1
run_deploy "${PR_NUMBER}"
contains 'a baseline that cannot be taken stops the deploy' "${OUT}" 'STEP 0 FAILED rc=1'
equals 'and nothing is built' "$(logged heavy.argv)" ''
absent 'and it never says DONE' "${OUT}" 'DONE #90'

fixture failing-step composer
COMPOSE_FAIL=composer
run_deploy "${PR_NUMBER}"
contains 'a failing step says which rc' "${OUT}" 'STEPS 1-10 FAILED rc=1'
contains 'a failing step prints the tail of its log' "${OUT}" 'the last 20 lines of'
absent 'a failing deploy never says DONE' "${OUT}" 'DONE #90'

fixture failing-verify
VERIFY_RC=1
run_deploy "${PR_NUMBER}"
contains 'a red verification is a failed deploy' "${OUT}" 'VERIFY FAILED rc=1'
contains 'and it names the rollback' "${OUT}" 'Roll back to'
absent 'and it never says DONE' "${OUT}" 'DONE #90'

# --- 10. the job lands the merge that was gated, never what main became -------
fixture checkout-ahead
git_at merge -q --ff-only "${MERGE_SHA}"
git_at commit -q --allow-empty -m 'committed on the box'
run_deploy "${PR_NUMBER}"
contains 'a checkout ahead of the gated merge fails the job' "${OUT}" 'STEPS 1-10 FAILED'
contains 'and says HEAD is not the resolved merge' "${OUT}" 'is not the resolved merge'
absent 'and never reaches DONE' "${OUT}" 'DONE #90'

fixture main-moves-late
git_at checkout -q -b later "${MERGE_SHA}"
printf 'late\n' >"${ROOT}/app/late.txt"
git_at add -A
git_at commit -q -m late
LATE_SHA="$(git_at rev-parse HEAD)"
git_at checkout -q main
git_at push -q origin later:refs/heads/later
git_at branch -q -D later
printf '#!/bin/sh\ngit -C "%s" update-ref refs/heads/main %s\n' \
    "${CASE}/origin.git" "${LATE_SHA}" >"${CASE}/prejob.sh"
chmod 0755 "${CASE}/prejob.sh"
HEAVY_PREJOB="${CASE}/prejob.sh"
run_deploy "${PR_NUMBER}"
contains 'main moving under the lock changes nothing' "${OUT}" "DONE #90 live ${MERGE_SHA} was"
equals 'the job lands the resolved merge' "$(git_at rev-parse HEAD)" "${MERGE_SHA}"
absent 'the commit that arrived late never reaches the disk' "$(ls "${ROOT}/app")" 'late.txt'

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

# --- 11b. the browser gate refuses on the box, and records nothing for it -----
fixture e2e-preflight
cat >"${BIN}/docker" <<'SH'
#!/bin/sh
[ "$1" = 'info' ] && { echo 'fake docker: no daemon' >&2; exit 1; }
exit 0
SH
chmod 0755 "${BIN}/docker"
E2E_LEDGER="${CASE}/e2e-ledger"
# The browser gate judges the tree it sits in, so it runs from a copy whose owner each run sets.
E2E_TREE="${CASE}/e2e-tree"
mkdir -p "${E2E_TREE}/scripts/lib/gate"
cp "${E2E_SH}" "${E2E_TREE}/scripts/e2e.sh"
cp "$(dirname "${E2E_SH}")/lib/e2e-env.sh" "${E2E_TREE}/scripts/lib/"
cp "$(dirname "${E2E_SH}")/lib/gate/deploy-lib.sh" "${E2E_TREE}/scripts/lib/gate/"
# e2e.sh reads no ledger-git or env-root seam: the copy names HEAD in this case's repo and pins its env here.
sed -i -e "s|^GATE_LEDGER_GIT=\"git-as orbit -C \${ROOT}\"\$|GATE_LEDGER_GIT=\"git -C ${ROOT}\"|" \
    -e "s|^E2E_ENV_ROOT=/run/orbit-e2e\$|E2E_ENV_ROOT=${CASE}/env-root|" "${E2E_TREE}/scripts/e2e.sh"
grep -qxF "GATE_LEDGER_GIT=\"git -C ${ROOT}\"" "${E2E_TREE}/scripts/e2e.sh" \
    || { echo "deploy-test: REFUSED: could not point the e2e copy's GATE_LEDGER_GIT at ${ROOT}" >&2; exit 1; }
grep -qxF "E2E_ENV_ROOT=${CASE}/env-root" "${E2E_TREE}/scripts/e2e.sh" \
    || { echo "deploy-test: REFUSED: could not move the e2e copy's E2E_ENV_ROOT into ${CASE}" >&2; exit 1; }
/usr/bin/chown 65534 "${E2E_TREE}"
: >"${E2E_LEDGER}"
E2E_OUT="$(env FAKE_BIN="${BIN}" FAKE_BIN_ROOT="${WORK}" GATE_LEDGER="${E2E_LEDGER}" \
    ORBIT_GATE_LOG=/dev/null bash -- "${E2E_TREE}/scripts/e2e.sh" 2>&1)" || true
contains 'a tree owned by neither root nor 115 is refused for its owner before docker is asked anything' "${E2E_OUT}" \
    'this tree must be owned by uid 115'
absent 'and the owner refusal comes before the docker pre-flight' "${E2E_OUT}" 'cannot talk to docker'

/usr/bin/chown 115 "${E2E_TREE}"
: >"${E2E_LEDGER}"
E2E_OUT="$(env FAKE_BIN="${BIN}" FAKE_BIN_ROOT="${WORK}" GATE_LEDGER="${E2E_LEDGER}" \
    ORBIT_GATE_LOG=/dev/null bash -- "${E2E_TREE}/scripts/e2e.sh" 2>&1)" || true
contains 'a browser gate that cannot reach docker stops in its pre-flight' "${E2E_OUT}" \
    'cannot talk to docker'
absent 'and its ledger arm named HEAD' "${E2E_OUT}" 'arming could not name HEAD'
equals 'and the ledger holds no line for an environmental refusal' \
    "$(wc -l <"${E2E_LEDGER}")" '0'

# --- 12. the ledger writer ----------------------------------------------------
fixture ledger-writer
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/ledger.sh
. "${LEDGER_LIB}"
LEDGER_OUT="${CASE}/written"
: >"${LEDGER_OUT}"
GATE_LEDGER_GIT="git -C ${ROOT}" gate_ledger_arm
GATE_SUITE_PASSED=1 GATE_LEDGER="${LEDGER_OUT}" GATE_LEDGER_GIT="git -C ${ROOT}" \
    gate_ledger_record ci 0 /tmp/ci.log >/dev/null
CLEAN_LINE="$(tail -1 "${LEDGER_OUT}")"
if printf '%s' "${CLEAN_LINE}" | grep -qE "^${LIVE_SHA} ci [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z 0 /tmp/ci\.log $(git_at rev-parse "${LIVE_SHA}^{tree}")$"; then
    pass "the ledger line is <sha> <kind> <utc> <rc> <log> <tree>: ${CLEAN_LINE}"
else
    fail "the ledger line is not <sha> <kind> <utc> <rc> <log> <tree>: ${CLEAN_LINE}"
fi
unset GATE_SUITE_PASSED
GATE_LEDGER="${LEDGER_OUT}" GATE_LEDGER_GIT="git -C ${ROOT}" \
    gate_ledger_record ci 0 /tmp/ci.log >/dev/null 2>&1
contains 'rc 0 without the suite saying so is recorded red' "$(tail -1 "${LEDGER_OUT}")" ' ci '
equals 'and the rc recorded is 1' "$(tail -1 "${LEDGER_OUT}" | awk '{print $4}')" '1'
printf 'uncommitted\n' >>"${ROOT}/app/base.txt"
DIRTY_ERR="$(GATE_LEDGER="${LEDGER_OUT}" GATE_LEDGER_GIT="git -C ${ROOT}" \
    gate_ledger_record e2e 1 /tmp/e2e.log 2>&1 >/dev/null)"
equals 'a dirty tree writes no row' "$(wc -l <"${LEDGER_OUT}")" '2'
contains 'and says to commit first' "${DIRTY_ERR}" 'gate-ledger: dirty tree: no ledger row — commit, then gate the tip'

# --- 13. a restart is not readiness ------------------------------------------
fixture health-immediate
run_deploy "${PR_NUMBER}"
contains 'a container already healthy is waited on for no time at all' "${OUT}" \
    'HEALTH horizon healthy 0s after the restart'
contains 'and the battery still runs' "$(logged verify.argv)" '--backend-only'
contains 'and the deploy finishes' "${OUT}" 'DONE #'

fixture health-slow
HEALTHY_AFTER=2
HEALTH_TIMEOUT=9
run_deploy "${PR_NUMBER}"
contains 'a container that reports healthy late is waited for, not failed' "${OUT}" \
    'HEALTH horizon healthy 1s after the restart'
contains 'and the battery runs once it is healthy' "$(logged verify.argv)" '--backend-only'
contains 'and a slow healthcheck still finishes the deploy' "${OUT}" 'DONE #'

fixture health-never
HEALTHY_AFTER=999
HEALTH_TIMEOUT=2
run_deploy "${PR_NUMBER}"
contains 'a container that never reports healthy stops before the battery' "${OUT}" \
    'HEALTH TIMEOUT: horizon is (health: starting) 2s after its restart'
contains 'and the timeout says the release is landed and serving' "${OUT}" \
    'THE RELEASE IS LANDED AND SERVING and this is NOT a rollback'
contains 'and it prints the last healthchecks the container itself recorded' "${OUT}" \
    'exit 1: horizon:status said inactive'
absent 'and it never sends the operator to the rollback block' "${OUT}" 'rollback block'
absent 'the battery is not run against a stack that is still starting' "$(logged verify.argv)" '--backend-only'
absent 'and a deploy that stopped there never says DONE' "${OUT}" 'DONE #'

fixture health-unreadable
COMPOSE_FAIL='ps horizon'
run_deploy "${PR_NUMBER}"
contains 'docker refusing to say is not the same as no healthcheck' "${OUT}" 'HEALTH UNKNOWN'
absent 'and a docker that will not answer is never read as nothing to wait for' "${OUT}" \
    'HEALTH nothing to wait for'
absent 'and the battery is not run on a stack nothing could read' "$(logged verify.argv)" '--backend-only'
absent 'and a deploy that could not read docker never says DONE' "${OUT}" 'DONE #'

fixture health-unhealthy
UNHEALTHY=horizon
HEALTH_TIMEOUT=9
run_deploy "${PR_NUMBER}"
contains 'a container that is definitively unhealthy is not polled to the timeout' "${OUT}" \
    'HEALTH UNHEALTHY: horizon is (unhealthy) 0s after its restart'
contains 'and it says the release is landed and serving' "${OUT}" \
    'THE RELEASE IS LANDED AND SERVING and this is NOT a rollback'
absent 'and the battery is not run against it' "$(logged verify.argv)" '--backend-only'

fixture health-none
HEALTHCHECKED=none
run_deploy "${PR_NUMBER}"
contains 'the set waited for is what docker reports, not a list in the script' "${OUT}" \
    'HEALTH nothing to wait for'
contains 'and a stack docker never checks still deploys' "${OUT}" 'DONE #'

fixture health-elsewhere
HEALTHCHECKED='app web'
run_deploy "${PR_NUMBER}"
contains 'a healthcheck on another service moves the wait onto it' "${OUT}" 'HEALTH app web healthy'
absent 'and horizon is not waited for where docker does not check it' "${OUT}" 'HEALTH app horizon'

# --- 14. the helpers deploy.sh reads -----------------------------------------
HELPER_RULE='a helper is read from the script directory, never from the checkout being deployed'
if [ -s "${BREACH_LOG}" ]; then
    fail "${HELPER_RULE} — the script cannot land itself:"$'\n'"$(cat "${BREACH_LOG}")"
else
    pass "${HELPER_RULE}"
fi

# --- 15. every git the deploy runs is bounded: one that never answers is refused, not waited on ---
stalled() { # fixture, STALL_ON argv, [STALL_SKIP earlier matches], [classifier rc]
    fixture "$1"
    CLASSIFY_RC=${4:-1}
    RUN_CAP='timeout 20' CASE_GIT="git-stalls -C ${ROOT}" GIT_TIMEOUT=1 STALL_ON="$2" STALL_SKIP="${3:-0}" \
        run_deploy "${PR_NUMBER}"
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
TIMED_OUT="REFUSED: git did not answer in 1s: git-stalls -C"

stalled stall-branch 'rev-parse --abbrev-ref HEAD'
equals 'a branch read that never answers exits' "${RUN_RC}" 1
contains 'and is refused as a timeout' "${OUT}" "${TIMED_OUT} ${CASE}/orbit rev-parse --abbrev-ref HEAD"
untouched 'a branch read that never answers'

fixture fail-branch
RUN_CAP='timeout 60' CASE_GIT="git-stalls -C ${ROOT}" FAIL_ON='rev-parse --abbrev-ref HEAD' run_deploy "${PR_NUMBER}"
contains 'a branch read git fails is named as that failure' "${OUT}" "reading the branch of ${ROOT} exited 128"
absent 'not as a checkout off main' "${OUT}" 'is not on main'

stalled stall-log 'log --oneline -3'
contains 'a history read that never answers is refused' "${OUT}" "${TIMED_OUT} ${CASE}/orbit log --oneline -3"
untouched 'a history read that never answers'

stalled stall-head-fetch 'fetch origin'
contains "the head check's fetch that never answers is refused" "${OUT}" "${TIMED_OUT} ${CASE}/orbit fetch origin"
untouched "the head check's fetch that never answers"

stalled stall-head-cat 'cat-file -e'
contains "the head check's commit read that never answers is refused" "${OUT}" "${TIMED_OUT} ${CASE}/orbit cat-file -e"
untouched "the head check's commit read that never answers"

stalled stall-before 'rev-parse --short HEAD'
contains 'a rollback-target read that never answers is refused' "${OUT}" "${TIMED_OUT} ${CASE}/orbit rev-parse --short HEAD"
absent 'and nothing reaches STEP 1' "${OUT}" 'STEP 1 rollback target'
untouched 'a rollback-target read that never answers'

stalled stall-job-status 'status --short'
job_stalled "the job's status that never answers" 'STEP 1 FAILED: git did not answer in 1s, and the live tree did not move'
equals "the job's status that never answers: the checkout did not move" "$(git_at rev-parse HEAD)" "${LIVE_SHA}"

stalled stall-job-fetch 'fetch origin' 2
job_stalled "the job's fetch that never answers" 'STEP 1 FAILED: git did not answer in 1s, and the live tree did not move'
equals "the job's fetch that never answers: the checkout did not move" "$(git_at rev-parse HEAD)" "${LIVE_SHA}"

stalled stall-job-merge 'merge --ff-only'
job_stalled "the job's fast-forward that never answers" "STEP 1 FAILED: git did not answer in 1s merging ${MERGE_SHA}"
absent 'and no migration runs after it' "$(logged compose.argv)" 'migrate --force'

stalled stall-job-landed 'rev-parse HEAD' 2
job_stalled "the job's landed-head read that never answers" 'STEP 1 FAILED: git did not answer in 1s, so the landed commit is unknown'
absent 'and no migration runs after it' "$(logged compose.argv)" 'migrate --force'

stalled stall-base-diff 'diff --name-only'
contains 'a base read that never answers is refused' "${OUT}" 'REFUSED: git did not answer in 1s'
untouched 'a base read that never answers'

stalled stall-job-diff 'diff --name-only' 1
job_stalled "the job's what-moved read that never answers" 'STEP 3 FAILED: git did not answer in 1s reading what moved'
absent 'and no migration runs after it' "$(logged compose.argv)" 'migrate --force'

stalled stall-vhost 'diff --name-only' 4
contains 'a vhost read that never answers is announced' "${OUT}" 'HOST VHOST UNKNOWN: git did not answer in 1s'
contains 'and DONE carries it' "${OUT}" 'vhost-unknown'

stalled stall-land-merge 'merge --ff-only' 0 0
equals 'a landing whose fast-forward never answers exits' "${RUN_RC}" 4
contains 'and is not called unchanged' "${OUT}" "NOT LANDED: git did not answer in 1s merging ${MERGE_SHA}"
absent 'and it never says DONE' "${OUT}" 'DONE #'

stalled stall-land-head 'rev-parse --short HEAD' 1 0
contains 'a landing whose head read never answers says the head is unknown' "${OUT}" 'head unknown (git did not answer in 1s)'
contains 'and DONE carries it as RED' "${OUT}" 'RED head unknown'

stalled stall-nothing 'rev-parse HEAD' 0 2
contains 'a nothing-to-land head read that never answers is refused' "${OUT}" "${TIMED_OUT} ${CASE}/orbit rev-parse HEAD"
absent 'and it is not called nothing to land' "${OUT}" 'NOTHING TO LAND'

fixture stall-classifier
cp "${REAL_CLASSIFIER}" "${CASE}/scripts/docs-only.sh"
RUN_CAP='timeout 20' CASE_GIT="git-stalls -C ${ROOT}" GIT_TIMEOUT=1 STALL_ON='merge-base --is-ancestor' \
    run_deploy "${PR_NUMBER}"
equals 'a classifier whose git never answers exits' "${RUN_RC}" 1
contains 'and is stopped as a timeout' "${OUT}" "STOP: git did not answer in 1s while the classifier read ${ROOT}"
absent 'and it is not read as git failing' "${OUT}" 'STOP: git itself failed'
untouched 'a classifier whose git never answers'

# --- 16. from main: deploy-on-merge's judge (card 614) ------------------------
fixture fm-usage frommain
for bad in '--from-main 90' '--decide-only' '90 --decide-only' '--from-main --gated-by-hand'; do
    # shellcheck disable=SC2086
    run_deploy ${bad}
    equals "the words [${bad}] exit" "${RUN_RC}" 64
done
contains 'they print the usage, naming --from-main' "${OUT}" \
    'usage: fleet-deploy orbit <PR#> [--gated-by-hand] | scripts/deploy.sh --from-main [--decide-only]'

record_row() {
    install -d -m 700 "${CASE}/records"
    ( umask 077; printf '%s\n' "$1" >>"${CASE}/records/orbit.record" )
}
fm_case() { # name, the commit origin's main names (good: this template's signed merge), [moved...]
    fixture "$1" frommain "${@:3}"
    MERGE_SHA=$2
    [ "${MERGE_SHA}" != good ] || MERGE_SHA=${FM_GOOD}
    printf '%s\n' "${MERGE_SHA}" >"${CASE}/export-sha"
    git -C "${CASE}/origin.git" update-ref refs/heads/main "${MERGE_SHA}"
    git init -q --bare "${CASE}/mirror.git"
    mkdir -m 700 "${CASE}/gnupg"
    printf 'good\n' >"${CASE}/gnupg/fake-mode"
    : >"${CASE}/deploy-key"
    record_row "DONE ${LIVE_SHA} 2026-10-01T00:00:00Z fixture"
    printf '%s\n' "$(( FM_TS + 60 ))" >"${CASE}/now"
}
run_from_main() { MERGE_SHA='' run_deploy --from-main "$@"; FM_ENV=(); }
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

fm_case fm-good "${FM_GOOD}"
run_from_main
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

fm_case fm-docs "${FM_GOOD}"
CLASSIFY_RC=0
run_from_main
equals 'from main, a docs-only merge lands and exits' "${RUN_RC}" 0
contains 'it lands without the job' "${OUT}" "LANDED docs-only ${FM_GOOD:0:7}"
contains "and root's record ends on it" "$(recorded | tail -n 1)" "DONE ${FM_GOOD} "

fm_case fm-docs-down "${FM_GOOD}"
CLASSIFY_RC=0
CURL_CODE=500
run_from_main
equals 'from main, a docs-only landing onto a site that stopped answering exits' "${RUN_RC}" 4

fm_case fm-docs-noff "${FM_GOOD}"
CLASSIFY_RC=0
CASE_GIT="git-stalls -C ${ROOT}" FAIL_ON='merge --ff-only' run_from_main
equals 'from main, a refused fast-forward, which moves nothing, exits' "${RUN_RC}" 2
live_is 'and the live tree did not move' "${LIVE_SHA}"

fm_case fm-no-fetch "${FM_GOOD}"
CASE_GIT="git-stalls -C ${ROOT}" FAIL_ON='fetch origin' run_from_main
contains 'a live checkout that cannot fetch main is refused before the classifier' "${OUT}" \
    "REFUSED: fetching origin into ${ROOT} failed, so the classifier could not read main ${FM_GOOD}"
refused_untouched 'a live checkout that cannot fetch'

fm_case fm-late "${FM_GOOD}"
printf '%s\n' "$(( FM_TS + 1801 ))" >"${CASE}/slot-at"
run_from_main
equals 'a slot won after the window closed is refused and exits' "${RUN_RC}" 2
contains 'it says TOO LATE' "${OUT}" "TOO LATE: main ${FM_GOOD} did not get the heavy-work slot"
absent 'and names no rollback target' "${OUT}" 'ROLLBACK TARGET'
live_is 'and the live tree did not move' "${LIVE_SHA}"

fm_case fm-giveup "${FM_GOOD}"
: >"${CASE}/heavy-giveup"
run_from_main
equals 'a heavy-work give-up is refused and exits' "${RUN_RC}" 2
contains 'as too late' "${OUT}" 'did not get the heavy-work slot inside its freshness window'

fm_case fm-dirtied "${FM_GOOD}"
: >"${CASE}/heavy-giveup"
: >"${CASE}/heavy-dirties"
run_from_main
equals 'a failed job that left a file in the live tree is a failure after STEP 1 and exits' "${RUN_RC}" 4
contains 'and names the rollback target' "${OUT}" "ROLLBACK TARGET ${LIVE_SHA}"

fm_case fm-migrate "${FM_GOOD}"
COMPOSE_FAIL=migrate
run_from_main
equals 'from main, a step that fails after the fast-forward exits' "${RUN_RC}" 4
contains 'and names the rollback target' "${OUT}" "ROLLBACK TARGET ${LIVE_SHA}"

fm_case fm-decide "${FM_GOOD}"
run_from_main --decide-only
equals '--decide-only on a deployable merge exits' "${RUN_RC}" 0
contains 'it says what it would deploy' "${OUT}" "WOULD DEPLOY #${PR_NUMBER} ${FM_GOOD} head ${HEAD_SHA} was ${LIVE_SHA}"
absent 'and stops before STEP 1' "${OUT}" 'STEP 1 rollback target'
live_is '--decide-only: the live tree did not move' "${LIVE_SHA}"

fm_case fm-decide-classifier-stops "${FM_GOOD}"
CLASSIFY_RC=3 run_from_main --decide-only
equals '--decide-only on a merge the classifier refuses exits' "${RUN_RC}" 2
contains 'it is the classifier STOP' "${OUT}" 'STOP: the classifier refused.'
absent 'and never says it would deploy' "${OUT}" 'WOULD DEPLOY'

fm_case fm-live "${FM_GOOD}"
record_row "DONE ${FM_GOOD} 2026-10-02T00:00:00Z fixture"
run_from_main
equals 'main that is already root record exits' "${RUN_RC}" 0
contains 'is already live' "${OUT}" "ALREADY LIVE main ${FM_GOOD}"
absent 'and nothing runs' "$(logged heavy.argv)" 'orbit-deploy'

fm_case fm-red-e2e "${FM_GOOD}"
printf '%s ci 2026-10-15T20:00:00Z 0 -\n%s e2e 2026-10-15T20:30:00Z 1 -\n' "${HEAD_SHA}" "${HEAD_SHA}" >"${LEDGER}"
run_from_main
contains 'from main, a red e2e row is refused' "${OUT}" "REFUSED: the ledger holds no green e2e for ${HEAD_SHA:0:7}"
refused_untouched 'from main, red e2e'

fm_case fm-unsigned "${FM_UNSIGNED}"
run_from_main
contains 'an unsigned merge is refused' "${OUT}" 'carries no good GitHub signature (%G? N)'
refused_untouched 'an unsigned merge'

fm_case fm-wrong-key "${FM_GOOD}"
printf 'wrong-key\n' >"${CASE}/gnupg/fake-mode"
run_from_main
contains 'a merge signed by another key is refused' "${OUT}" "not GitHub's web-flow key 968479A1AFF927E37D1A566BB5690EEEBB952194"
refused_untouched 'another key'

fm_case fm-moved "${FM_MOVED}"
run_from_main
contains 'a merge whose tree is not its head is refused' "${OUT}" "is not the tree of its head ${HEAD_SHA}"
refused_untouched 'a moved tree'

fm_case fm-one-parent "${HEAD_SHA}"
run_from_main
contains 'a one-parent main is refused' "${OUT}" "main ${HEAD_SHA} has 1 parent(s)"
refused_untouched 'a one-parent main'

fm_case fm-local "${FM_LOCAL}"
run_from_main
contains 'a merge someone else committed is refused' "${OUT}" 'was not committed by GitHub <noreply@github.com>'
refused_untouched 'a local merge'

fm_case fm-stale "${FM_GOOD}"
printf '%s\n' "$(( FM_TS + 1801 ))" >"${CASE}/now"
run_from_main
contains 'a merge older than 30 minutes is refused' "${OUT}" 'past the 30-min window an unattended deploy has'
refused_untouched 'a stale merge'

fm_case fm-no-record "${FM_GOOD}"
rm -f "${CASE}/records/orbit.record"
run_from_main
contains 'no live record is refused' "${OUT}" 'so root has no live record: fleet-deploy-on-merge --seed orbit writes the first one.'
refused_untouched 'no record'

fm_case fm-tree-moved "${FM_GOOD}"
record_row "DONE ${FM_UNSIGNED} 2026-10-02T00:00:00Z fixture"
run_from_main
contains "a live tree that is not root's record is refused loudly" "${OUT}" "LIVE TREE MOVED: ${ROOT}/.git/HEAD is ${LIVE_SHA}"
refused_untouched 'a moved live tree'

fm_case fm-open-record "${FM_GOOD}"
chmod 644 "${CASE}/records/orbit.record"
run_from_main
contains 'a record others can read is refused' "${OUT}" "root's record ${CASE}/records/orbit.record is not a 600 file in a 700 directory, both owned by uid $(id -u): nothing is judged"
refused_untouched 'an unsafe record'

fm_case fm-short-record "${FM_GOOD}"
record_row "DONE ${LIVE_SHA:0:12} 2026-10-02T00:00:00Z fixture"
run_from_main
contains 'a short-sha record is refused, never expanded' "${OUT}" "(${LIVE_SHA:0:12} in ${CASE}/records/orbit.record) is not a full sha"
refused_untouched 'a short-sha record'

fm_case fm-not-ancestor "${FM_GOOD}"
git_at reset -q --hard "${FM_UNSIGNED}"
record_row "DONE ${FM_UNSIGNED} 2026-10-02T00:00:00Z fixture"
run_from_main
contains 'a record main does not descend from is refused' "${OUT}" "root's record ${FM_UNSIGNED} is not an ancestor of main ${FM_GOOD}"
equals 'a record main does not descend from exits' "${RUN_RC}" 2
absent 'a record main does not descend from: nothing reaches STEP 1' "${OUT}" 'STEP 1 rollback target'
live_is 'a record main does not descend from: the live tree did not move' "${FM_UNSIGNED}"

fm_case fm-no-key "${FM_GOOD}"
rm -f "${CASE}/deploy-key"
run_from_main
contains 'a missing deploy key is refused' "${OUT}" "the deploy key ${CASE}/deploy-key is not a regular file"
refused_untouched 'no deploy key'

fm_case fm-mirror-stalls "${FM_GOOD}"
FM_ENV=(DEPLOY_MIRROR_GIT="${BIN}/git-mirror-stalls")
GIT_TIMEOUT=1 RUN_CAP='timeout 60' run_from_main
contains 'a mirror fetch that never answers is refused as a timeout' "${OUT}" "REFUSED: git did not answer in 1s in the mirror ${CASE}/mirror.git: git fetch"
refused_untouched 'a stalled mirror'

fm_case fm-red "${FM_GOOD}"
CLASSIFY_RC=0
CASE_GIT="git-stalls -C ${ROOT}" STALL_ON='rev-parse --short HEAD' GIT_TIMEOUT=1 RUN_CAP='timeout 60' run_from_main
equals 'from main, live with a RED, exits' "${RUN_RC}" 3
contains 'and the DONE line carries it' "$(printf '%s\n' "${OUT}" | grep '^DONE #')" 'RED head unknown'

fm_case fm-vhost good nginx
run_from_main
contains 'from main, a moved deploy/nginx is a RED line naming the sha' "${OUT}" "RED: HOST VHOST NEEDED ${FM_GOOD}: deploy by the runbook"
equals 'a moved vhost, the alarm code, exits' "${RUN_RC}" 6
absent 'a moved vhost: nothing reaches STEP 1' "${OUT}" 'STEP 1 rollback target'
absent 'a moved vhost: no heavy-work job' "$(logged heavy.argv)" 'orbit-deploy'
live_is 'a moved vhost: the live tree did not move' "${LIVE_SHA}"
equals 'and the alarmed sha is kept beside the lock' "$(cat "${CASE}/deploy.vhost-red" 2>/dev/null)" "${FM_GOOD}"
run_from_main
equals 'the same moved vhost again exits' "${RUN_RC}" 2
contains 'refuses without a second alarm' "${OUT}" "REFUSED: HOST VHOST NEEDED ${FM_GOOD}, alarmed once already"
absent 'and prints no second RED line' "${OUT}" 'RED: HOST VHOST'

fm_case fm-vhost-new-sha good nginx
printf '%s\n' "${LIVE_SHA}" >"${CASE}/deploy.vhost-red"
run_from_main
equals 'a moved vhost on a sha not yet alarmed, the alarm code, exits' "${RUN_RC}" 6
contains 'an earlier sha alarmed still leaves a RED line naming the new one' "${OUT}" "RED: HOST VHOST NEEDED ${FM_GOOD}: deploy by the runbook"
equals 'and the new sha is kept after the earlier one' "$(cat "${CASE}/deploy.vhost-red" 2>/dev/null)" "$(printf '%s\n%s' "${LIVE_SHA}" "${FM_GOOD}")"

fm_case fm-vhost-shadow good nginx
run_from_main --decide-only
equals '--decide-only on a moved vhost, the alarm code, exits' "${RUN_RC}" 6
contains '--decide-only on a moved vhost is the same RED line' "${OUT}" "RED: HOST VHOST NEEDED ${FM_GOOD}: deploy by the runbook"
absent '--decide-only on a moved vhost never says it would deploy' "${OUT}" 'WOULD DEPLOY'

fm_case fm-vhost-unnoted good nginx
mkdir "${CASE}/deploy.vhost-red"
run_from_main
equals 'a vhost marker that cannot be written, the alarm code, exits' "${RUN_RC}" 6
contains 'and says it cannot note the sha' "${OUT}" "cannot note ${FM_GOOD} in ${CASE}/deploy.vhost-red, so the next tick alarms again"

fm_case fm-vhost-nodiff good nginx
FM_ENV=(DEPLOY_MIRROR_GIT="${BIN}/git-mirror-nodiff")
run_from_main
contains 'a vhost diff the mirror cannot answer is refused' "${OUT}" 'the mirror cannot say whether deploy/nginx moved'
refused_untouched 'no vhost answer'

fm_case fm-lock good
exec 7>>"${CASE}/deploy.lock"
flock -n 7
run_from_main
exec 7>&-
contains 'a held deploy lock is refused' "${OUT}" "REFUSED: another deploy holds ${CASE}/deploy.lock"
equals 'lock busy, a code of its own, exits' "${RUN_RC}" 5
live_is 'lock busy: the live tree did not move' "${LIVE_SHA}"

fixture hand-lock
exec 7>>"${CASE}/deploy.lock"
flock -n 7
run_deploy "${PR_NUMBER}"
exec 7>&-
contains 'a hand deploy takes the same lock' "${OUT}" "REFUSED: another deploy holds ${CASE}/deploy.lock"
equals 'and a busy lock exits' "${RUN_RC}" 5

if [ "${fails}" -eq 0 ]; then
    printf '\ndeploy-test: all checks passed\n'
    exit 0
fi
printf '\ndeploy-test: %s check(s) failed\n' "${fails}" >&2
exit 1
