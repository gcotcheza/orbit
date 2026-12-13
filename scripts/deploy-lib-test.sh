#!/usr/bin/env bash
# Guards scripts/lib/gate/deploy-lib.sh, lane-work-dir.sh and deploy-mutants.sh's --slot mode.
# docs/DECISIONS.md, deploy-lib-is-not-vendored and gate-work-dir-in-the-lane
#
#   bash scripts/deploy-lib-test.sh <tree>    as root or any other user, over the tree whose scripts/ it judges
#
# The seam cases run as root only: their fixtures commit through the fleet hook as root and
# drop to nobody with runuser. Any other user runs the rest and says the seam cases did not run.
set -uo pipefail

[ $# -eq 1 ] && [ -d "$1/scripts" ] || { printf 'usage: deploy-lib-test.sh <tree with a scripts/ directory>\n' >&2; exit 2; }
TREE="$(cd -- "$1" && pwd -P)"

# shellcheck source=scripts/lib/gate/harness-copy.sh
. "${TREE}/scripts/lib/gate/harness-copy.sh"
WORK="$(mktemp -d)"
trap 'harness_copy_remove "${WORK:?}"' EXIT
chmod 755 "${WORK}"
SCRIPTS="${WORK}/scripts"
harness_copy "${TREE}/scripts" "${SCRIPTS}" || exit 1
# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "${SCRIPTS}/lib/gate/deploy-lib.sh"
LIB_COPY="${WORK}/deploy-lib"
harness_copy "${DEPLOY_LIB}" "${LIB_COPY}" || exit 1
HELPER="${WORK}/deploy-lib.sh"
cp "${SCRIPTS}/lib/gate/deploy-lib.sh" "${HELPER}"
chmod 644 "${HELPER}"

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
        *"$3"*) fail "$1 — [$3] is in:"$'\n'"$2" ;;
        *) pass "$1" ;;
    esac
}

equals() {
    if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi
}

as_nobody() { runuser -u nobody -- "$@"; }

# <user> [VAR=value...] -> stderr, then "<rc> <DEPLOY_LIB>"
ready() {
    local user=$1
    shift
    if [ "${user}" = root ]; then
        env -u DEPLOY_LIB_TEST_CLONE -u DEPLOY_LIB_HARNESS "$@" \
            bash -c '. "$0"; deploy_lib_ready; printf "%s %s\n" "$?" "$DEPLOY_LIB"' "${HELPER}" 2>&1
    else
        as_nobody env -u DEPLOY_LIB_TEST_CLONE -u DEPLOY_LIB_HARNESS "$@" \
            bash -c '. "$0"; deploy_lib_ready; printf "%s %s\n" "$?" "$DEPLOY_LIB"' "${HELPER}" 2>&1
    fi
}

rc_of() { printf '%s\n' "$1" | tail -1 | cut -d' ' -f1; }

if [ "${EUID}" -eq 0 ]; then
    # Every fixture commit runs the fleet pre-commit hook: no commit-tree, no hook-off flag (S1, ES backlog 265).
    fixture_commit() { git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m "$2"; }

    # <kind> same|moved, built once as root and copied per case; moved puts origin/main one commit past HEAD.
    fixture_template() {
        local dir="${WORK}/.template-$1"
        [ -d "${dir}" ] && return 0
        mkdir -p "${dir}/scripts/lib/deploy"
        cp "${LIB_COPY}"/*.sh "${dir}/scripts/lib/deploy/" && chmod u+w "${dir}/scripts/lib/deploy/"*.sh || return 1
        git init -q -b main "${dir}" && git -C "${dir}" add scripts/lib/deploy && fixture_commit "${dir}" one || return 1
        if [ "$1" = moved ]; then
            fixture_commit "${dir}" two && git -C "${dir}" update-ref refs/remotes/origin/main HEAD \
                && git -C "${dir}" update-ref refs/heads/main HEAD~1
        else
            git -C "${dir}" update-ref refs/remotes/origin/main HEAD
        fi
    }

    # <dir> [kind]: a nobody-owned clone the seam can name
    fake_clone() {
        fixture_template "${2:-same}" || { fail "the ${2:-same} fixture did not commit"; return 1; }
        cp -a "${WORK}/.template-${2:-same}" "$1" && chown -R nobody "$1"
    }

    # The route fake_clone commits by is the hook's: a planted token is refused there, unprinted.
    PROBE="${WORK}/.hook-probe"
    PROBE_TOKEN="ghp_$(tr -dc A-Za-z0-9 </dev/urandom | head -c36)"
    git init -q -b main "${PROBE}" && printf 'token=%s\n' "${PROBE_TOKEN}" >"${PROBE}/probe.txt" && git -C "${PROBE}" add probe.txt
    PROBE_OUT="$(fixture_commit "${PROBE}" probe 2>&1)"; PROBE_RC=$?
    [ "${PROBE_RC}" -ne 0 ] && ! git -C "${PROBE}" rev-parse -q --verify HEAD >/dev/null \
        && pass 'fixture_commit runs the fleet hook: a planted token is refused and nothing is committed' \
        || fail "fixture_commit committed a planted token (rc ${PROBE_RC}), so the fixtures skip the hook"
    contains 'and the hook said so' "${PROBE_OUT//${PROBE_TOKEN}/<token>}" 'BLOCKED'
    case "${PROBE_OUT}" in *"${PROBE_TOKEN}"*) fail 'the hook printed the token it caught' ;; *) pass 'the hook did not print the token' ;; esac

    STANDIN="${WORK}/standin"
    mkdir -p "${STANDIN}"
    for f in summary.sh resolve.sh ledger.sh preflight.sh compose.sh; do printf 'true\n' >"${STANDIN}/${f}"; done

    OUT="$(ready root DEPLOY_LIB="${STANDIN}")"
    equals 'an exported DEPLOY_LIB is ignored: the lib is root'"'"'s clone, and it is ready' \
        "$(printf '%s\n' "${OUT}" | tail -1)" "0 ${DEPLOY_LIB_CLONE}/scripts/lib/deploy"

    fake_clone "${WORK}/clone-same"
    fake_clone "${WORK}/clone-moved" moved

    OUT="$(ready nobody DEPLOY_LIB_TEST_CLONE="${WORK}/clone-same")"
    contains 'the test seam outside the harness is refused' "${OUT}" 'REFUSED: DEPLOY_LIB_TEST_CLONE is set'
    equals 'and the refusal is a failure' "$(rc_of "${OUT}")" 1

    OUT="$(ready root DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-same")"
    contains 'root has the test seam refused, harness or not' "${OUT}" 'REFUSED: DEPLOY_LIB_TEST_CLONE is set'
    equals 'and that root refusal is a failure' "$(rc_of "${OUT}")" 1

    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-same")"
    equals 'the harness, unprivileged, reaches a clean clone on its origin/main' \
        "$(printf '%s\n' "${OUT}" | tail -1)" "0 ${WORK}/clone-same/scripts/lib/deploy"

    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-moved")"
    contains 'a clone whose HEAD is not its origin/main is refused' "${OUT}" \
        "REFUSED: the deploy lib is not what a deploy reads: ${WORK}/clone-moved is at"
    equals 'and that refusal is a failure' "$(rc_of "${OUT}")" 1

    mkdir -p "${WORK}/fakebin"
    printf '#!/bin/sh\ncase "$1" in --no-optional-locks) exit 0 ;; esac\necho deadbeef\n' >"${WORK}/fakebin/git"
    chmod 755 "${WORK}/fakebin/git"
    OUT="$(ready nobody PATH="${WORK}/fakebin:${PATH}" DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-moved")"
    contains 'a git first in PATH cannot vouch for a clone off its origin/main' "${OUT}" \
        "REFUSED: the deploy lib is not what a deploy reads: ${WORK}/clone-moved is at"

    mkdir -p "${WORK}/nogit/scripts/lib"
    cp -r "${WORK}/clone-same/scripts/lib/deploy" "${WORK}/nogit/scripts/lib/"
    chown -R nobody "${WORK}/nogit"
    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/nogit")"
    contains 'a clone with no .git is refused' "${OUT}" \
        "REFUSED: the deploy lib is not what a deploy reads: ${WORK}/nogit is at nothing"
    equals 'and the no-.git refusal is a failure' "$(rc_of "${OUT}")" 1

    fake_clone "${WORK}/clone-modified"
    printf '# local edit\n' >>"${WORK}/clone-modified/scripts/lib/deploy/preflight.sh"
    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-modified")"
    contains 'a lib with a modified tracked file is refused' "${OUT}" \
        "REFUSED: the deploy lib in ${WORK}/clone-modified differs from its origin/main"
    equals 'and the modified-lib refusal is a failure' "$(rc_of "${OUT}")" 1

    fake_clone "${WORK}/clone-untracked"
    printf 'true\n' >"${WORK}/clone-untracked/scripts/lib/deploy/extra.sh"
    chown nobody "${WORK}/clone-untracked/scripts/lib/deploy/extra.sh"
    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-untracked")"
    contains 'a lib with an untracked file is refused' "${OUT}" \
        "REFUSED: the deploy lib in ${WORK}/clone-untracked differs from its origin/main"
    equals 'and the untracked-lib refusal is a failure' "$(rc_of "${OUT}")" 1

    fake_clone "${WORK}/clone-badindex"
    printf 'not an index\n' >"${WORK}/clone-badindex/.git/index"
    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-badindex")"
    contains 'a git status that fails is refused' "${OUT}" "REFUSED: git status failed in ${WORK}/clone-badindex"
    equals 'and the failed-status refusal is a failure' "$(rc_of "${OUT}")" 1

    fake_clone "${WORK}/clone-nocompose"
    rm -f "${WORK}/clone-nocompose/scripts/lib/deploy/compose.sh"
    OUT="$(ready nobody DEPLOY_LIB_HARNESS=deploy-lib-test DEPLOY_LIB_TEST_CLONE="${WORK}/clone-nocompose")"
    contains 'a lib missing compose.sh, which deploy.sh sources, is refused' "${OUT}" \
        "The deploy lib is not here: ${WORK}/clone-nocompose/scripts/lib/deploy/compose.sh is missing or empty"
    equals 'and the missing-file refusal is a failure' "$(rc_of "${OUT}")" 1
else
    printf 'not run as %s: the seam cases, which need root to commit their fixtures and drop to nobody\n' "$(id -un)"
fi

# The gates ask deploy_lib_ready before they source the ledger, and from DEPLOY_LIB only.
for script in check.sh e2e.sh; do
    TEXT="$(cat "${SCRIPTS}/${script}")"
    ORDER="$(awk '/^ *deploy_lib_ready \|\|/ && !r { r = NR } /^ *\. "\$\{?DEPLOY_LIB\}?\/ledger\.sh"$/ && !l { l = NR } END { print (r && l && r < l) ? "ready-first" : "r=" r " l=" l }' "${SCRIPTS}/${script}")"
    equals "${script} asks deploy_lib_ready before it sources the ledger" "${ORDER}" ready-first
    case "${TEXT}" in
        *'lib/deploy/ledger.sh"'*) fail "${script} still sources a vendored lib/deploy/ledger.sh" ;;
        *) pass "${script} sources no vendored ledger" ;;
    esac
done

# Card 717: the run's sha is armed before any build, test or check runs.
for script in check.sh e2e.sh; do
    ARMED="$(awk '
        /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{.*\} *$/ { next }
        /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{ *$/ { infn = 1; next }
        infn && /^\}/ { infn = 0; next }
        infn || /^[[:space:]]*#/ { next }
        /^[[:space:]]*gate_ledger_arm[[:space:]]*$/ { armed = NR; exit }
        { line = $0; gsub(/"[^"]*"|\047[^\047]*\047/, "", line) }
        line ~ /docker|compose|npm|composer|playwright|tee |grep |bash |mktemp|php_step|node_step|^step / && !first { first = NR ": " $0 }
        END { if (!armed) print "no gate_ledger_arm"; else if (first) print "line " first " runs before the arm"; else print "armed-first" }
    ' "${SCRIPTS}/${script}")"
    equals "${script} arms the ledger before any step" "${ARMED}" armed-first
done

ORDER="$(awk '/^deploy_lib_ready \|\| \{.*exit 2; \}$/ && !r { r = NR } /^\. "\$DEPLOY_LIB\// && !l { l = NR } END { print (r && l && r < l) ? "ready-first" : "r=" r " l=" l }' "${SCRIPTS}/deploy.sh")"
equals 'deploy.sh asks deploy_lib_ready before it sources the lib' "${ORDER}" ready-first

equals 'no vendored copy of the lib is back in this repository' \
    "$([ -e "${SCRIPTS}/lib/deploy" ] && echo present || echo absent)" absent

# fleet-deploy refuses a service key off the lib's compose allowlist (cap_add, network_mode among them).
ALLOWED="$(sed -n 's/.*(keys\[\] | fleet_off(\[\([^]]*\)\]) | "A\\t\\(\$s)\\t\\(\.)").*/\1/p' "${LIB_COPY}/compose.sh" | tr -d ' "' | tr ',' '\n' | sort)"
case $'\n'"${ALLOWED}"$'\n' in
    *$'\nuser\n'*) pass 'the lib'"'"'s compose allowlist was read, and it lists user' ;;
    *) fail "the lib's compose allowlist was not read from ${LIB_COPY}/compose.sh: [${ALLOWED}]" ;;
esac
OFF_LIST="$(python3 -I -c '
import sys, yaml
allowed = set(sys.argv[2].split())
for name, service in (yaml.safe_load(open(sys.argv[1])) or {}).get("services", {}).items():
    for key in sorted(set(service) - allowed):
        print(name + ": " + key)
' "${TREE}/docker-compose.yml" "${ALLOWED}" 2>&1)" || OFF_LIST="the compose file could not be read: ${OFF_LIST}"
equals 'every service key in docker-compose.yml is on root'"'"'s compose allowlist' "${OFF_LIST}" ''

# deploy-mutants.sh's --slot runs the mutant_slot its run_slots starts; the stand-in lib is a worker that exits 7.
SLOT="${WORK}/slot"
mkdir -p "${SLOT}/scripts/lib/gate" "${SLOT}/runs"
cp "${SCRIPTS}/deploy-mutants.sh" "${SLOT}/scripts/"
printf 'printf "fake worker %%s\\n" "$*"; exit 7\n' >"${SLOT}/scripts/lib/gate/deploy-lib.sh"
bash -- "${SLOT}/scripts/deploy-mutants.sh" --slot 3 "${SLOT}/runs"
equals 'deploy-mutants.sh --slot exits 0 once its worker has run' "$?" 0
equals 'and leaves the worker'"'"'s exit status in <n>.rc' "$(cat "${SLOT}/runs/3.rc" 2>&1)" 7
equals 'and its output in <n>.out, handed the case map beside it' "$(cat "${SLOT}/runs/3.out" 2>&1)" "fake worker --worker 3 ${SLOT}/runs/case-map"
printf 'earlier\n' >"${SLOT}/runs/3.out"
bash -- "${SLOT}/scripts/deploy-mutants.sh" --slot 3 "${SLOT}/runs"
equals 'a slot whose <n>.rc already exists is refused' "$?" 1
equals 'and that refused slot runs no worker' "$(cat "${SLOT}/runs/3.out")" earlier
equals 'deploy-mutants.sh starts each slot as its own mutant_slot, through run_slots' \
    "$(grep -cxF 'run_slots "${JOBS}" "${n}" mutant_slot "${WORK}"' "${SCRIPTS}/deploy-mutants.sh")" 1
equals 'and carries no inline sh program, nor xargs' \
    "$(grep -cE '(^|[^[:alnum:]_])sh -c' "${SCRIPTS}/deploy-mutants.sh"):$(grep -c xargs "${SCRIPTS}/deploy-mutants.sh")" 0:0

# Card 1320: gate_lane_work_dir puts a work dir beside its tree and refuses the scratch root itself.
SCRATCH="$(cd -- "${WORK}" && pwd -P)/scratch"
LANE_TREE="${SCRATCH}/lane/repo"
mkdir -p "${LANE_TREE}/scripts/lib/gate" "${SCRATCH}/loose" "${WORK}/fake-bin"
ln -s "${SCRATCH}/lane" "${WORK}/lane-link"
ln -s "${SCRATCH}" "${WORK}/scratch-link"
work_dir() { # <scratch root> <tree> -> stdout and stderr, then "rc=<rc>"
    bash -c '. "$0"; GATE_SCRATCH_ROOT=$1; gate_lane_work_dir "$2" orbit-probe' \
        "${SCRIPTS}/lib/gate/lane-work-dir.sh" "$1" "$2" 2>&1
    printf 'rc=%s' "$?"
}
out="$(work_dir "${SCRATCH}" "${LANE_TREE}")"
made="${out%%$'\n'*}"
equals 'a tree in a lane gets its work dir in that lane' "$(dirname -- "${made}"):${out##*$'\n'}" "${SCRATCH}/lane:rc=0"
equals 'and it is its runner'"'"'s 700 orbit-probe dir' "$(stat -c '%U %a' -- "${made}" 2>&1) ${made##*/}" "$(id -un) 700 orbit-probe.${made##*.}"
out="$(work_dir "${SCRATCH}" "${SCRATCH}/loose")"
contains 'a tree directly in the scratch root is refused' "${out}" "REFUSED: ${SCRATCH}/loose sits directly in the shared scratch root ${SCRATCH}"
equals 'and that refusal exits 1 and makes nothing' "${out##*$'\n'}:$(find "${SCRATCH}" -maxdepth 1 -name 'orbit-probe.*' | wc -l)" 'rc=1:0'
out="$(work_dir "${SCRATCH}" "${WORK}/lane-link/repo")"
equals 'a symlinked tree resolves to its real lane' "$(dirname -- "${out%%$'\n'*}"):${out##*$'\n'}" "${SCRATCH}/lane:rc=0"
contains 'a tree reached through a symlinked scratch root is refused' \
    "$(work_dir "${SCRATCH}" "${WORK}/scratch-link/loose")" 'REFUSED:'
contains 'and so is a scratch root named through a symlink' \
    "$(work_dir "${WORK}/scratch-link" "${SCRATCH}/loose")" 'REFUSED:'

# Each caller asks the helper; a fake mktemp records where it was asked and stops the script there.
cp "${SCRIPTS}/deploy-mutants.sh" "${SCRIPTS}/e2e-gate-test.sh" "${LANE_TREE}/scripts/"
cp "${SCRIPTS}/lib/gate/lane-work-dir.sh" "${SCRIPTS}/lib/gate/harness-copy.sh" "${SCRIPTS}/lib/gate/test-root.sh" "${LANE_TREE}/scripts/lib/gate/"
mkdir -p "${LANE_TREE}/scripts/test-bin" && cp -r "${SCRIPTS}/test-bin/e2e-gate" "${SCRIPTS}/test-bin/e2e-gate-installers" "${LANE_TREE}/scripts/test-bin/"
printf 'DEPLOY_LIB=%s/no-lib\ndeploy_lib_ready() { :; }\n' "${WORK}" >"${LANE_TREE}/scripts/lib/gate/deploy-lib.sh"
: >"${LANE_TREE}/scripts/lib/gate/run-capped.sh"
: >"${LANE_TREE}/scripts/lib/gate/mutant-verdict.sh"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\nexit 1\n' "${WORK}/mktemp.argv" >"${WORK}/fake-bin/mktemp"
chmod 755 "${WORK}/fake-bin/mktemp"
for harness in deploy-mutants e2e-gate-test; do
    if [ "${harness}" = e2e-gate-test ] && [ "${EUID}" -ne 0 ]; then
        printf 'not run as %s: e2e-gate-test.sh refuses any user but root before it makes its work dir\n' "$(id -un)"
        continue
    fi
    : >"${WORK}/mktemp.argv"
    env PATH="${WORK}/fake-bin:${PATH}" bash -- "${LANE_TREE}/scripts/${harness}.sh" >/dev/null 2>&1
    equals "${harness}.sh makes its work dir in the tree's lane" \
        "$(cat "${WORK}/mktemp.argv")" "-d ${SCRATCH}/lane/orbit-${harness}.XXXXXXXX"
done

if [ "${fails}" -ne 0 ]; then
    printf '\ndeploy-lib-test: %s check(s) failed\n' "${fails}" >&2
    exit 1
fi
printf '\ndeploy-lib-test: all checks passed\n'
