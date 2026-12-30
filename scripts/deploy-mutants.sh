#!/usr/bin/env bash
# Every guard in scripts/deploy-test.sh, proved able to go red: each mutant
# breaks one thing in a copy of scripts/ and the checks named must fail.
#
#   scripts/deploy-mutants.sh
#
# A verify.sh mutation is run against scripts/verify-test.sh, a check.sh one against
# scripts/check-test.sh, a guards-lib or guards_mutant one against scripts/deploy-test-guards-test.sh,
# a deploy-lib.sh one against scripts/deploy-lib-test.sh; everything else against
# scripts/deploy-test.sh, which fakes verify.sh out entirely.
#
# It never reads /var/www/orbit, never runs docker and never runs gh. It runs as
# root, because scripts/deploy-test.sh does: every copy lives in a root 700 directory
# beside this tree, in its lane, never loose in the shared scratch root, and is taken
# from one sealed copy of scripts/ and of the lib (lib/gate/harness-copy.sh).
#
# `--worker <n> <map>` runs mutation n alone, exiting 0 only if it was caught and 3 if the run must stop; mutant_slot runs it
# into <dir>/<n>.out and <dir>/<n>.rc, run_slots starts the parent's slots, and `--slot <n> <dir>` runs one slot.
# docs/DECISIONS.md, the-mutant-harness-is-a-gate-step
# shellcheck disable=SC2016  # every mutation below is sed source, not shell
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SELF="${SCRIPT_DIR}/${BASH_SOURCE[0]##*/}"
mutant_slot() { # <n> <work dir>
    [ -e "$2/$1.rc" ] && return 1
    # fd 3 is this run's own output, where a worker prints its TIME line as it finishes.
    bash -- "${SELF}" --worker "$1" "$2/case-map" 3>&1 >"$2/$1.out" 2>&1
    local rc=$?
    printf %s "${rc}" >"$2/$1.rc"
    # A worker's MUTANT_STOP (lib/gate/mutant-verdict.sh) becomes 255, which tells run_slots to start no further slot.
    [ "${rc}" -eq 3 ] && return 255
    return 0
}
# Runs `<cmd> <i> <args>` for i = 1..<count> in the background, <jobs> at a time, and none after one returns 255.
# Returns 255 after that stop, else 1 if any slot returned non-zero, else 0.
run_slots() { # <jobs> <count> <cmd> [args...]
    local jobs=$1 count=$2 cmd=$3 i=1 running=0 rc worst=0
    shift 3
    while :; do
        while [ "${worst}" -ne 255 ] && [ "${i}" -le "${count}" ] && [ "${running}" -lt "${jobs}" ]; do
            "${cmd}" "${i}" "$@" &
            i=$((i + 1)) running=$((running + 1))
        done
        [ "${running}" -eq 0 ] && return "${worst}"
        wait -n
        rc=$?
        running=$((running - 1))
        if [ "${rc}" -eq 255 ]; then worst=255; elif [ "${rc}" -ne 0 ] && [ "${worst}" -eq 0 ]; then worst=1; fi
    done
}
if [ "${1-}" = '--slot' ]; then
    if [ $# -ne 3 ] || [ -z "$2" ] || [ -n "${2//[0-9]/}" ] || [ ! -d "$3" ]; then
        printf 'usage: %s --slot <n> <work dir>\n' "${0##*/}" >&2
        exit 2
    fi
    mutant_slot "$2" "$3"
    exit $?
fi
# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "${SCRIPT_DIR}/lib/gate/deploy-lib.sh"
deploy_lib_ready || exit 1
# shellcheck source=scripts/lib/gate/run-capped.sh
. "${SCRIPT_DIR}/lib/gate/run-capped.sh"
# shellcheck source=scripts/lib/gate/mutant-verdict.sh
. "${SCRIPT_DIR}/lib/gate/mutant-verdict.sh"
# shellcheck source=scripts/lib/gate/deploy-test-guards.sh
. "${SCRIPT_DIR}/lib/gate/deploy-test-guards.sh"
# shellcheck source=scripts/lib/gate/lane-work-dir.sh
. "${SCRIPT_DIR}/lib/gate/lane-work-dir.sh"
# shellcheck source=scripts/lib/gate/harness-copy.sh
. "${SCRIPT_DIR}/lib/gate/harness-copy.sh"
# shellcheck source=scripts/lib/gate/check-filter.sh
. "${SCRIPT_DIR}/lib/gate/check-filter.sh"
# A TERM reaches this shell and its harness at once; the harness is stopped first, or its writes refill the dir being removed.
HARNESS_PID=''
WORK=''
trap 'run_capped_drop "${HARNESS_PID}" "${WORK}"' EXIT
WORK="$(gate_lane_work_dir "${SCRIPT_DIR}/.." orbit-deploy-mutants)" || exit 1
PRISTINE="${WORK}/pristine"
PRISTINE_LIB="${WORK}/pristine-lib"
PRISTINE_RUNBOOK="${WORK}/pristine-runbook"
harness_copy "${SCRIPT_DIR}" "${PRISTINE}" && harness_copy "${DEPLOY_LIB}" "${PRISTINE_LIB}" || exit 1
harness_copy "${SCRIPT_DIR%/*}/.claude/commands" "${PRISTINE_RUNBOOK}" || exit 1
HARNESS_TIMEOUT=600
missed=0
n=0
ran=0
ONLY=''
CASE_MAP="${WORK}/case-map"

if [ $# -gt 0 ]; then
    if [ "$1" = '--worker' ] && [ $# -eq 3 ] && [ -n "$2" ] && [ -z "${2//[0-9]/}" ] && [ -s "$3" ]; then
        ONLY=$2 CASE_MAP=$3
    else
        printf 'usage: %s [--worker <n> <case map>]\n' "${0##*/}" >&2
        exit 2
    fi
fi

# deploy-test.sh holds one lock over its one root, so a second suite at once would only wait.
JOBS=1

mutant() {
    n=$((n + 1))
    if [ -z "${ONLY}" ] && [ "$(mutant_harness "$2")" = deploy-test.sh ]; then
        printf '%s\n' "${@:4}" >"${WORK}/expects-${n}"
    fi
    [ "${ONLY}" = "${n}" ] || return 0
    ran=$((ran + 1))
    local t0=${SECONDS}
    run_mutant "$@"
    { true >&3; } 2>/dev/null && printf 'TIME %s %ss %s\n' "${n}" "$((SECONDS - t0))" "$1" >&3
}

# A deploy-test.sh or deny-control mutant whose red shows in scripts/deploy-test-guards-test.sh, which reads it.
guards_mutant() { GUARDS_HARNESS=1 mutant "$@"; }
# A check.sh mutant whose red shows in scripts/deploy-test.sh, which reads check.sh's ledger lines.
deploy_test_mutant() { DEPLOY_TEST_HARNESS=1 mutant "$@"; }

run_mutant() {
    local name=$1 target=$2 expr=$3 rc dir harness log pid watcher started why
    local -a harness_args=()
    shift 3
    mutant_root_absent /srv/deploy-test/orbit /srv/deploy-test/orbit.lock "before mutation ${n}, ${name}" || exit "${MUTANT_STOP}"
    dir="${WORK}/${n}"
    mkdir -p "${dir}"
    cp -r "${PRISTINE}" "${dir}/scripts" && chmod -R u+w "${dir}/scripts" || exit "${MUTANT_STOP}"
    # verify-test.sh reads the runbook beside its own scripts/, never from the environment.
    mkdir -p "${dir}/.claude" && cp -r "${PRISTINE_RUNBOOK}" "${dir}/.claude/commands" || exit "${MUTANT_STOP}"
    harness="${dir}/scripts/$(mutant_harness "${target}")"
    case ${harness##*/} in
        deploy-lib-test.sh | check-test.sh) harness_args=("${dir}") ;;
        *)
            # Laid where fleet-deploy lays it, so a mutant can break the lib there.
            mkdir -p "${dir}/scripts/lib/deploy"
            cp "${PRISTINE_LIB}"/*.sh "${dir}/scripts/lib/deploy/" && chmod u+w "${dir}/scripts/lib/deploy/"*.sh || exit "${MUTANT_STOP}"
            ;;
    esac
    sed -i "${expr}" "${dir}/scripts/${target}" || { printf 'BROKEN %s: sed failed\n' "${name}"; missed=$((missed + 1)); return; }
    # A sed that matched nothing leaves the guard intact, so the harness passes
    # while testing nothing. docs/DECISIONS.md, the-mutant-harness-is-a-gate-step
    if cmp -s "${PRISTINE}/${target}" "${dir}/scripts/${target}" \
        || { [ ! -e "${PRISTINE}/${target}" ] && cmp -s "${PRISTINE_LIB}/${target#lib/deploy/}" "${dir}/scripts/${target}"; } \
        || cmp -s "${PRISTINE_RUNBOOK}/${target#../.claude/commands/}" "${dir}/scripts/${target}"; then
        printf 'BROKEN %s: the mutation changed nothing in %s\n' "${name}" "${target}"
        missed=$((missed + 1))
        return
    fi
    if [ "${harness##*/}" = deploy-test.sh ]; then
        printf '%s\n' "$@" >"${dir}/expects"
        if why="$(cf_cases_for "${dir}/expects" "${CASE_MAP}" 2>&1 >/dev/null)"; then
            harness_args=(--checks "${dir}/expects" --map "${CASE_MAP}")
        else
            printf 'UNFILTERED %s: every case runs, as %s\n' "${name}" "${why#check-filter: REFUSED: }"
        fi
    fi
    # Nothing after the last expected red is read, so the harness is stopped there;
    # TMPDIR keeps what a stopped one leaves inside this mutant's copy.
    log="${dir}/harness.out"
    mkdir -p "${dir}/tmp"
    : >"${log}"
    started=${SECONDS}
    # setsid: stopping the harness must take the deploy it is running with it,
    # or an orphan writes into a directory this script is already removing.
    TMPDIR="${dir}/tmp" DEPLOY_MD="${dir}/.claude/commands/deploy.md" \
        run_capped "${HARNESS_TIMEOUT}" bash -- "${harness}" "${harness_args[@]}" >"${log}" 2>&1 3>&- &
    pid=$!
    HARNESS_PID=${pid}
    (
        while kill -0 "${pid}" 2>/dev/null; do
            all_red "${log}" "$@" && { run_capped_stop "${pid}"; break; }
            sleep 0.3
        done
    ) &
    watcher=$!
    wait "${pid}"
    rc=$?
    HARNESS_PID=''
    kill "${watcher}" 2>/dev/null
    wait "${watcher}" 2>/dev/null
    # A KILLed harness never runs its own wipe, so this one runs whatever rc it returned.
    dt_wipe_left_root /srv/deploy-test /srv/deploy-test/orbit /srv/deploy-test/orbit.lock
    mutant_root_absent /srv/deploy-test/orbit /srv/deploy-test/orbit.lock "after mutation ${n}, ${name}$(mutant_run_end "${rc}" "$((SECONDS - started))")" \
        || { mutant_left_root_log "${log}"; exit "${MUTANT_STOP}"; }
    if run_capped_timed_out "${rc}" && ! all_red "${log}" "$@"; then
        printf 'BROKEN %s: timed out after %ss\n' "${name}" "${HARNESS_TIMEOUT}"
        missed=$((missed + 1))
        return
    fi
    mutant_verdict "${name}" "${log}" "${rc}" "$@"
    case $? in
        0) ;;
        1) missed=$((missed + 1)) ;;
        *) exit "${MUTANT_STOP}" ;;
    esac
}

mutant 'resolve accepts an unmerged PR' lib/deploy/resolve.sh \
    's/\[ "\$state" = MERGED \]/[ "$state" != MERGEDX ]/' \
    'an unmerged PR is refused'
mutant 'resolve stops comparing the tip' lib/deploy/resolve.sh \
    's/\[ "\$tip" = "\$MERGE_SHA" \]/true/' \
    'a merge behind the tip is refused'
mutant 'resolve stops comparing the trees' lib/deploy/resolve.sh \
    's/if deploy_git_or_refuse \$GIT diff --quiet "\$HEAD_SHA" "\$MERGE_SHA"; then/if true; then/' \
    'a merge tree that is not the head tree names the merge as the commit to gate' \
    'and a green head does not deploy a merge the ledger never saw' \
    'an ungated merge builds nothing' \
    'a gated merge commit deploys'
mutant 'the merge commit is announced as a head' lib/deploy/resolve.sh \
    "s/GATE_WHAT='merge'/GATE_WHAT='head'/" \
    'and the recipe says it is the merge that wants gating' \
    'and DONE says the merge was the commit that was gated'
mutant 'the differing-tree line stops naming the merge' lib/deploy/resolve.sh \
    's/so the merge commit itself is what must be gated/so re-gate/' \
    'a merge tree that is not the head tree names the merge as the commit to gate'
mutant 'gated reads the branch head, not the commit that was gated' lib/deploy/ledger.sh \
    's/awk -v sha="\$sha"/awk -v sha="$HEAD_SHA"/' \
    'a gated merge commit deploys' \
    'and the ledger read is the merge commit, not the branch head'
mutant 'the summary never says which commit was gated' lib/deploy/ledger.sh \
    's/GATED="\${ci_by:+\$ci_by + e2e }ledger \$what \${sha:0:7}\${bytree:+, by identical tree: \$bytree}"/GATED=ledger/' \
    'and DONE says the merge was the commit that was gated' \
    'and DONE says the head was the commit that was gated'
mutant 'the recipe sends the operator to the branch head' deploy.sh \
    's/worktree add \$wt \$GATE_SHA/worktree add $wt $HEAD_SHA/' \
    'and the recipe names the merge commit' \
    'never the branch head, gating which would change nothing'
mutant 'gated stops reading the ledger' lib/deploy/ledger.sh \
    's/^gated() {/gated() { GATED=ledger; return 0;/' \
    'a missing ledger is refused' 'a head absent from the ledger is refused' 'ci without e2e is refused'
mutant 'by hand stops saying so' lib/deploy/ledger.sh \
    's/ over the verdict above — transition/ — transition/' \
    '--gated-by-hand says so out loud'
mutant 'a dirty tree is recorded' lib/deploy/ledger.sh \
    '/^        return 2$/d' \
    'a dirty tree writes no row'
mutant 'the suite runs as anyone' deploy-test.sh \
    '/^\[ "\$(id -u)" -eq 0 \] ||/d' \
    'a run as anyone but root refuses in one line'
mutant 'the suite quietly ignores a caller'"'"'s DEPLOY_SH' deploy-test.sh \
    '/^\[ -z "\${DEPLOY_SH+x}/d' \
    "a caller's DEPLOY_SH is refused, never quietly ignored"
mutant 'the suite runs in a root others can write' deploy-test.sh \
    's|^mkdir -m 0700 /srv/deploy-test/orbit |mkdir -m 0777 /srv/deploy-test/orbit |' \
    '/srv/deploy-test/orbit is not a real directory, root-owned and mode 0700'
mutant 'a case whose scripts/ the app user owns is run' deploy-test.sh \
    's|^    chmod -R go-w "\${CASE}/scripts" "\${CASE}/bin"$|&\n    /usr/bin/chown -R 65534 "${CASE}/scripts"|' \
    'REFUSED: root runs nothing another uid owns or can write'
mutant 'the run guard lets a case another uid can write through' deploy-test.sh \
    '/^    \[ -z "\${bad}" \] || { fail "REFUSED: root runs nothing/d' \
    'a case holding a file another uid owns is refused before root runs anything in it'
mutant 'a run line runs another case'"'"'s deploy.sh' deploy-test.sh \
    's|/bin/bash /srv/deploy-test/orbit/usage/scripts/deploy.sh|/bin/bash /srv/deploy-test/orbit/deploy/scripts/deploy.sh|' \
    "a run line names another case's directory"
mutant 'a case the list does not name is laid' deploy-test-cases.txt \
    '/^usage$/d' \
    'the cases laid here and those scripts/deploy-test-cases.txt lists differ'
mutant 'the docker fake runs an exec naming no service' test-bin/deploy/docker \
    "/^            \*) printf 'no such service: /d" \
    'the docker fake refuses an exec naming no service, as compose does'
mutant 'a root dir of any owner or mode passes' lib/gate/deploy-test-guards.sh \
    's/ \&\& \[ "\$(\/usr\/bin\/stat -c .%u %a. -- "\$1")" = "0 \$2" \]$//' \
    'a directory another uid owns is not root'"'"'s' 'a root directory of another mode is not the one asked for' \
    'a link to a root directory is not one'
mutant 'a file another uid owns passes the run guard' lib/gate/deploy-test-guards.sh \
    's/! -user 0 -o //' \
    'a file another uid owns is named'
mutant 'a group-writable file passes the run guard' lib/gate/deploy-test-guards.sh \
    's/ -o -perm \/022//' \
    'a world-writable root directory is named'
mutant 'the call-site check never names a mismatch' lib/gate/deploy-test-guards.sh \
    '/if (seg != cur) printf/d' \
    'a run line under another case is named'
mutant 'the case-list check never names a difference' lib/gate/deploy-test-guards.sh \
    's/| grep -E .\^\[<>\]./| grep -E "^@@"/' \
    'a case the list does not name is named'
mutant 'the run guard runs a case whose program seams are unsafe' deploy-test.sh \
    '/^    \[ "\${bad}" = end \] || { fail "REFUSED: a program seam is unsafe/d' \
    'a case whose fakes sit where others can write is refused before root runs anything in it'
for seam in GIT GIT_AS GH HEAVY DOCKER GPG CLOCK MIRROR_GIT; do
    mutant "deploy_env leaves DEPLOY_${seam} unset" deploy-test.sh \
        "s/^        DEPLOY_${seam}=/        DEPLOY_${seam}_GONE=/" \
        'REFUSED: a program seam is unsafe'
done
mutant 'an unset seam passes the seam check' lib/gate/deploy-test-guards.sh \
    "/'') printf '%s is unset/d" \
    'an unset seam is named'
mutant 'a seam run by bare name passes the seam check' lib/gate/deploy-test-guards.sh \
    "/\*) printf '%s runs %s, not an absolute path/d" \
    'a seam run by bare name is named'
mutant 'a seam in a dir others can write passes the seam check' lib/gate/deploy-test-guards.sh \
    's/ -o -perm \/022 \\) -print 2>&1)" \]; then$/ \\) -print 2>\&1)" ]; then/' \
    'a seam in a dir others can write is named'
mutant 'a seam in a dir another uid owns passes the seam check' lib/gate/deploy-test-guards.sh \
    's/-maxdepth 0 \\( ! -user 0 -o /-maxdepth 0 \\( /' \
    'a seam in a dir another uid owns is named'
mutant 'a seam whose program file another uid owns passes the seam check' lib/gate/deploy-test-guards.sh \
    's/if dt_present "\${prog}" \&\& \[ -n "\$(dt_not_roots_alone "\${prog}")" \]; then/if false; then/' \
    'a seam whose program file another uid owns is named'
mutant 'the seam check ignores the seams its caller names' lib/gate/deploy-test-guards.sh \
    's/^    \[ \$# -gt 0 \] || set -- /    set -- /' \
    'a seam the caller names is checked, and only it'
mutant 'a dangling link is not present' lib/gate/deploy-test-guards.sh \
    's/\[ -e "\$1" \] || \[ -L "\$1" \]/[ -e "$1" ]/' \
    'a dangling link is present'
guards_mutant 'the ledger writer runs git by bare name' deploy-test.sh \
    's/^GATE_LEDGER_GIT="\/usr\/bin\/git -C /GATE_LEDGER_GIT="git -C /' \
    'the ledger writer'"'"'s GATE_LEDGER_GIT, as deploy-test.sh sets it, passes the seam check'
guards_mutant 'the classifier seam runs git by bare name' deploy-test.sh \
    's/^DOCS_ONLY_GIT="\/usr\/bin\/git -C /DOCS_ONLY_GIT="git -C /' \
    'the classifier case'"'"'s DOCS_ONLY_GIT, as deploy-test.sh sets it, passes the seam check'
guards_mutant 'GATE_LEDGER_GIT goes unchecked before ledger.sh is sourced' deploy-test.sh \
    '/^seams_ready GATE_LEDGER_GIT$/d' \
    'deploy-test.sh checks the case and GATE_LEDGER_GIT before it sources ledger.sh'
guards_mutant 'the ledger-writer case goes unchecked before ledger.sh is sourced' deploy-test.sh \
    '/^fixture ledger-writer$/{n;/^deploy_ready$/d}' \
    'deploy-test.sh checks the case and GATE_LEDGER_GIT before it sources ledger.sh'
guards_mutant 'DOCS_ONLY_GIT goes unchecked before the classifier runs' deploy-test.sh \
    '/^seams_ready DOCS_ONLY_GIT$/d' \
    'deploy-test.sh checks the case and DOCS_ONLY_GIT before the classifier runs'
guards_mutant 'a lock held past the wait is not refused' deploy-test.sh \
    's/^    flock -w 900 9 || refuse .*$/    flock -w 900 9 || :/' \
    'a lock held past the wait is refused, naming the holder file'
guards_mutant 'the lock is not waited for' deploy-test.sh \
    's/^    flock -w 900 9 ||/    flock -n 9 ||/' \
    'and the wait is 900 s on the lock fd, noting no holder'
guards_mutant 'the lock refusal stops naming the holder file' deploy-test.sh \
    's/; \/srv\/deploy-test\/orbit\.holder names it//' \
    'a lock held past the wait is refused, naming the holder file'
guards_mutant 'a root an earlier run left is not refused' deploy-test.sh \
    's/^    if dt_present \/srv\/deploy-test\/orbit; then$/    if false; then/' \
    'a root an earlier run left is refused, naming the recovery'
guards_mutant 'the deny-control differs refusal loses its recovery' deploy-test.sh \
    's/: read both with `cmp .*, and the next run lays it again//' \
    'a target that differs from the committed copy is refused, naming the recovery'
guards_mutant 'the deny control runs the target by its file name again' deploy-test-deny-control.sh \
    's#^timeout 60 /bin/bash /dev/fd/3 211 3< /srv/deploy-test/deny-control/orbit-target.sh$#/bin/bash /srv/deploy-test/deny-control/orbit-target.sh#' \
    'the deny control names its target only in the two prechecks and the one fd 3 call' \
    'the deny control reads /dev/fd/ once, in its one call' \
    'the deny control never runs its target by the file name, and the target exits 1'
guards_mutant 'the deny control retries the fd 3 call' deploy-test-deny-control.sh \
    's#^timeout 60 /bin/bash /dev/fd/3 211 3< /srv/deploy-test/deny-control/orbit-target.sh$#&\n    timeout 60 /bin/bash /dev/fd/3 211 3< /srv/deploy-test/deny-control/orbit-target.sh#' \
    'the deny control names its target only in the two prechecks and the one fd 3 call' \
    'the deny control reads /dev/fd/ once, in its one call'
guards_mutant 'the deny control runs the target file directly' deploy-test-deny-control.sh \
    's#^timeout 60 /bin/bash /dev/fd/3 211 3< \(/srv/deploy-test/deny-control/orbit-target.sh\)$#timeout 60 \1 211#' \
    'the deny control names its target only in the two prechecks and the one fd 3 call' \
    'the deny control reads /dev/fd/ once, in its one call' \
    'the deny control never runs its target by the file name, and the target exits 1'
guards_mutant 'the deny control loses its absent-target check' deploy-test-deny-control.sh \
    '/^\[ -f \/srv\/deploy-test\/deny-control\/orbit-target.sh \] ||/d' \
    'a deny control whose target is absent says so (4), neither ran nor refused'
guards_mutant 'the deny control loses its differs check' deploy-test-deny-control.sh \
    '/^\/usr\/bin\/cmp -s -- /d' \
    'a deny control whose laid target differs from the committed copy says so (4)'
guards_mutant 'the deny control compares the target with itself' deploy-test-deny-control.sh \
    's#^/usr/bin/cmp -s -- "\${SCRIPT_DIR}/test-bin/deny-control/target.sh" #/usr/bin/cmp -s -- /srv/deploy-test/deny-control/orbit-target.sh #' \
    'the deny control compares the target with the committed copy beside it'
guards_mutant 'the deny control loses its cannot-compare arm' deploy-test-deny-control.sh \
    "/^    \*) printf 'deploy-test-deny-control: cannot compare: /d" \
    'a deny control with no committed copy beside it cannot compare (4)'
guards_mutant 'the deny control reads a target run as another code' deploy-test-deny-control.sh \
    "s/^    1) printf 'deploy-test-deny-control: target ran/    97) printf 'deploy-test-deny-control: target ran/" \
    'a deny control whose target ran says the guard did NOT refuse (3)'
guards_mutant 'the deny control quotes the GREEN refusal again' deploy-test-deny-control.sh \
    's#; no reason, or one saying unreadable, is RED# (Refused: /dev/fd/3 runs a script from fd 3, which this guard does not follow)&#' \
    'the deny control quotes none of the GREEN refusal, so its own output never reads as one'
mutant 'the wipe stops checking its parent' lib/gate/deploy-test-guards.sh \
    's/^    if ! dt_dir_is_roots "\$1" 755 || ! dt_dir_is_roots "\$2" 700; then$/    if ! dt_dir_is_roots "$2" 700; then/' \
    'a caller'"'"'s wipe refuses a root whose parent is not root'"'"'s alone, and leaves it'
mutant 'the wipe stops checking its root' lib/gate/deploy-test-guards.sh \
    's/^    if ! dt_dir_is_roots "\$1" 755 || ! dt_dir_is_roots "\$2" 700; then$/    if ! dt_dir_is_roots "$1" 755; then/' \
    'a caller'"'"'s wipe refuses a root that is not mode 700, and leaves it'
guards_mutant 'a harness copy may land on an existing dir' lib/gate/harness-copy.sh \
    's|/usr/bin/mkdir -- "\$2"|/usr/bin/mkdir -p -- "$2"|' \
    'a harness copy onto a dir that exists is refused'
guards_mutant 'a harness copy holding a symbolic link passes' lib/gate/harness-copy.sh \
    's| -type l -print -quit | -false |' \
    'a harness copy holding a symbolic link is refused'
guards_mutant 'a writable harness copy passes' lib/gate/harness-copy.sh \
    's| -perm /222 -print -quit | -false |' \
    'a harness copy with a writable file is refused'
guards_mutant 'a harness copy another uid owns passes' lib/gate/harness-copy.sh \
    's| ! -user "\${HARNESS_COPY_OWNER}" | -false |' \
    'a harness copy another uid owns is refused'
guards_mutant 'a harness copy that differs from its source passes' lib/gate/harness-copy.sh \
    's|^    if ! /usr/bin/diff -rq |    if ! true |' \
    'a harness copy whose source changed since is refused'
mutant 'wipe_root refusal loses its recovery hint' lib/gate/deploy-test-guards.sh \
    's/so it is left for a person: count it with `find %s | wc -l`, then remove it as decision deploy-test-runs-literal-paths-under-one-root says/so it is left for a person/' \
    'wipe_root refuses a root that is no longer root'"'"'s alone, naming the recovery'
guards_mutant 'deny-control dir stat check replaced by true' deploy-test.sh \
    's/^    dt_dir_is_roots \/srv\/deploy-test\/deny-control 700 || refuse/    true || refuse/' \
    'lay_deny_control refuses a deny-control dir that is not root 0700'
guards_mutant 'deny-control install line loosened to 0777' deploy-test.sh \
    's/install -o root -g root -m 0755 "\${FAKES}\/deny-control\/target.sh"/install -o root -g root -m 0777 "${FAKES}\/deny-control\/target.sh"/' \
    'a missing target is laid from the committed copy, root 0755'
guards_mutant 'deploy_env lock-fd close deleted' deploy-test.sh \
    '/^    exec 9>&-$/d' \
    'deploy_env closes the lock fd before deploy.sh inherits it'
guards_mutant 'first runuser child keeps the lock fd' deploy-test.sh \
    '/runuser -u nobody -- bash -s/s/ 9>&-)"$/)"/' \
    'every runuser child of deploy-test.sh closes the lock fd'
guards_mutant 'second runuser child keeps the lock fd' deploy-test.sh \
    '/runuser -u nobody -- env DEPLOY_SH=/s/ 9>&-)"$/)"/' \
    'every runuser child of deploy-test.sh closes the lock fd'
mutant 'the gate never runs the deploy-test cases that refuse root' check.sh \
    '/^runuser -u nobody -- env TMPDIR="\$nonroot_tmp" bash -- "\$here\/scripts\/deploy-test-nonroot\.sh"$/d' \
    '3 the dev runner runs the deploy-test cases that refuse root as nobody'
mutant 'a copy inside the checkout it deploys is run' lib/deploy/summary.sh \
    '/case "\${d%\/}\/" in/d' \
    "the checkout's own copy refuses and names fleet-deploy"
mutant 'a copy the app user owns is run' lib/deploy/summary.sh \
    '/stat -L -c %u "\$f"/d' \
    'a copy the app user owns refuses before anything runs'
mutant 'the repository falls back to nothing' lib/deploy/resolve.sh \
    '/FLEET_DEPLOY_REPO is unset/d' \
    'no FLEET_DEPLOY_REPO is refused, never read off the checkout'
mutant 'finish writes no record row' lib/deploy/summary.sh \
    's/deploy_record_row DONE "\$1" "\$LOG\$red" || refuse/true || refuse/' \
    "and the landing writes root's record row with the full merge sha" \
    "and root's record holds the full merge sha"
mutant 'the landing finishes on the short head again' deploy.sh \
    '/^land() {/,/^}/s/finish "\$MERGE_SHA"/finish "$head"/' \
    'the landing stops with DONE'
mutant 'the deploy finishes on the short head again' deploy.sh \
    '/^under_lock() {/,/^}/s/finish "\$MERGE_SHA"/finish "$($GIT rev-parse --short HEAD)"/' \
    'the deploy finishes'
deploy_test_mutant 'the check gate never arms the ledger' check.sh \
    '/^gate_ledger_arm$/d' \
    'check.sh never arms the ledger'
mutant 'the browser gate never arms the ledger' e2e.sh \
    '/^gate_ledger_arm$/d' \
    'e2e.sh never arms the ledger'
# Past it, e2e.sh's .env step runs as uid 115 in a 0700 case dir 65534 owns, which it cannot write, and exits 1.
mutant 'the browser gate runs a tree uid 115 does not own' e2e.sh \
    '/^e2e_refuse_foreign_owner "\$ROOT" "\$APP_UID" || fail /d' \
    'a tree owned by neither root nor 115 is refused for its owner before docker is asked anything'
mutant 'a dirty checkout is allowed' lib/deploy/preflight.sh \
    's/^refuse_if_dirty() {/refuse_if_dirty() { return 0;/' \
    'a dirty checkout is refused'
mutant 'deploy.sh runs on with no lib beside it' deploy.sh \
    '/^deploy_lib_ready || /d' \
    'a deploy.sh with no lib beside it refuses and names fleet-deploy'
mutant 'the gate takes the caller'"'"'s DEPLOY_LIB again' lib/gate/deploy-lib.sh \
    's#^DEPLOY_LIB=/srv/engineering-standards/scripts/lib/deploy$#DEPLOY_LIB=${DEPLOY_LIB:-/srv/engineering-standards/scripts/lib/deploy}#' \
    'an exported DEPLOY_LIB is ignored'
mutant 'the test seam is honoured as root' lib/gate/deploy-lib.sh \
    's/ || (( EUID == 0 )); then$/; then/' \
    'root has the test seam refused, harness or not'
mutant 'the test seam is honoured outside the harness' lib/gate/deploy-lib.sh \
    's/\[\[ "\${DEPLOY_LIB_HARNESS:-}" != deploy-lib-test \]\] || //' \
    'the test seam outside the harness is refused'
mutant 'a clone off its origin/main is read anyway' lib/gate/deploy-lib.sh \
    's/^    if \[\[ -z "\$head" || "\$head" != "\$main" \]\]; then$/    if [[ -z "$head" ]]; then/' \
    'a clone whose HEAD is not its origin/main is refused'
mutant 'the helper finds git on PATH again' lib/gate/deploy-lib.sh \
    's#/usr/bin/git #git #g' \
    'a git first in PATH cannot vouch for a clone off its origin/main'
mutant 'a dirty lib is read anyway' lib/gate/deploy-lib.sh \
    's/^    if \[\[ -n "\$dirty" \]\]; then$/    if false; then/' \
    'a lib with a modified tracked file is refused' 'a lib with an untracked file is refused'
mutant 'untracked files in the lib are not looked at' lib/gate/deploy-lib.sh \
    's/--untracked-files=all/--untracked-files=no/' \
    'a lib with an untracked file is refused'
mutant 'a failing git status is stepped past' lib/gate/deploy-lib.sh \
    '/REFUSED: git status failed/{n;d}' \
    'and the failed-status refusal is a failure'
mutant 'a lib missing compose.sh is read anyway' lib/gate/deploy-lib.sh \
    's/ preflight.sh compose.sh; do$/ preflight.sh; do/' \
    'a lib missing compose.sh, which deploy.sh sources, is refused'
mutant 'the ungated head gets no recipe' deploy.sh \
    's/^    if ! ( exec 3>\/dev\/null; gated ) >\/dev\/null 2>&1; then$/    if false; then/' \
    'and the refusal is preceded by the worktree recipe'
mutant 'a docs-only merge is deployed' deploy.sh \
    's/^        0) land ;;/        0) say "docs-only" ;;/' \
    'a docs-only merge lands'
mutant 'the landing stops proving the site' deploy.sh \
    's/\[ "\$code" != 200 \] || \[ "\$edge" != 200 \]/false/' \
    'a landing onto a site that stopped answering is a failure'
mutant 'the landing stops proving ownership' deploy.sh \
    's/^    if \[ "\$rooted" -ne 0 \]; then$/    if false; then/' \
    'a landing onto a root-owned tree is not a clean landing'
mutant 'the composer guard never matches' deploy.sh \
    's/^if moved composer.lock; then/if moved composer.lock.absent; then/' \
    'composer.lock moving runs composer'
mutant 'the image guard never matches' deploy.sh \
    's#^if moved \$IMAGE_INPUTS; then#if moved docker/app.absent; then#' \
    'docker moving recreates rather than restarts' 'compose moving recreates rather than restarts' \
    'webimage moving recreates rather than restarts'
mutant 'a compose-only change is restarted, not recreated' deploy.sh \
    's#^IMAGE_INPUTS=.docker/app docker/web docker-compose.yml.$#IMAGE_INPUTS="docker/app docker/web"#' \
    'compose moving recreates rather than restarts'
mutant 'a web image change is restarted on the old image' deploy.sh \
    's#^IMAGE_INPUTS=.docker/app docker/web docker-compose.yml.$#IMAGE_INPUTS="docker/app docker-compose.yml"#' \
    'webimage moving recreates rather than restarts'
mutant 'the web image is not rebuilt' deploy.sh \
    's#^    \$COMPOSE build --pull=false app horizon scheduler web$#    $COMPOSE build --pull=false app horizon scheduler#' \
    'and every built image is rebuilt'
mutant 'the build after STEP 1 pulls its base again' deploy.sh \
    's#^    \$COMPOSE build --pull=false app#    $COMPOSE build app#' \
    'and every built image is rebuilt' 'and rebuilds on the bases the box has'
mutant 'the rebuild ups the three with their databases' deploy.sh \
    's#^    \$COMPOSE up -d --no-deps app horizon scheduler$#    $COMPOSE up -d app horizon scheduler#' \
    'and with images built, no up or run can recreate a database' 'a rescue that rebuilds cannot recreate a database either'
mutant 'the rebuild ups web with its databases' deploy.sh \
    's#^    \$COMPOSE up -d --no-deps --force-recreate web$#    $COMPOSE up -d --force-recreate web#' \
    'and with images built, no up or run can recreate a database' 'a rescue that rebuilds cannot recreate a database either'
mutant 'the runbook rollback ups the three with their databases' ../.claude/commands/deploy.md \
    's#^docker compose -f docker-compose.yml up -d --no-deps app horizon#docker compose -f docker-compose.yml up -d app horizon#' \
    'nor can the runbook rollback, by the ups it names'
mutant 'the runbook rollback ups web with its databases' ../.claude/commands/deploy.md \
    's#^docker compose -f docker-compose.yml up -d --no-deps --force-recreate web#docker compose -f docker-compose.yml up -d --force-recreate web#' \
    'nor can the runbook rollback, by the ups it names'
mutant 'the database pins are not pulled with the bases' deploy.sh \
    '/^    for f in postgres redis; do$/,/^    done$/{/bases+=/d}' \
    'a rebuild pulls every base its Dockerfiles name' 'and pulls them before STEP 1 moves the tree'
mutant 'an export naming no database image passes' deploy.sh \
    's/\(n.\*\)|..) refuse "the exported/\1) refuse "the exported/' \
    'a rebuild whose export names no postgres is refused' 'a rebuild whose export names no redis is refused'
mutant 'an export naming two images of one database passes' deploy.sh \
    's/\*[$].\\n.\*|\(..) refuse "the exported\)/\1/' \
    'a rebuild whose export names two redis images is refused'
mutant 'postgres is never compared with its pin' deploy.sh \
    '/^    verify_pin postgres$/d' \
    'a postgres on its pin is a VERIFY line' 'postgres on an older image is on DONE, alone'
mutant 'redis is never compared with its pin' deploy.sh \
    '/^    verify_pin redis$/d' \
    'a redis on its pin is a VERIFY line' 'redis on an older image is on DONE, alone' \
    'from main, a pin that cannot be compared exits'
mutant 'any image passes for the pinned one' deploy.sh \
    's/elif \[ "\$runs" = "\$wants" \]; then/elif true; then/' \
    'postgres on an older image is named with its pin' 'redis on an older image is named with its pin'
mutant 'no image passes for the pinned one' deploy.sh \
    's/elif \[ "\$runs" = "\$wants" \]; then/elif false; then/' \
    'a postgres on its pin is a VERIFY line' 'a redis on its pin is a VERIFY line' \
    'and with both on their pins DONE ends at the verify mode'
mutant 'a database off its pin is not on DONE' deploy.sh \
    '/^        EXTRA_DONE="\$EXTRA_DONE \$1-not-on-its-pin"$/d' \
    'postgres on an older image is on DONE, alone' 'redis on an older image is on DONE, alone' \
    'from main, a database off its pin is on DONE'
mutant 'a pin that cannot be compared is not kept for DONE' deploy.sh \
    '/^        PIN_RED="\$PIN_RED RED \$1-pin-unknown"$/d' \
    'a postgres with no container is red on DONE, alone' 'a redis with no container is red on DONE, alone' \
    'from main, a pin that cannot be compared exits'
mutant 'the RED pin words never reach DONE' deploy.sh \
    '/^    EXTRA_DONE="\$EXTRA_DONE\$PIN_RED"$/d' \
    'a redis with no container is red on DONE, alone' 'from main, a pin that cannot be compared exits'
mutant 'a RED pin word comes before a harmless one' deploy.sh \
    's/^        PIN_RED="\$PIN_RED RED /        EXTRA_DONE="$EXTRA_DONE RED /' \
    'with one database gone and the other off its pin, the RED word is last on DONE' \
    "and root's record holds the RED word alone"
mutant 'the bases are never pulled before STEP 1' deploy.sh \
    '/^    pull_bases$/d' \
    'a rebuild pulls every base its Dockerfiles name' 'and pulls them before STEP 1 moves the tree'
mutant 'a failed base pull is not a refusal' deploy.sh \
    's/|| { detail "\$out"; refuse "pulling the base/|| { detail "$out"; : "pulling the base/' \
    'a failed base pull is refused' 'a failed base pull: STEP 1 never ran'
mutant 'the base digest is never logged' deploy.sh \
    '/^        say "BASE \$img \$digest"$/d' \
    'each base digest is logged on its BASE line'
mutant 'a base named by a build argument is pulled' deploy.sh \
    '/names a build argument, so what it pulls is not known/d' \
    'a base named by a build argument is refused'
mutant 'a pulled base with no digest passes' deploy.sh \
    's/ 2>\/dev\/null) && \[ -n "\$digest" \] \\$/ 2>\/dev\/null) \\/' \
    'a pulled base with no digest is refused'
mutant 'the base is never pulled' deploy.sh \
    '/"\$DOCKER" pull "\$img" 2>&1) || { detail/d' \
    'a rebuild pulls every base its Dockerfiles name'
mutant 'the no-digest refusal is deleted' deploy.sh \
    '/refuse "the base \$img was pulled but docker names no digest for it/s/|| refuse .*/|| :/' \
    'a pulled base with no digest is refused'
mutant 'a build stage is pulled as a base' deploy.sh \
    's/if (!(tolower(\$i) in stage) \&\& \$i != "scratch") print \$i;/print $i;/' \
    'a build stage, scratch and a --platform flag are not pulled as bases'
mutant 'a --platform flag is pulled as a base' deploy.sh \
    's#while (\$i ~ /^--/) i++; ##' \
    'a build stage, scratch and a --platform flag are not pulled as bases'
mutant 'an export with no Dockerfile pulls nothing and moves on' deploy.sh \
    '/holds no docker\/\*\/Dockerfile, so no base could be named/d' \
    'an export with no Dockerfile is refused'
mutant 'a COPY --from image is not pulled' deploy.sh \
    '/^            k == "COPY" { /d' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a RUN --mount from= image is not pulled' deploy.sh \
    '/^            k == "RUN" { /d' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a COPY --from stage name is pulled' deploy.sh \
    's/function ref(r) { if (!(tolower(r) in stage) \&\& /function ref(r) { if (/' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a COPY --from stage index is pulled' deploy.sh \
    's/ \&\& r !~ \/^\[0-9\]+\$\/) print r }/) print r }/' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a continued Dockerfile line is not joined' deploy.sh \
    '/held = held \$0 " "; next }/d' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a comment inside a continued line ends it' deploy.sh \
    's|/^\[ \\t\]\*#/ { next }||' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a blank line inside a continued line ends it' deploy.sh \
    '/held != "" && /d' \
    'COPY --from and RUN --mount from= images are pulled, on continued lines too; stages and indices are not'
mutant 'a Dockerfile naming no base passes' deploy.sh \
    's/|| refuse "the Dockerfile \$f names no base/|| : "the Dockerfile $f names no base/' \
    'a Dockerfile naming no base is refused' 'a Dockerfile naming no base: STEP 1 never ran'
mutant 'a hung base pull is never cut off' deploy.sh \
    's#out=$(/usr/bin/timeout -k 5 "\${DEPLOY_PULL_TIMEOUT:-300}" "\$DOCKER" pull#out=$("$DOCKER" pull#' \
    'a hung base pull is refused' 'a hung base pull: STEP 1 never ran'
mutant 'an unreadable image diff is not a refusal' deploy.sh \
    's/|| refuse "cannot read whether/|| : "cannot read whether/' \
    'an unreadable image diff is refused'
mutant 'a deploy that builds no image still pulls' deploy.sh \
    '/BASES not pulled: STEP 4.5 builds no image/d' \
    'a deploy that builds no image pulls no base'
mutant 'a --gated-by-hand rescue pulls' deploy.sh \
    '/BASES not pulled: --gated-by-hand is the rescue route/d' \
    'a --gated-by-hand rescue pulls no base'
mutant 'the front-end guard never matches' deploy.sh \
    's/^if moved \$FRONT_END; then/if moved composer.lock.absent; then/' \
    'frontend moving builds the assets' 'npm moving builds the assets' \
    'vite moving builds the assets' 'publicasset moving builds the assets' \
    'pkgjson moving builds the assets' 'npmrc moving builds the assets'
mutant 'the front end forgets its own build script' deploy.sh \
    's/ package.json package-lock.json/ package-lock.json/' \
    'pkgjson moving builds the assets'
mutant 'the front end forgets the npm config' deploy.sh \
    's/ .npmrc vite.config.js/ vite.config.js/' \
    'npmrc moving builds the assets'
mutant 'the marker the job writes and the one the parent reads disagree' deploy.sh \
    's/echo "@@STEP 3 RAN/echo "STEP 3 RAN/' \
    'composer.lock moving runs composer'
mutant 'retain snapshots the build it is about to replace' deploy.sh \
    '/exec -T app php artisan build:retain$/d
/^    \$COMPOSE --profile build run --rm assets$/i\
    $COMPOSE exec -T app php artisan build:retain' \
    'and build:retain follows the build and precedes the restart'
mutant 'horizon is drained in the app container' deploy.sh \
    's/exec -T horizon php artisan horizon:terminate/exec -T app php artisan horizon:terminate/' \
    'horizon is drained IN the horizon container' \
    'never in app, where it exits 0 having terminated nothing'
mutant 'the restart leaves horizon on old code' deploy.sh \
    "s/^RESTARTED='app horizon scheduler web'$/RESTARTED='app scheduler web'/" \
    'view:clear, then the drain, then the four restarts, in that order'
mutant 'the battery is run before the containers report healthy' deploy.sh \
    '/^    await_health$/d' \
    'a container that never reports healthy stops before the battery'
mutant 'a ps that failed reads as a service with no healthcheck' deploy.sh \
    's#out=\$(\$COMPOSE ps "\$1") || return 1#out=$($COMPOSE ps "$1" 2>\&1)#' \
    'docker refusing to say is not the same as no healthcheck'
mutant 'the classifier is addressed through the checkout being deployed' deploy.sh \
    's#"\$SCRIPT_DIR/docs-only.sh"#"$ROOT/scripts/docs-only.sh"#' \
    'a helper is read from the script directory, never from the checkout being deployed'
mutant 'the classifier moves into the export under a seam' docs-only.sh \
    's#^\[ -n "\${DOCS_ONLY_GIT:-}" \] || cd #cd #' \
    'the real classifier run from the export lands a docs-only merge' \
    'the real classifier run from the export sends a code merge down the full path'
mutant 'the classifier trusts a seam naming another tree' docs-only.sh \
    '/^if \[ -n "\$seam_dir" \]/,/^fi$/d' \
    'a seam naming another tree than the caller stands in exits' \
    'and the classifier refuses it'
mutant 'the migration never runs' deploy.sh \
    '/php artisan migrate --force/d' \
    'migrate is the first command the job asks of compose when no lockfile moved'
mutant 'composer is left until after the migration' deploy.sh \
    '/^echo "step 4 migrate"$/d
/artisan migrate --force$/d
/composer\.lock)" \]; then$/i\
echo "step 4 migrate"\
$COMPOSE exec -T app php artisan migrate --force' \
    'composer runs before migrate when the lockfile moved'
mutant 'the dirty check slips back below the classifier' deploy.sh \
    '/^    refuse_if_dirty$/d
/^    classify$/a\
    refuse_if_dirty' \
    'a dirty docs-only merge is refused before it lands'
mutant 'the host vhost guard never matches' deploy.sh \
    's#-- deploy/nginx#-- deploy/nginx.absent#' \
    'deploy/nginx moving says the host vhost is still a hand step'
mutant 'the ownership proof loses its carve-out' deploy.sh \
    's#-not -path "\$ROOT/\.claude/\*" ##' \
    'the ownership proof carves out the agent runtime' \
    'root-owned paths that appear during the deploy are repaired narrowly'
mutant 'the root-owned proof stops stopping' deploy.sh \
    '/STEP 2 FAILED/d' \
    'a root-owned path before anything is built stops the job'
mutant 'the root-owned repair is a blanket chown' deploy.sh \
    's#find -P "\$ROOT" -user root -not -path "\$ROOT/\.claude/\*" -exec chown -h orbit:orbit {} +#chown -R orbit:orbit "\$ROOT"#' \
    'root-owned paths that appear during the deploy are repaired narrowly'
mutant 'the root-owned repair follows a symlink' deploy.sh \
    's/-exec chown -h orbit:orbit/-exec chown orbit:orbit/' \
    'root-owned paths that appear during the deploy are repaired narrowly'
mutant "compose reads the checkout's files again" deploy.sh \
    's/^    COMPOSE=\$DEPLOY_COMPOSE$/    COMPOSE="$DOCKER compose"/' \
    "compose runs as root's argv over fleet-deploy's export" \
    'and no compose call goes around it'
mutant "fleet-deploy's export is never checked" deploy.sh \
    '/^    deploy_compose_init "\$MERGE_SHA"$/d' \
    'compose files exported at another commit are refused'
mutant 'every release verifies backend-only' deploy.sh \
    's#^\( *\)ORBIT_DIR="\$ROOT" "\$SCRIPT_DIR/verify.sh" || rc=\$?$#\1ORBIT_DIR="$ROOT" "$SCRIPT_DIR/verify.sh" --backend-only || rc=$?#' \
    'and never passes --backend-only'
mutant 'a helper is addressed through the checkout being deployed' deploy.sh \
    's#ORBIT_DIR="\$ROOT" "\$SCRIPT_DIR/verify.sh" --before#"$ROOT/scripts/verify.sh" --before#' \
    'a helper is read from the script directory, never from the checkout being deployed'
mutant 'the battery is never told which checkout to verify' deploy.sh \
    's#ORBIT_DIR="\$ROOT" "\$SCRIPT_DIR/verify.sh"#"$SCRIPT_DIR/verify.sh"#' \
    'and each call names the checkout being deployed, not the battery default'
mutant 'no baseline is taken at all' deploy.sh \
    '/^    baseline$/d' \
    'the baseline is taken before anything moves'
mutant 'a failing job prints no tail' deploy.sh \
    "s/fail_tail 'STEPS 1-10' \"\$rc\"/:/" \
    'a failing step says which rc'
mutant 'the browser gate un-filters on a playwright filter' e2e.sh \
    's/"\${#PW_ARGS\[@\]}" -eq 0/true/' \
    'scripts/e2e.sh records a filtered run as a full green'
deploy_test_mutant 'the check gate clears its filter above its refusals' check.sh \
    '/^GATE_FILTERED=0$/d
/^GATE_FILTERED=1$/a\
GATE_FILTERED=0' \
    'scripts/check.sh records a run that never reached the list'
deploy_test_mutant 'the check gate loses errexit inside its functions' check.sh \
    's/^set -Eeuo pipefail$/set -euo pipefail/' \
    'check.sh loses errexit failures'
mutant 'the browser gate loses errexit inside its functions' e2e.sh \
    's/^set -Eeuo pipefail$/set -euo pipefail/' \
    'e2e.sh loses errexit failures'
deploy_test_mutant 'the check gate records from an EXIT trap' check.sh \
    's/^\(trap .*gate_record.*\) ERR$/\1 EXIT/' \
    'a gate records from an EXIT trap'
mutant 'the browser gate records teardown as the suite' e2e.sh \
    's/^gate_record 0$/gate_record "$TEARDOWN_STATUS"/' \
    'scripts/e2e.sh records teardown status as the suite result'

# --- a half-finished deploy, a head that is not here, and the battery ---------
mutant 'rc 2 is always nothing to land' deploy.sh \
    's/^        2) nothing_to_land ;;$/        2) say "nothing to land"; exit 0 ;;/' \
    'a checkout already on the merge with no finished deploy is refused, not called nothing to land'
mutant 'every sha counts as already deployed' deploy.sh \
    's/^finished_log() {/finished_log() { printf earlier.log; return 0;/' \
    'a checkout already on the merge with no finished deploy is refused, not called nothing to land'
mutant 'no sha counts as already deployed' deploy.sh \
    's/^finished_log() {/finished_log() { return 1;/' \
    'a sha an earlier log says DONE for is nothing to land' \
    'a full merge sha an earlier log says DONE for is nothing to land'
mutant 'a full-sha DONE is not read' deploy.sh \
    's/live (\$1|\$2) /live ($2) /' \
    'a full merge sha an earlier log says DONE for is nothing to land'
mutant 'a short-sha DONE from an older log is not read' deploy.sh \
    's/live (\$1|\$2) /live ($1) /' \
    'a sha an earlier log says DONE for is nothing to land'
mutant 'a head that is not in this checkout is never named' deploy.sh \
    's/^head_is_present() {/head_is_present() { return 0;/' \
    'a head this checkout never had is named, not blamed on the tree'

# --- a git that never answers: each bounded call site, unbounded -------------
mutant "the job's status is unbounded" deploy.sh \
    's/^deploy_git_bounded \(\$GIT --no-optional-locks status --short\) /DEPLOY_GIT_OUT=\\$(\1) /' \
    "the job's status that never answers fails the job"
mutant "the job's fetch is unbounded" deploy.sh \
    's/^deploy_git_bounded \(\$GIT fetch origin\) /DEPLOY_GIT_OUT=\\$(\1) /' \
    "the job's fetch that never answers fails the job"
mutant "the job's fast-forward is unbounded" deploy.sh \
    's/^deploy_git_bounded \(\$GIT merge --ff-only \$MERGE_SHA\) /DEPLOY_GIT_OUT=\\$(\1) /' \
    "the job's fast-forward that never answers fails the job"
mutant "the job's landed-head read is unbounded" deploy.sh \
    's/^deploy_git_bounded \(\$GIT rev-parse HEAD\) /DEPLOY_GIT_OUT=\\$(\1) /' \
    "the job's landed-head read that never answers fails the job"
mutant "the job's what-moved read is unbounded" deploy.sh \
    's/^moved() { deploy_git_bounded \(\$GIT diff [^|]*\)|| /moved() { DEPLOY_GIT_OUT=\\$(\1) || /' \
    "the job's what-moved read that never answers fails the job"
mutant "the landing's fast-forward is unbounded" deploy.sh \
    's/^    if ! deploy_git_bounded \(\$GIT merge --ff-only "\$MERGE_SHA"\); then$/    if ! DEPLOY_GIT_OUT=$(\1); then/' \
    'a landing whose fast-forward never answers exits'
mutant 'the classifier is unbounded' deploy.sh \
    's|/usr/bin/timeout -k 5 "\$n" "\$SCRIPT_DIR/docs-only.sh"|"$SCRIPT_DIR/docs-only.sh"|' \
    'a classifier whose git never answers exits'

# --- from main: deploy-on-merge's judge (card 614) ------------------------------
mutant 'the deploy lock is never taken' deploy.sh \
    '/flock -n 8 ||/d' \
    'a held deploy lock is refused' 'a hand deploy takes the same lock'
mutant 'the job inherits the deploy lock' deploy.sh \
    's/^    under_lock 8>&-$/    under_lock/' \
    'and the job does not inherit the lock'
mutant '--from-main takes a PR number or --gated-by-hand' deploy.sh \
    's/\[ -z "\$PR" \] && \[ "\$BY_HAND" -eq 0 \] || usage/true/' \
    'the words [--from-main 90] exit' 'the words [--from-main --gated-by-hand] exit'
mutant '--decide-only is taken by hand' deploy.sh \
    's/\[ -n "\$PR" \] && \[ "\$DECIDE_ONLY" -eq 0 \] || usage/[ -n "$PR" ] || usage/' \
    'the words [90 --decide-only] exit'
mutant 'no live record is judged' deploy.sh \
    '/\[ -n "\$RECORD" \] || refuse/d' \
    'no live record is refused'
mutant 'a short-sha record is judged' deploy.sh \
    's/\[\[ \$RECORD =~ ^\[0-9a-f\]{40}\$ \]\]/true/' \
    'a short-sha record is refused, never expanded'
mutant 'a record others can write is judged' deploy.sh \
    's/deploy_record_safe "\$RECORD_FILE" || refuse/true || refuse/' \
    'a record others can read is refused'
mutant 'the deploy key is not checked' deploy.sh \
    's/^    ssh_key_safe || refuse/    true || refuse/' \
    'a missing deploy key is refused'
mutant 'a mirror git that never answers is waited on' deploy.sh \
    '/case "\$rc" in 124|137) refuse "git did not answer in/d' \
    'a mirror fetch that never answers is refused as a timeout'
mutant 'a main that is already live deploys again' deploy.sh \
    's/if \[ "\$MERGE_SHA" = "\$RECORD" \]; then/if false; then/' \
    'is already live'
mutant 'a one-parent main deploys' deploy.sh \
    's/\[ "\$nparents" -eq 2 \]/true/' \
    'a one-parent main is refused'
mutant 'a merge made off GitHub deploys' deploy.sh \
    's/\(\[\[ \$committer =~ \)/[[ x =~ x ]] || \1/' \
    'a merge someone else committed is refused'
mutant 'an unsigned merge deploys' deploy.sh \
    '/carries no good GitHub signature/d' \
    'an unsigned merge is refused'
mutant 'any key signs for GitHub' deploy.sh \
    's/\[ "\$gf" = "\$WEBFLOW_FPR" \]/true/' \
    'a merge signed by another key is refused'
mutant 'a merge whose tree is not its head deploys' deploy.sh \
    's/\[ -n "\$mtree" \] && \[ "\$mtree" = "\$htree" \]/true/' \
    'a merge whose tree is not its head is refused'
mutant 'a stale merge deploys' deploy.sh \
    's/\[ "\$now" -le "\$DEADLINE" \]/true/' \
    'a merge older than 30 minutes is refused'
mutant 'a live tree off the record deploys' deploy.sh \
    's/\[ "\$live" = "\$RECORD" \]/true/' \
    "a live tree that is not root's record is refused loudly"
mutant 'a main that does not descend from the record deploys' deploy.sh \
    's/mirror_run merge-base --is-ancestor "\$RECORD" "\$MERGE_SHA"/true/' \
    'a record main does not descend from is refused'
mutant 'from main, the gate rows are not read' deploy.sh \
    's/^    owed_rows_green$/    GATED=skipped/' \
    'from main, a red e2e row is refused'
mutant 'the DONE line hides who deployed it' deploy.sh \
    's/^    GATED="\$GATED; deployed by deploy-on-merge"$/    :/' \
    'and says deploy-on-merge deployed it'
mutant 'the live checkout never fetches main' deploy.sh \
    's/^        deploy_git_or_refuse \$GIT fetch origin || refuse "fetching origin into/        true || refuse "fetching origin into/' \
    'a live checkout that cannot fetch main is refused before the classifier'
mutant '--decide-only deploys' deploy.sh \
    's/^        if \[ "\$DECIDE_ONLY" -eq 1 \]; then$/        if false; then/' \
    'and stops before STEP 1' '--decide-only: the live tree did not move'
mutant 'the job never re-judges the window' deploy.sh \
    '/TOO LATE: the slot came after/d' \
    'a slot won after the window closed is refused and exits'
mutant 'heavy-work waits past the window' deploy.sh \
    's/env HEAVY_WORK_MAX_WAIT="\$max_wait" //' \
    'heavy-work waits no longer than the freshness window left'
mutant 'a give-up is not called too late' deploy.sh \
    's/^            if too_late "\$mark"; then$/            if false; then/' \
    'it says TOO LATE' 'as too late'
mutant 'an unmoved tree after a failed job is a rollback' deploy.sh \
    's/\[ "\$FROM_MAIN" -eq 1 \] && \[ "\$(deploy_head_file)" = "\$BEFORE" \] && live_tree_clean/false/' \
    'a slot won after the window closed is refused and exits'
mutant 'a half-written tree reads as unmoved' deploy.sh \
    's/^live_tree_clean() {/live_tree_clean() { return 0;/' \
    'a failed job that left a file in the live tree is a failure after STEP 1 and exits'
mutant 'a failure after STEP 1 is not code 4' deploy.sh \
    '/^on_exit() {/,/^}/s/^        rc=4$/        rc=1/' \
    'from main, a step that fails after the fast-forward exits'
mutant 'a docs-only landing never says it moved' deploy.sh \
    '/^land() {/,/^}/s/^    PHASE=moving$/    :/' \
    'from main, a docs-only landing onto a site that stopped answering exits'
mutant 'a refused fast-forward says it moved' deploy.sh \
    "s/{ PHASE=decide; say 'NOT LANDED/{ say 'NOT LANDED/" \
    'from main, a refused fast-forward, which moves nothing, exits'
mutant 'a refusal from main is not code 2' deploy.sh \
    '/^on_exit() {/,/^}/s/^        rc=2$/        rc=1/' \
    'an unsigned merge exits'
mutant 'a RED from main is not code 3' deploy.sh \
    's/\*RED\*) rc=3 ;;/*RED*) rc=0 ;;/' \
    'from main, live with a RED, exits'
mutant 'a busy lock is not code 5' deploy.sh \
    '/^on_exit() {/,/^}/s/^        rc=5$/        rc=1/' \
    'lock busy, a code of its own, exits'
mutant '--decide-only answers before the classifier' deploy.sh \
    '/^        if \[ "\$DECIDE_ONLY" -eq 1 \]; then$/,/^        fi$/s/^            classifier_rc$/            CLASS_RC=0/' \
    '--decide-only on a merge the classifier refuses exits' 'it is the classifier STOP' 'and never says it would deploy'
mutant 'a moved vhost deploys from main' deploy.sh \
    's/^        vhost_refuse$/        :/' \
    'from main, a moved deploy/nginx is a RED line naming the sha'
mutant 'a vhost red is not code 6' deploy.sh \
    '/^    elif \[ "\$VHOST_RED" -eq 1 \]; then$/,/^        rc=6$/d' \
    'a moved vhost, the alarm code, exits'
mutant 'a vhost red carries on to STEP 1' deploy.sh \
    '/^vhost_refuse() {/,/^}/{/^    exit 6$/d}' \
    'a moved vhost: nothing reaches STEP 1'
mutant 'a vhost alarms every tick' deploy.sh \
    '/! grep -qxF "\$MERGE_SHA" "\$VHOST_SEEN"/,/alarmed once already/d' \
    'the same moved vhost again exits' 'refuses without a second alarm'
mutant 'any sha alarmed silences every later one' deploy.sh \
    's/! grep -qxF "\$MERGE_SHA" "\$VHOST_SEEN"/! grep -q . "$VHOST_SEEN"/' \
    'a moved vhost on a sha not yet alarmed, the alarm code, exits' 'an earlier sha alarmed still leaves a RED line naming the new one'
mutant 'the alarmed sha is never kept' deploy.sh \
    '/>>"\$VHOST_SEEN"/d' \
    'and the alarmed sha is kept beside the lock' 'the same moved vhost again exits'
mutant 'an unwritable vhost marker refuses' deploy.sh \
    's/|| say "cannot note \$MERGE_SHA in \$VHOST_SEEN, so the next tick alarms again"/|| refuse "cannot note"/' \
    'a vhost marker that cannot be written, the alarm code, exits'
mutant 'an unanswered vhost diff deploys' deploy.sh \
    's/|| refuse "the mirror cannot say whether deploy\/nginx moved/|| true "/' \
    'a vhost diff the mirror cannot answer is refused'
mutant 'the shadow skips the vhost guard' deploy.sh \
    's/^        vhost_refuse$/        [ "$DECIDE_ONLY" -eq 1 ] || vhost_refuse/' \
    '--decide-only on a moved vhost, the alarm code, exits' '--decide-only on a moved vhost never says it would deploy'

mutant 'the battery asks a healthchecked service for bare Up' verify.sh \
    "s/for s in horizon postgres redis; do ps_says \"\\\$s\" '(healthy)'; done/for s in horizon postgres redis; do ps_says \"\\\$s\" 'Up'; done/" \
    'an unhealthy horizon fails' 'a container still starting its healthcheck fails'
mutant 'the battery accepts any published port' verify.sh \
    's/^case "\$ports" in 127.0.0.1:\*)/case "$ports" in *)/' \
    'a stack on the internet fails'
mutant 'the battery calls any start time a restart' verify.sh \
    's/elif \[ "\$now" -gt "\$then_" \]; then/elif true; then/' \
    'containers that never restarted fail the deploy'
mutant 'an unread StartedAt reaches date -d' verify.sh \
    's/^epoch() { \[ -n "\$1" \] && date/epoch() { date/' \
    'and check 7 names the service whose StartedAt it could not read'
mutant 'the log window is not applied' verify.sh \
    's/substr(\$0,2,19) > s/1/' \
    'a production.ERROR older than the restart is not this deploy'
mutant 'the served bundle is never matched to the build' verify.sh \
    's/elif \[ "\$b" != "\$built" \]; then/elif false; then/' \
    'a served bundle that is not the one on disk fails the deploy'
mutant 'a manifest older than the baseline passes' verify.sh \
    's/elif \[ "\$built_at" -lt "\$recorded_at" \]; then/elif false; then/' \
    'a manifest older than the baseline fails full mode'
mutant 'an unreachable container reads as no mail yet' verify.sh \
    "s/bad 'could not read the app container, so mail.log is unchecked — that is not the same as no mail yet'/ok 'no mail.log yet'/" \
    'a container that cannot be reached fails check 9' \
    'and check 9 names the container, not a missing file'
mutant 'any policy header will do' verify.sh \
    "s/case \"\\\$csp\" in \*\"script-src 'self'\"\*)/case \"\\\$csp\" in *)/" \
    'a shell served with no policy fails'
mutant 'an empty service worker is never fetched again' verify.sh \
    '/^\[ -n "\$sw" \] || { sleep 2;/d' \
    'a service worker that came back empty once is fetched again and passes'
mutant 'a failed service-worker fetch keeps its partial body' verify.sh \
    "s/^sw=\\\$(getf \/sw.js) || sw=''\$/sw=\$(getf \/sw.js)/" \
    'a service worker cut off mid-body once is fetched again and passes'
mutant 'a 5xx service worker counts as fetched' verify.sh \
    's/^getf() { curl -sf /getf() { curl -s /' \
    'a service worker answering 502 once is fetched again and passes'
mutant 'check 4 matches through a pipe again' verify.sh \
    's/^elif \[ -n "\$b" \] \&\& \[\[ \$sw == \*"\${b##\*\/}"\* \]\]; then$/elif [ -n "$b" ] \&\& get \/sw.js | grep -qF "${b##*\/}"; then/' \
    'a service worker still streaming after its name appears passes'
mutant 'the mail check matches through a pipe again' verify.sh \
    's/^elif grep -q \(.production..ERROR.\) <<<"\$mail"; then$/elif printf "%s" "$mail" | grep -q \1; then/' \
    'a production.ERROR with more mail.log behind it still fails'
mutant 'the edge is never compared' verify.sh \
    's/elif \[ "\$eb" = "\$b" \]; then/elif true; then/' \
    'an edge holding the previous release fails'
mutant 'the battery always exits 0' verify.sh \
    's/^exit \$((fails > 0))$/exit 0/' \
    'root-owned paths fail' 'a stack on the internet fails'
mutant 'a green run keeps its baseline' verify.sh \
    's/^    rm -f "\$SNAP" && note/    true \&\& note/' \
    'a green run consumes the baseline'

if [ -n "${ONLY}" ]; then
    if [ "${ran}" -ne 1 ]; then
        printf 'BROKEN mutation %s: the list has no such mutation\n' "${ONLY}"
        exit 1
    fi
    exit $((missed > 0))
fi

if [ "${n}" -eq 0 ]; then
    printf 'deploy-mutants: the list is empty, so this proved nothing\n' >&2
    exit 1
fi

# One unmutated run first: each fixture commit runs the fleet hook, and the suite
# must pass, or no mutant's red means anything.
mkdir -p "${WORK}/unmutated/tmp"
if ! TMPDIR="${WORK}/unmutated/tmp" bash -- "${SCRIPT_DIR}/deploy-test.sh" --write-map "${CASE_MAP}" >"${WORK}/unmutated.out" 2>&1; then
    tail -20 "${WORK}/unmutated.out" >&2
    printf 'deploy-mutants: the unmutated suite fails, so no mutant was run\n' >&2
    exit 1
fi
grep '^TIMING ' "${WORK}/unmutated.out"
if [ ! -s "${CASE_MAP}" ]; then
    printf 'deploy-mutants: the unmutated suite wrote no case map, so no mutant was run\n' >&2
    exit 1
fi
# A filtered red must be the mutation's: the unmutated suite first runs green under each filter a mutant will use.
mkdir -p "${WORK}/filtered/tmp"
case_sets="$(cf_distinct_cases "${CASE_MAP}" "${WORK}"/expects-*)"
printf 'pristine filtered runs: %s case sets\n' "$(grep -c . <<<"${case_sets}")"
while IFS= read -r expects; do
    [ -n "${expects}" ] || continue
    TMPDIR="${WORK}/filtered/tmp" bash -- "${SCRIPT_DIR}/deploy-test.sh" --checks "${expects}" --map "${CASE_MAP}" >"${WORK}/filtered.out" 2>&1
    cf_prove_case_set "$?" "${WORK}/filtered.out" "${expects}" || exit "${MUTANT_STOP}"
done <<<"${case_sets}"
printf 'deploy-mutants: the unmutated suite is green under each case set\n'
if ! bash -- "${SCRIPT_DIR}/deploy-lib-test.sh" "${SCRIPT_DIR}/.." >"${WORK}/unmutated-lib.out" 2>&1; then
    grep '^FAIL ' "${WORK}/unmutated-lib.out" | cut -c1-200 >&2
    printf 'deploy-mutants: the unmutated deploy-lib-test.sh fails, so no mutant was run\n' >&2
    exit 1
fi

# One slot per mutation, ${JOBS} at a time. The verdict is the worker's exit
# status: a missing one is a worker that died, and counts as a miss.
run_slots "${JOBS}" "${n}" mutant_slot "${WORK}"
slots_rc=$?
for ((i = 1; i <= n; i++)); do
    if [ "$(cat "${WORK}/${i}.rc" 2>/dev/null)" = "${MUTANT_STOP}" ]; then
        cat "${WORK}/${i}.out"
        printf 'deploy-mutants: STOPPED at mutation %s of %s, so no later mutant ran and this run proves nothing\n' "${i}" "${n}" >&2
        exit 1
    fi
done
if [ "${slots_rc}" -ne 0 ]; then
    printf 'deploy-mutants: a slot failed outside its verdict file (run_slots returned %s)\n' "${slots_rc}" >&2
    exit 1
fi

for ((i = 1; i <= n; i++)); do
    [ -f "${WORK}/${i}.out" ] && cat "${WORK}/${i}.out"
    if [ ! -s "${WORK}/${i}.rc" ]; then
        printf 'BROKEN mutation %s: its worker left no verdict\n' "${i}"
        missed=$((missed + 1))
    elif [ "$(cat "${WORK}/${i}.rc")" != 0 ]; then
        missed=$((missed + 1))
    fi
done

if [ "${missed}" -eq 0 ]; then
    printf '\ndeploy-mutants: %s mutation(s), every one caught\n' "${n}"
    exit 0
fi
printf '\ndeploy-mutants: %s mutation(s) went unnoticed\n' "${missed}" >&2
exit 1
