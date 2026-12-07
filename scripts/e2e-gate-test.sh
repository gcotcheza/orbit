#!/usr/bin/env bash
# Runs a copy of <tree>'s scripts/e2e.sh end to end against a fake docker (a shell function), as root.
# Usage: bash scripts/e2e-gate-test.sh [tree]
set -uo pipefail

TREE="$(cd -- "${1:-$(dirname -- "$0")/..}" && pwd)" || exit 1
[ "$(id -u)" -eq 0 ] || { echo 'e2e-gate-test: run as root; the browser gate drops to uid 115 itself' >&2; exit 1; }

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
equals() { if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
# shellcheck source=scripts/lib/gate/test-root.sh
. "${SCRIPT_DIR}/lib/gate/test-root.sh"
TR_SUITE=e2e-gate-test
tr_take_root /srv/worker-scratch /srv/worker-scratch/orbit-e2e-gate-test /srv/worker-scratch/orbit-e2e-gate-test.lock || exit 1
trap 'tr_drop_root /srv/worker-scratch /srv/worker-scratch/orbit-e2e-gate-test' EXIT
# The committed fakes, copied to a literal root 755 dir uid 115 can run but not write, as the root guard reads only
# literal PATH text. decision: host-suites-run-committed-fakes
(
    umask 022
    mkdir -- /srv/worker-scratch/orbit-e2e-gate-test/bin /srv/worker-scratch/orbit-e2e-gate-test/installers || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/e2e-gate/docker" /srv/worker-scratch/orbit-e2e-gate-test/bin/docker || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/e2e-gate/fake-git" /srv/worker-scratch/orbit-e2e-gate-test/bin/fake-git || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/e2e-gate-installers/composer" /srv/worker-scratch/orbit-e2e-gate-test/installers/composer || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/e2e-gate-installers/npm" /srv/worker-scratch/orbit-e2e-gate-test/installers/npm || exit 1
) || { echo 'e2e-gate-test: REFUSED: could not copy the fakes into /srv/worker-scratch/orbit-e2e-gate-test' >&2; exit 1; }
BIN=/srv/worker-scratch/orbit-e2e-gate-test/bin
# shellcheck source=scripts/lib/gate/lane-work-dir.sh
. "${SCRIPT_DIR}/lib/gate/lane-work-dir.sh"
WORK="$(gate_lane_work_dir "${SCRIPT_DIR}/.." orbit-e2e-gate-test)" || exit 1
trap 'rm -rf "${WORK:?}"; tr_drop_root /srv/worker-scratch /srv/worker-scratch/orbit-e2e-gate-test' EXIT
chmod 0711 "${WORK}"
export FAKE_SHA=0123456789abcdef0123456789abcdef01234567

# Root never writes a path in a tree after handing it to uid 115, which could swap any element for a link.
as_app() { setpriv --reuid=115 --regid=119 --clear-groups "$@" 9<&-; }
export -f as_app

# Stub installers for e2e.sh's own install `sh -c`: FAKE_MOVE=<tool> moves its lock mid-install, FAKE_FAIL=<tool> fails it.

# Every docker call is logged; an install runs its real `sh -c` as uid 115 on the stubs, composer's may plant a link (FAKE_PLANT); `up` fails.
docker() {
    printf '%s\n' "$*" >>"${FAKE_DIR}/docker.argv"
    local arg root='' after_v=''
    for arg in "$@"; do
        [ "${after_v}" = -v ] && [ "${arg%:/var/www/html}" != "${arg}" ] && root=${arg%:/var/www/html}
        after_v=${arg}
    done
    case " $* " in
        *' npm ci '*|*' composer install '*)
            if [ -n "${FAKE_PLANT:-}" ] && [ "${*#* composer install }" != "$*" ]; then
                as_app sh -c 'rm -f -- "$1/.env.e2e" "$1/.env" && ln -s "$2" "$1/.env.e2e" && ln -s "$2" "$1/.env"' \
                    sh "${FAKE_TREE}" "${FAKE_PLANT}"
            fi
            local last
            for last in "$@"; do :; done
            (cd -- "${root}" && as_app env PATH=/srv/worker-scratch/orbit-e2e-gate-test/installers:/usr/bin:/bin sh -c "${last}") || return ;;
        *' up -d --wait '*)
            local prev='' a
            for a in "$@"; do
                [ "${prev}" = '--env-file' ] && cat -- "$a" >"${FAKE_DIR}/up-env-file" 2>&1
                prev=$a
            done
            # Through a child, as compose sees it: this fake is a function, which sees unexported names too.
            local mount
            mount="$(printenv E2E_ENV_MOUNT || true)"
            printf '%s' "${mount}" >"${FAKE_DIR}/up-mount"
            cat -- "${mount:-/nonexistent}" >"${FAKE_DIR}/up-mount-content" 2>&1
            stat -c '%u:%g %a' -- "${mount:-/nonexistent}" "$(dirname -- "${mount:-/nonexistent}")" \
                >"${FAKE_DIR}/up-perm" 2>&1
            { pwd; stat -c %u .; } >"${FAKE_DIR}/up-where"
            tr '\0' '|' <"/proc/$$/cmdline" >"${FAKE_DIR}/up-cmdline"
            [ -z "${FAKE_UP_TERM:-}" ] || kill -TERM "${PPID}"
            [ -z "${FAKE_UP_EXIT:-}" ] || exit "${FAKE_UP_EXIT}"
            [ -z "${FAKE_PASS:-}" ] || return 0
            return 1 ;;
        # A lane's resolved config, as compose prints it: root's copies one level above --project-directory.
        *' --profile * config --no-env-resolution --format json '*)
            local a p='' d='' n=''
            for a in "$@"; do [ "${p}" = --project-directory ] && d=${a%/repo}; [ "${p}" = -p ] && n=$a; p=$a; done
            printf '{"name":"%s","services":{"app":{"build":{"context":"%s/docker/app","dockerfile":"Dockerfile"}},"web":{"build":{"context":"%s/docker/web","dockerfile":"Dockerfile"},"volumes":[{"type":"bind","source":"%s/docker/web/nginx.conf","target":"/etc/nginx/nginx.conf"}]}}}\n' "${n}" "${d}" "${d}" "${d}" ;;
        *' down -v --remove-orphans '*) echo FAKE-DOWN-ERROR >&2; return "${FAKE_DOWN_EXIT:-0}" ;;
        # FAKE_PASS: one network, and the web container's address is what the app resolves.
        *' network ls '*) [ -z "${FAKE_PASS:-}" ] || echo orbit-e2e_default ;;
        *' inspect '*) [ -z "${FAKE_PASS:-}" ] || echo 10.9.9.9 ;;
        *' getent hosts '*) [ -z "${FAKE_PASS:-}" ] || echo '10.9.9.9 orbit.test' ;;
    esac
    return 0
}
export -f docker

copy_tree() { # DEST — a root-owned copy of the tree, its e2e.sh pointed at this test's folders
    mkdir -p "$1"
    tar -C "${TREE}" --exclude=./.git --exclude=./vendor --exclude=./node_modules \
        --exclude=./public/build --exclude=./.env.e2e -cf - . | tar --no-same-owner -xf - -C "$1"
    # e2e.sh reads no env-root seam: the copy under test has its pinned folder moved into WORK.
    sed -i "s|^E2E_ENV_ROOT=/run/orbit-e2e\$|E2E_ENV_ROOT=${ENV_ROOT}|" "$1/scripts/e2e.sh"
    grep -qx "E2E_ENV_ROOT=${ENV_ROOT}" "$1/scripts/e2e.sh" \
        || { echo "e2e-gate-test: REFUSED: could not move E2E_ENV_ROOT into ${FAKE_DIR}" >&2; exit 1; }
    # Nor a ledger-git seam: the copy names HEAD with the fake, since the copy has no .git.
    sed -i "s|^GATE_LEDGER_GIT=\"git-as orbit -C \${ROOT}\"\$|GATE_LEDGER_GIT=${BIN}/fake-git|" "$1/scripts/e2e.sh"
    grep -qx "GATE_LEDGER_GIT=${BIN}/fake-git" "$1/scripts/e2e.sh" \
        || { echo "e2e-gate-test: REFUSED: could not point the copy's GATE_LEDGER_GIT at the fake git" >&2; exit 1; }
}

new_case() { # NAME [EDIT...] — a fresh copy, EDIT run by root on it, then handed to uid 115; a fresh fake log
    FAKE_DIR="${WORK}/$1"
    FAKE_TREE="${FAKE_DIR}/tree"
    ENV_ROOT="${FAKE_DIR}/env-root"
    copy_tree "${FAKE_TREE}"
    [ "$#" -lt 2 ] || "${@:2}"
    chown -R 115:119 "${FAKE_TREE}"
    # The app user acts the moment it owns the tree: FAKE_SCRIPTS_LINK swaps its scripts/ for a link.
    if [ -n "${FAKE_SCRIPTS_LINK:-}" ]; then
        as_app mv -- "${FAKE_TREE}/scripts" "${FAKE_TREE}/scripts.real" \
            && as_app ln -s -- "${FAKE_SCRIPTS_LINK}" "${FAKE_TREE}/scripts"
    fi
    : >"${FAKE_DIR}/ledger"
    export FAKE_DIR FAKE_TREE
}
drop_env() { rm -f -- "${FAKE_TREE}/.env"; }
link_env_nowhere() { rm -f -- "${FAKE_TREE}/.env" && ln -s "${WORK}/nowhere" "${FAKE_TREE}/.env"; }

canary() { # NAME — a root-only folder holding an e2e.sh with every line the test's seds rewrite; prints it
    mkdir -m 0700 "${WORK}/$1"
    printf '%s\n' 'E2E_ENV_ROOT=/run/orbit-e2e' 'GATE_LEDGER_GIT="git-as orbit -C ${ROOT}"' \
        'E2E_LANE_ROOT=/srv/worker-scratch' >"${WORK}/$1/e2e.sh"
    cp -- "${WORK}/$1/e2e.sh" "${WORK}/$1.orig"
    printf '%s' "${WORK}/$1"
}
canary_intact() { if cmp -s -- "${WORK}/$1.orig" "${WORK}/$1/e2e.sh"; then echo intact; else echo changed; fi; }

run_gate() { # ENV... — the copy's e2e.sh, with the fakes first on PATH
    env PATH=/srv/worker-scratch/orbit-e2e-gate-test/bin:/usr/bin:/bin GATE_LEDGER="${FAKE_DIR}/ledger" \
        ORBIT_GATE_LOG=/dev/null "$@" bash -- "${FAKE_TREE}/scripts/e2e.sh" >"${FAKE_DIR}/out" 2>&1
}

# --- 1. a caller's GATE_RECORDED never stops the run's own row (card 702) -------------------
new_case recorded
run_gate GATE_RECORDED=1
equals '1 the fake reached compose up' "$(grep -c ' up -d --wait' "${FAKE_DIR}/docker.argv")" '1'
equals "1 and a caller's GATE_RECORDED=1 still leaves the red row" \
    "$(awk '{ print $1, $2, $4 }' "${FAKE_DIR}/ledger")" "${FAKE_SHA} e2e 1"

# --- 2. compose and the mount read root's copy, never a link planted in the tree (card 716) --
new_case planted
SENTINEL="${WORK}/root-only/secret"
mkdir -m 700 "${WORK}/root-only" && printf 'SENTINEL-716\n' >"${SENTINEL}"
run_gate FAKE_PLANT="${SENTINEL}" E2E_ENV_MOUNT=/
equals '2 the fake reached compose up' "$(grep -c ' up -d --wait' "${FAKE_DIR}/docker.argv")" '1'
equals '2 a planted E2E_ENV_MOUNT=/ is ignored for the pinned copy (card 1672)' "$(cat "${FAKE_DIR}/up-mount")" "${ENV_ROOT}/orbit-e2e/e2e.env"
equals '2 and the links were planted during the composer step' "$(readlink "${FAKE_TREE}/.env.e2e")" "${SENTINEL}"
equals '2 by uid 115, as the composer container would' "$(stat -c %u -- "${FAKE_TREE}/.env.e2e")" '115'
equals '2 compose read the generated env as --env-file' "$(grep -c '^ORBIT_E2E=1$' "${FAKE_DIR}/up-env-file")" '1'
equals '2 the mount is the copy in the pinned folder' "$(cat "${FAKE_DIR}/up-mount")" "${ENV_ROOT}/orbit-e2e/e2e.env"
equals '2 and holds the generated env' "$(grep -c '^ORBIT_E2E=1$' "${FAKE_DIR}/up-mount-content")" '1'
equals '2 neither read the planted sentinel' "$(cat "${FAKE_DIR}/up-env-file" "${FAKE_DIR}/up-mount-content" | grep -c SENTINEL-716)" '0'
equals '2 the copy is 0640 root:119 in a 0750 root:119 folder' "$(tr '\n' ' ' <"${FAKE_DIR}/up-perm")" '0:119 640 0:119 750 '
equals '2 the sentinel survives' "$(cat "${SENTINEL}")" 'SENTINEL-716'
equals '2 teardown removes the copy and its folder' "$(ls -A "${ENV_ROOT}")" ''
equals "2 and keeps a compose down that worked quiet" "$(grep -c FAKE-DOWN-ERROR "${FAKE_DIR}/out")" '0'

# --- 3. the gate refuses to run as anyone but root ------------------------------------------
new_case not-root
as_app env PATH=/srv/worker-scratch/orbit-e2e-gate-test/bin:/usr/bin:/bin GATE_LEDGER="${FAKE_DIR}/ledger" \
    ORBIT_GATE_LOG=/dev/null bash -- "${FAKE_TREE}/scripts/e2e.sh" >"${FAKE_DIR}/out" 2>&1
rc=$?
equals '3 run as uid 115 the gate exits' "${rc}" '1'
equals '3 and says it needs root' "$(grep -c "run this as root: the env is root's own copy in ${ENV_ROOT}" "${FAKE_DIR}/out")" '1'
equals '3 before docker is asked anything' "$(cat "${FAKE_DIR}/docker.argv" 2>/dev/null | wc -l)" '0'
equals '3 and before the env folder is made' "$([ -e "${ENV_ROOT}" ] && echo made || echo absent)" 'absent'

# --- 4. --down tears the stack down and removes the env copy --------------------------------
new_case down
install -d -o 0 -g 0 -m 0755 "${ENV_ROOT}" && install -d -o 0 -g 119 -m 0750 "${ENV_ROOT}/orbit-e2e" \
    && printf 'ORBIT_E2E=1\n' >"${ENV_ROOT}/orbit-e2e/e2e.env"
env PATH=/srv/worker-scratch/orbit-e2e-gate-test/bin:/usr/bin:/bin GATE_LEDGER="${FAKE_DIR}/ledger" \
    ORBIT_GATE_LOG=/dev/null bash -- "${FAKE_TREE}/scripts/e2e.sh" --down >"${FAKE_DIR}/out" 2>&1
rc=$?
equals '4 --down exits 0' "${rc}" '0'
equals '4 and ran compose down' "$(grep -c ' down -v --remove-orphans' "${FAKE_DIR}/docker.argv")" '1'
equals '4 and removed the copy and its folder' "$(ls -A "${ENV_ROOT}")" ''

new_case down-fails
run_gate FAKE_DOWN_EXIT=3
rc=$?
equals '4 a failed run whose compose down fails keeps its own exit' "${rc}" '1'
equals '4 and says the teardown failed (card 1005)' "$(grep -c 'compose down of orbit-e2e failed (exit 3)' "${FAKE_DIR}/out")" '1'
equals '4 and keeps the env copy --down needs' "$(ls -A "${ENV_ROOT}")" 'orbit-e2e'

new_case down-fails-after-pass
run_gate FAKE_PASS=1 FAKE_DOWN_EXIT=3
rc=$?
equals '4 a passing suite reached Playwright' "$(grep -c 'browser gate passed' "${FAKE_DIR}/out")" '1'
equals '4 and fails with the exit of its failed compose down' "${rc}" '3'
equals '4 and says the suite passed but teardown failed' "$(grep -c 'the suite passed but teardown failed (exit 3)' "${FAKE_DIR}/out")" '1'
equals "4 and shows compose down's own error" "$(grep -c '^FAKE-DOWN-ERROR$' "${FAKE_DIR}/out")" '1'
equals '4 while the ledger keeps the suite green' "$(awk '{ print $1, $2, $4 }' "${FAKE_DIR}/ledger")" "${FAKE_SHA} e2e 0"

# --- 5. a fresh tree gets its .env mount point from the tree's owner, never the daemon ------
new_case fresh-env drop_env
run_gate
equals '5 the fake reached compose up' "$(grep -c ' up -d --wait' "${FAKE_DIR}/docker.argv")" '1'
equals '5 .env exists, empty, 0600 and owned by 115:119' \
    "$(stat -c '%u:%g %a %s' -- "${FAKE_TREE}/.env" 2>&1)" '115:119 600 0'

# --- 6. a .env that is a link is refused before docker is asked anything --------------------
new_case env-link link_env_nowhere
equals "6 the link was made before the hand-over, so it is the app user's" "$(stat -c %u -- "${FAKE_TREE}/.env")" '115'
run_gate
equals '6 the gate says a path it writes is a link' "$(grep -c 'a path this script writes is a link' "${FAKE_DIR}/out")" '1'
equals '6 before docker is asked anything' "$(cat "${FAKE_DIR}/docker.argv" 2>/dev/null | wc -l)" '0'
equals '6 and the link still points nowhere' "$(readlink "${FAKE_TREE}/.env")" "${WORK}/nowhere"

# --- 7. a root-owned clean tree runs from a uid-115 clone that is removed after (880) -------
root_copy() { # — the case's root-owned tree, copied from the source; its e2e.sh pointed at the test's folders
    local repo="${FAKE_DIR}/root-tree"
    LANES="${FAKE_DIR}/lanes"
    mkdir -m 0755 "${LANES}"
    copy_tree "${repo}"
    sed -i "s|^E2E_LANE_ROOT=/srv/worker-scratch\$|E2E_LANE_ROOT=${LANES}|" "${repo}/scripts/e2e.sh"
    grep -qx "E2E_LANE_ROOT=${LANES}" "${repo}/scripts/e2e.sh" \
        || { echo "e2e-gate-test: REFUSED: could not move E2E_LANE_ROOT into ${FAKE_DIR}" >&2; exit 1; }
}

new_root_case() { # NAME — root_copy, committed
    new_case "$1"
    root_copy
    local repo="${FAKE_DIR}/root-tree"
    git -C "${repo}" init -q -b main && git -C "${repo}" add -- . \
        && git -C "${repo}" commit -q -m fixture || { echo 'e2e-gate-test: REFUSED: fixture commit failed' >&2; exit 1; }
    FAKE_TREE="${repo}"
    export FAKE_TREE
}

run_args() { # ARGS... — the root tree's e2e.sh with those arguments; rc kept in $rc
    env PATH=/srv/worker-scratch/orbit-e2e-gate-test/bin:/usr/bin:/bin GATE_LEDGER="${FAKE_DIR}/ledger" ORBIT_GATE_LOG=/dev/null \
        bash -- "${FAKE_TREE}/scripts/e2e.sh" "$@" >"${FAKE_DIR}/out" 2>&1
    rc=$?
}
lane_name() { printf 'root-tree-e2e-%s' "$(git -C "${FAKE_TREE}" rev-parse --short=8 HEAD)"; }

new_root_case lane
run_args
equals '7 a failed run returns the child rc' "${rc}" '1'
equals '7 compose up ran once' "$(grep -c ' up -d --wait' "${FAKE_DIR}/docker.argv")" '1'
equals '7 inside a lane clone owned by 115' "$(tr '\n' ' ' <"${FAKE_DIR}/up-where")" \
    "${LANES}/$(lane_name)/repo 115 "
equals '7 a failed run keeps the lane' "$(ls -A "${LANES}")" "$(lane_name)"
equals '7 and prints the removal line' "$(grep -c "remove it with: rm -rf -- ${LANES}/$(lane_name)\$" "${FAKE_DIR}/out")" '1'
run_args
equals '7 a leftover lane is refused' "$(grep -c 'is left over from an earlier run or in use by a running gate; once no gate uses it, remove it with: rm -rf --' "${FAKE_DIR}/out")" '1'
equals '7 with compose up not run again' "$(grep -c ' up -d --wait' "${FAKE_DIR}/docker.argv")" '1'

new_root_case lane-pass
FAKE_UP_EXIT=0 run_args -- 'a b' --c
equals '7 a clean pass returns 0' "${rc}" '0'
equals "7 the lane read compose's resolved config before building" "$(grep -c ' --profile [*] config --no-env-resolution --format json$' "${FAKE_DIR}/docker.argv")" '1'
equals '7 with the arguments passed through unchanged' "$(grep -c "^bash|--|${LANES}/$(lane_name)/scripts/e2e.sh|--|a b|--c|\$" "${FAKE_DIR}/up-cmdline")" '1'
equals '7 and removes the lane' "$(ls -A "${LANES}")" ''

new_root_case lane-keep
FAKE_UP_EXIT=0 run_args --keep
equals '7 --keep passes and returns 0' "${rc}" '0'
equals '7 and keeps the lane' "$(ls -A "${LANES}")" "$(lane_name)"

new_root_case lane-update
run_args -- --update-snapshots
equals '7 --update-snapshots is refused' "$(grep -c 'run --update-snapshots from a uid 115 clone instead' "${FAKE_DIR}/out")" '1'
equals '7 before docker or a lane' "$(cat "${FAKE_DIR}/docker.argv" 2>/dev/null | wc -l):$(ls -A "${LANES}")" '0:'

new_root_case lane-term
FAKE_UP_TERM=1 run_args
equals '7 a SIGTERM exits 143' "${rc}" '143'
equals '7 and removes the lane' "$(ls -A "${LANES}")" ''

new_root_case lane-dirty
printf 'x\n' >"${FAKE_TREE}/uncommitted"
run_gate
equals '7 a dirty root-owned tree is refused' "$(grep -c 'has uncommitted changes' "${FAKE_DIR}/out")" '1'
equals '7 before docker is asked anything' "$(cat "${FAKE_DIR}/docker.argv" 2>/dev/null | wc -l)" '0'
equals '7 and no lane is left' "$(ls -A "${LANES}")" ''

# --- 8. root writes nothing through a link uid 115 plants once it owns the tree (card 1651) ---
FAKE_SCRIPTS_LINK="$(canary root-only-case)" new_case planted-scripts
equals "8 the app user's scripts/ link is in place" "$(readlink "${FAKE_TREE}/scripts")" "${WORK}/root-only-case"
equals '8 and the copy edits never followed it' "$(canary_intact root-only-case)" 'intact'
FAKE_SCRIPTS_LINK="$(canary root-only-root)" new_case planted-scripts-root
root_copy
equals '8 the root tree is copied from the source, never from the app-owned copy' "$(canary_intact root-only-root)" 'intact'
equals '8 and holds no element uid 115 owns' "$(find "${FAKE_DIR}/root-tree" -not -user 0 | wc -l)" '0'

# --- 9. each install runs whenever its folder was installed from another lock (card 1615) ----
installed() { # DIR MARKER STAMP LOCK [stamp text]: FAKE_TREE's DIR as an install from LOCK left it, made by uid 115
    as_app sh -c 'cd -- "$1" && mkdir -p -- "$2" && : >"$2/$3" &&
        if [ $# -gt 5 ]; then printf "%s\n" "$6"; else sha256sum -- "$5"; fi >"$2/$4"' sh "${FAKE_TREE}" "$@"
}
vendor_from() { installed vendor autoload.php .composer-lock.sha256 composer.lock "$@"; }
modules_from() { installed node_modules .package-lock.json .package-lock.sha256 package-lock.json "$@"; }
installs() { printf '%s:%s' "$(grep -c ' composer install ' "${FAKE_DIR}/docker.argv")" "$(grep -c ' npm ci ' "${FAKE_DIR}/docker.argv")"; }
up_runs() { grep -c ' up -d --wait' "${FAKE_DIR}/docker.argv"; }

new_case installs-current
vendor_from && modules_from
run_gate
equals '9 both folders stamped from the current locks: composer:npm installs' "$(installs)" '0:0'
equals '9 and the gate reaches compose up' "$(up_runs)" '1'

new_case vendor-stale
vendor_from 'stale' && modules_from
run_gate
equals '9 vendor/ present but stamped from another lock: composer:npm installs' "$(installs)" '1:0'
equals '9 and the install restamps it' "$(cat "${FAKE_TREE}/vendor/.composer-lock.sha256")" "$(cd "${FAKE_TREE}" && sha256sum -- composer.lock)"

new_case modules-stale
vendor_from && modules_from 'stale'
run_gate
equals '9 node_modules/ present but stamped from another lock: composer:npm installs' "$(installs)" '0:1'
equals '9 and the install restamps it' "$(cat "${FAKE_TREE}/node_modules/.package-lock.sha256")" "$(cd "${FAKE_TREE}" && sha256sum -- package-lock.json)"

new_case vendor-lock-moves
run_gate FAKE_MOVE=composer
equals '9 composer.lock moving during composer install is refused' "$(grep -c 'vendor/ still does not match composer.lock after composer install' "${FAKE_DIR}/out")" '1'
equals '9 before npm ci or compose up' "$(installs):$(up_runs)" '1:0:0'

new_case modules-lock-moves
run_gate FAKE_MOVE=npm
equals '9 package-lock.json moving during npm ci is refused' "$(grep -c 'node_modules/ still does not match package-lock.json after npm ci' "${FAKE_DIR}/out")" '1'
equals '9 before compose up' "$(installs):$(up_runs)" '1:1:0'

new_case vendor-install-fails
vendor_from 'stale' && modules_from
run_gate FAKE_FAIL=composer
equals '9 a failed composer install over a stamped vendor/ stops the gate' "$(installs):$(up_runs)" '1:0:0'
equals '9 and leaves no stamp behind' "$([ -e "${FAKE_TREE}/vendor/.composer-lock.sha256" ] && echo kept || echo removed)" 'removed'

ROOT_ONLY="${WORK}/root-only-1615"
mkdir -m 0700 "${ROOT_ONLY}"
new_case vendor-stamp-link
vendor_from && (cd "${FAKE_TREE}" && sha256sum -- composer.lock) >"${ROOT_ONLY}/stamp" && chmod 0600 "${ROOT_ONLY}/stamp"
as_app ln -sfn -- "${ROOT_ONLY}/stamp" "${FAKE_TREE}/vendor/.composer-lock.sha256"
modules_from
run_gate
equals '9 a stamp linked to a root-only file is not read as root: composer:npm installs' "$(installs)" '1:0'
equals '9 and the root-only file is untouched' "$(cat "${ROOT_ONLY}/stamp")" "$(cd "${FAKE_TREE}" && sha256sum -- composer.lock)"

new_case lock-unreadable
modules_from && as_app sh -c 'mkdir -p -- "$1/vendor" && : >"$1/vendor/autoload.php"' sh "${FAKE_TREE}"
as_app ln -sfn -- "${ROOT_ONLY}/stamp" "${FAKE_TREE}/composer.lock"
run_gate
equals '9 a lock the owner cannot hash never matches a missing stamp: composer installs' "$(installs)" '1:0'

new_case vendor-stamp-endless
vendor_from && as_app ln -sfn -- /dev/zero "${FAKE_TREE}/vendor/.composer-lock.sha256"
modules_from
run_gate timeout 30
equals '9 a stamp with no end is read to its bound and does not match: composer:npm installs' "$(installs)" '1:0'
equals '9 and the gate reaches compose up' "$(up_runs)" '1'

if [ "${fails}" -gt 0 ]; then
    printf '\ne2e-gate-test: %d check(s) failed\n' "${fails}" >&2
    exit 1
fi
printf '\ne2e-gate-test: all checks passed\n'
