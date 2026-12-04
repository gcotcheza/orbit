#!/usr/bin/env bash
# Guards scripts/lib/gate/deploy-test-guards.sh, the checks deploy-test.sh makes before root
# runs anything under /srv/deploy-test/orbit, and runs them over deploy-test.sh itself.
#
#   bash scripts/deploy-test-guards-test.sh      as root or any other user
set -uo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/gate/deploy-test-guards.sh
. "${SCRIPT_DIR}/lib/gate/deploy-test-guards.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/deploy-test-guards.XXXXXXXX")" || exit 1
trap 'chmod -R u+w -- "${T:?}"; rm -rf -- "${T:?}"' EXIT

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
equals() {
    if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi
}
yes_no() { if "$@"; then echo yes; else echo no; fi; }

mkdir "${T}/other"
[ "$(id -u)" -ne 0 ] || /usr/bin/chown 65534 "${T}/other"
ln -s / "${T}/link"
equals 'the root directory, 755, is root'"'"'s' "$(yes_no dt_dir_is_roots / 755)" yes
equals 'a root directory of another mode is not the one asked for' "$(yes_no dt_dir_is_roots / 700)" no
equals 'a directory another uid owns is not root'"'"'s' "$(yes_no dt_dir_is_roots "${T}/other" 755)" no
equals 'a link to a root directory is not one' "$(yes_no dt_dir_is_roots "${T}/link" 755)" no

: >"${T}/other-file"
[ "$(id -u)" -ne 0 ] || /usr/bin/chown 65534 "${T}/other-file"
equals 'a root-owned file writable by root alone is not named' "$(dt_not_roots_alone /bin/bash)" ''
equals 'a file another uid owns is named' "$(dt_not_roots_alone /bin/bash "${T}/other-file")" "${T}/other-file"
equals 'a world-writable root directory is named' "$(dt_not_roots_alone /tmp)" '/tmp'

ln -s "${T}/nowhere" "${T}/dangling"
equals 'a dangling link is present' "$(yes_no dt_present "${T}/dangling")" yes
equals 'a missing path is not' "$(yes_no dt_present "${T}/nowhere")" no

printf '%s\n' 'fixture alpha' \
    'OUT="$(deploy_env; PATH=/srv/deploy-test/orbit/alpha/bin:/usr/bin \' \
    '    /bin/bash /srv/deploy-test/orbit/alpha/scripts/deploy.sh 2>&1)"' \
    'fixture beta' \
    '    /bin/bash /srv/deploy-test/orbit/alpha/scripts/deploy.sh' >"${T}/suite"
equals 'a run line under another case is named' "$(dt_call_sites "${T}/suite")" 'line 5 runs under alpha, but its case is beta'
printf '%s\n' '# cases' 'alpha' '-gone' >"${T}/list"
equals 'a case the list does not name is named' "$(dt_case_list "${T}/suite" "${T}/list")" '< beta'

seams_with() { (for kv in "$@"; do export "${kv?}"; done; dt_program_seams); }
SAFE=(DEPLOY_GIT='/usr/bin/git -C /x' DEPLOY_GIT_AS=/usr/bin/a DEPLOY_GH=/usr/bin/a DEPLOY_HEAVY=/usr/bin/a
    DEPLOY_DOCKER=/usr/bin/a DEPLOY_GPG=/usr/bin/a DEPLOY_CLOCK=/usr/bin/a DEPLOY_MIRROR_GIT=/usr/bin/flock)
equals 'seams in a root dir no one else can write are not named' "$(seams_with "${SAFE[@]}")" ''
equals 'an unset seam is named' "$(seams_with "${SAFE[@]:1}")" 'DEPLOY_GIT is unset'
equals 'a seam run by bare name is named' "$(seams_with "${SAFE[@]}" 'DEPLOY_GIT=git -C /x')" \
    'DEPLOY_GIT runs git, not an absolute path'
equals 'a seam in a dir others can write is named' "$(seams_with "${SAFE[@]}" DEPLOY_GH=/tmp/gh)" \
    "DEPLOY_GH runs /tmp/gh, in a dir that is not root's alone"
equals 'a seam in a dir another uid owns is named' "$(seams_with "${SAFE[@]}" "DEPLOY_DOCKER=${T}/other/docker")" \
    "DEPLOY_DOCKER runs ${T}/other/docker, in a dir that is not root's alone"
equals 'a seam whose program file another uid owns is named' \
    "$(seams_with "${SAFE[@]}" "DEPLOY_GPG=${T}/other-file" | grep -F 'a file')" \
    "DEPLOY_GPG runs ${T}/other-file, a file that is not root's alone"
equals 'a seam the caller names is checked, and only it' "$(GATE_LEDGER_GIT='git -C /x' dt_program_seams GATE_LEDGER_GIT)" \
    'GATE_LEDGER_GIT runs git, not an absolute path'

sed -n '/^deploy_env() {$/,/^}$/p' "${SCRIPT_DIR}/deploy-test.sh" >"${T}/deploy-env.sh"
equals 'deploy_env as deploy-test.sh writes it leaves no program seam unsafe' "$(
    # shellcheck source=/dev/null
    . "${T}/deploy-env.sh"
    # shellcheck disable=SC2034 # read by deploy_env
    BREACH_LOG=x ROOT=/x CASE=/x BIN=/usr/bin MERGE_SHA=x LEDGER=x LOGS=x CASE_GIT='' MIRROR_GIT=''
    deploy_env && dt_program_seams && echo end
)" end

equals 'deploy_env closes the lock fd before deploy.sh inherits it' "$(
    exec 9>"${T}/lock"
    # shellcheck source=/dev/null
    . "${T}/deploy-env.sh"
    # shellcheck disable=SC2034 # read by deploy_env
    BREACH_LOG=x ROOT=/x CASE=/x BIN=/usr/bin MERGE_SHA=x LEDGER=x LOGS=x CASE_GIT='' MIRROR_GIT=''
    deploy_env && /bin/sh -c 'if [ -e /proc/self/fd/9 ]; then echo open; else echo closed; fi'
)" closed
equals 'every runuser child of deploy-test.sh closes the lock fd' \
    "$(grep -n 'runuser ' "${SCRIPT_DIR}/deploy-test.sh" | grep -vF '9>&-')" ''

# shellcheck disable=SC2034 # ROOT and CASE are read by the line eval runs
equals 'the ledger writer'"'"'s GATE_LEDGER_GIT, as deploy-test.sh sets it, passes the seam check' "$(
    ROOT=/x
    eval "$(grep -xE 'GATE_LEDGER_GIT="[^"]*"' "${SCRIPT_DIR}/deploy-test.sh")"
    dt_program_seams GATE_LEDGER_GIT && echo end
)" end
# shellcheck disable=SC2034
equals 'the classifier case'"'"'s DOCS_ONLY_GIT, as deploy-test.sh sets it, passes the seam check' "$(
    CASE=/x
    eval "$(grep -xE 'DOCS_ONLY_GIT="[^"]*"' "${SCRIPT_DIR}/deploy-test.sh")"
    dt_program_seams DOCS_ONLY_GIT && echo end
)" end
equals 'deploy-test.sh checks the case and GATE_LEDGER_GIT before it sources ledger.sh' \
    "$(sed -n '/^fixture ledger-writer$/,/^\. \/srv\/deploy-test\/orbit\/ledger-writer\/scripts\/lib\/deploy\/ledger\.sh$/p' \
        "${SCRIPT_DIR}/deploy-test.sh" | grep -xE 'deploy_ready|seams_ready GATE_LEDGER_GIT|\. /srv/.*')" \
    $'deploy_ready\nseams_ready GATE_LEDGER_GIT\n. /srv/deploy-test/orbit/ledger-writer/scripts/lib/deploy/ledger.sh'
equals 'deploy-test.sh checks the case and DOCS_ONLY_GIT before the classifier runs' \
    "$(sed -n '/^fixture real-classifier-seam$/,/\/real-classifier-seam\/scripts\/docs-only\.sh /p' \
        "${SCRIPT_DIR}/deploy-test.sh" | grep -xE 'deploy_ready|seams_ready DOCS_ONLY_GIT|.*/bin/bash .*')" \
    $'deploy_ready\nseams_ready DOCS_ONLY_GIT\n    /bin/bash /srv/deploy-test/orbit/real-classifier-seam/scripts/docs-only.sh "${MERGE_SHA}" 2>&1 9>&-)"'

sed -n -e '/^refuse() /p' -e '/^wipe_root() {$/,/^}$/p' -e '/^lay_deny_control() {$/,/^}$/p' \
    -e '/^wait_for_lock() {$/,/^}$/p' -e '/^refuse_a_left_root() {$/,/^}$/p' \
    "${SCRIPT_DIR}/deploy-test.sh" >"${T}/root-steps.sh"
# dt_dir_is_roots rc, function: runs it with rm, mkdir, install, flock and note_holder recording their argv
# in ${T}/argv instead; flock answers ${flock_rc:-0}, and dt_present ${present_rc:-1} for every path.
root_step() { (
    # shellcheck source=/dev/null
    . "${T}/root-steps.sh"
    : >"${T}/argv"
    dir_rc=$1
    dt_dir_is_roots() { return "${dir_rc}"; }
    dt_present() { return "${present_rc:-1}"; }
    rm() { printf 'rm %s\n' "$*" >>"${T}/argv"; }
    mkdir() { printf 'mkdir %s\n' "$*" >>"${T}/argv"; }
    install() { printf 'install %s\n' "$*" >>"${T}/argv"; }
    flock() { printf 'flock %s\n' "$*" >>"${T}/argv"; return "${flock_rc:-0}"; }
    note_holder() { printf 'note_holder\n' >>"${T}/argv"; }
    # shellcheck disable=SC2034 # read by lay_deny_control
    FAKES=/committed
    ("$2") 2>&1
    printf 'rc=%s\n' "$?"
); }
# shellcheck disable=SC2016 # the hint names the command, unexpanded
WIPE_HINT='count it with `find /srv/deploy-test/orbit | wc -l`, then remove it as decision deploy-test-runs-literal-paths-under-one-root says'
equals 'wipe_root refuses a root that is no longer root'"'"'s alone, naming the recovery' "$(root_step 1 wipe_root)" \
    "deploy-test: REFUSED: /srv/deploy-test/orbit or its parent is no longer root's alone, so it is left for a person: ${WIPE_HINT}"$'\n''rc=1'
equals 'and it removes nothing' "$(cat "${T}/argv")" ''
root_step 0 wipe_root >/dev/null
equals 'a root that is root'"'"'s alone is removed by its literal path' "$(cat "${T}/argv")" 'rm -rf -- /srv/deploy-test/orbit'

# The caller's wipe on real directories, through a copy of the lib that takes this uid for root's.
sed 's/= "0 \$2" \]$/= "'"$(id -u)"' $2" ]/' "${SCRIPT_DIR}/lib/gate/deploy-test-guards.sh" >"${T}/guards-uid.sh"
equals 'the uid copy of the lib checks this uid' "$(grep -cF "= \"$(id -u) \$2\" ]" "${T}/guards-uid.sh")" 1
# shellcheck disable=SC2016 # the fake's own text
printf '%s\n' 'mkdir -m "$2" "$1/orbit" && mkdir -p "$1/orbit/case/bin" && : >"$1/orbit/case/bin/f"' 'exit "$3"' >"${T}/fake-harness.sh"
# run_mutant's own lines from its wait to its wipe, aimed at "${parent}" instead of /srv/deploy-test.
sed -n '/^    wait "\${pid}"$/,/^    dt_wipe_left_root /p' "${SCRIPT_DIR}/deploy-mutants.sh" \
    | sed 's#/srv/deploy-test#"${parent}"#g' >"${T}/caller-tail.sh"
equals 'the caller tail is read from deploy-mutants.sh, from its wait to its wipe' \
    "$(sed -n '1p;$p' "${T}/caller-tail.sh" | paste -sd'|')" \
    '    wait "${pid}"|    dt_wipe_left_root "${parent}" "${parent}"/orbit "${parent}"/orbit.lock'
# <parent> <its mode> <the root's mode> <harness rc>: that tail, after a harness that only lays a root and exits rc.
caller_wipe() { (
    # shellcheck source=/dev/null
    . "${T}/guards-uid.sh"
    kill() { :; }
    mkdir -m "$2" "$1"
    bash -- "${T}/fake-harness.sh" "$1" "$3" "$4" &
    # shellcheck disable=SC2034 # read by the tail, which sets rc
    parent=$1 watcher='' pid=$! rc=unset
    # shellcheck source=/dev/null
    . "${T}/caller-tail.sh" >"${T}/tail.out" 2>&1
    wipe_rc=$?
    printf 'harness rc=%s\n%s\n' "${rc}" "$(cat "${T}/tail.out")"
    printf 'wipe rc=%s, root there: %s\n' "${wipe_rc}" "$(yes_no dt_present "$1/orbit/case/bin/f")"
); }
for rc in 137 124; do
    equals "a caller's wipe after a harness that exited ${rc} removes the left root" "$(caller_wipe "${T}/w${rc}" 755 700 "${rc}")" \
        "harness rc=${rc}"$'\n'"deploy-test: removing ${T}/w${rc}/orbit, 4 entries"$'\nwipe rc=0, root there: no'
done
refused() { # <parent>: what caller_wipe prints when its wipe refuses
    printf 'harness rc=137\ndeploy-test: REFUSED: %s/orbit or its parent is no longer root'"'"'s alone, so it is left for a person: count it with `find %s/orbit | wc -l`, then remove it as decision deploy-test-runs-literal-paths-under-one-root says\nwipe rc=1, root there: yes' "$1" "$1"
}
equals "a caller's wipe refuses a root whose parent is not root's alone, and leaves it" \
    "$(caller_wipe "${T}/w775" 775 700 137)" "$(refused "${T}/w775")"
equals "a caller's wipe refuses a root that is not mode 700, and leaves it" \
    "$(caller_wipe "${T}/w755" 755 755 137)" "$(refused "${T}/w755")"
equals 'lay_deny_control refuses a deny-control dir that is not root 0700' "$(root_step 1 lay_deny_control | tail -2)" \
    'deploy-test: REFUSED: /srv/deploy-test/deny-control is not a real directory, root-owned and mode 0700'$'\n''rc=1'
equals 'and lays no target' "$(grep -c '^install ' "${T}/argv")" 0
root_step 0 lay_deny_control >/dev/null
equals 'a missing target is laid from the committed copy, root 0755' "$(grep '^install ' "${T}/argv")" \
    'install -o root -g root -m 0755 /committed/deny-control/target.sh /srv/deploy-test/deny-control/orbit-target.sh'
# shellcheck disable=SC2016 # the recovery names the commands, unexpanded
DIFFERS_HINT='read both with `cmp scripts/test-bin/deny-control/target.sh /srv/deploy-test/deny-control/orbit-target.sh`, then, as root, `rm /srv/deploy-test/deny-control/orbit-target.sh`, and the next run lays it again'
equals 'a target that differs from the committed copy is refused, naming the recovery' \
    "$(present_rc=0 root_step 0 lay_deny_control)" \
    "deploy-test: REFUSED: /srv/deploy-test/deny-control/orbit-target.sh differs from scripts/test-bin/deny-control/target.sh: ${DIFFERS_HINT}"$'\n''rc=1'
equals 'and nothing replaces it' "$(cat "${T}/argv")" ''

equals 'a lock held past the wait is refused, naming the holder file' "$(flock_rc=1 root_step 0 wait_for_lock)" \
    'deploy-test: REFUSED: another deploy-test run still holds /srv/deploy-test/orbit.lock after 900 s; /srv/deploy-test/orbit.holder names it'$'\n''rc=1'
equals 'and the wait is 900 s on the lock fd, noting no holder' "$(cat "${T}/argv")" 'flock -w 900 9'
equals 'a free lock is taken, then its holder noted' "$(root_step 0 wait_for_lock)$(cat "${T}/argv")" \
    'rc=0flock -w 900 9'$'\n''note_holder'
# shellcheck disable=SC2016 # the hint names the command, unexpanded
LEFT_HINT='count it with `find /srv/deploy-test/orbit | wc -l`, then remove it by hand as decision deploy-test-runs-literal-paths-under-one-root says'
equals 'a root an earlier run left is refused, naming the recovery' "$(present_rc=0 root_step 0 refuse_a_left_root)" \
    "deploy-test: REFUSED: /srv/deploy-test/orbit already exists, so an earlier run left it: ${LEFT_HINT}"$'\n''rc=1'
equals 'no root left behind passes' "$(root_step 0 refuse_a_left_root)" 'rc=0'

DENY="${SCRIPT_DIR}/deploy-test-deny-control.sh"
DC_PATH=/srv/deploy-test/deny-control/orbit-target.sh
# The 127 arm's message names /dev/fd/3 as text; every other mention is a call.
fd_calls() { grep -v '^    127) printf ' "$1" | grep -o -- '/dev/fd/' | wc -l; }
DC_LINES_WANT="$(cat <<'EOF'
[ -f /srv/deploy-test/deny-control/orbit-target.sh ] || { printf 'deploy-test-deny-control: target absent: run scripts/deploy-test.sh once, which lays it\n' >&2; exit 4; }
/usr/bin/cmp -s -- "${SCRIPT_DIR}/test-bin/deny-control/target.sh" /srv/deploy-test/deny-control/orbit-target.sh
timeout 60 /bin/bash /dev/fd/3 211 3< /srv/deploy-test/deny-control/orbit-target.sh
EOF
)"
if [ "$(grep -F -- 'orbit-target.sh' "${DENY}")" = "${DC_LINES_WANT}" ]; then
    pass 'the deny control names its target only in the two prechecks and the one fd 3 call'
else
    fail "the deny control names its target only in the two prechecks and the one fd 3 call: $(grep -nF -- 'orbit-target.sh' "${DENY}")"
fi
# The copies below rewrite the target, never this line, so it is pinned as written.
equals 'the deny control compares the target with the committed copy beside it' \
    "$(grep -cxF -- '/usr/bin/cmp -s -- "${SCRIPT_DIR}/test-bin/deny-control/target.sh" /srv/deploy-test/deny-control/orbit-target.sh' "${DENY}")" 1
equals 'the deny control reads /dev/fd/ once, in its one call' "$(fd_calls "${DENY}")" 1
if [ "$(grep -o -- "${DC_PATH}" "${DENY}" | wc -l)" -eq "$(grep -oE -- "(\[ -f |target\.sh\" |3< )${DC_PATH}" "${DENY}" | wc -l)" ] \
    && [ "$(grep -cx 'exit 1' "${SCRIPT_DIR}/test-bin/deny-control/target.sh")" -eq 1 ]; then
    pass 'the deny control never runs its target by the file name, and the target exits 1'
else
    fail "the deny control never runs its target by the file name, and the target exits 1: $(grep -n -- "${DC_PATH}" "${DENY}")"
fi
if [ "$(grep -c -e 'Refused:' -e 'runs a script from fd 3' "${DENY}")" -eq 0 ]; then
    pass 'the deny control quotes none of the GREEN refusal, so its own output never reads as one'
else
    fail "the deny control quotes none of the GREEN refusal, so its own output never reads as one: $(grep -n -e 'Refused:' -e 'runs a script from fd 3' "${DENY}")"
fi
sed "s#/srv/deploy-test/deny-control/orbit-target.sh#${T}/dc-absent/orbit-target.sh#g" "${DENY}" >"${T}/deny-copy.sh"
if [ "$(grep -c -- '/srv/deploy-test/deny-control/' "${T}/deny-copy.sh")" -ne 0 ] || [ "$(grep -cF -- "${T}/dc-absent/orbit-target.sh" "${T}/deny-copy.sh")" -eq 0 ]; then
    fail "a deny control whose target is absent says so (4), neither ran nor refused: the copy was not rewritten: $(grep -n -- 'orbit-target' "${T}/deny-copy.sh")"
else
    OUT="$(/bin/bash "${T}/deny-copy.sh" 2>&1)"; RC=$?
    if [ "${RC}" -eq 4 ] && [[ "${OUT}" == *'target absent'* && "${OUT}" != *'did NOT refuse'* && "${OUT}" != *'read the refusal'* ]]; then
        pass 'a deny control whose target is absent says so (4), neither ran nor refused'
    else
        fail "a deny control whose target is absent says so (4), neither ran nor refused: rc ${RC}: ${OUT}"
    fi
fi
# These copies run a ${T} target by its file name: no fd 3 call, nothing in /srv/deploy-test/deny-control.
mkdir -p "${T}/dcr/test-bin/deny-control" "${T}/dcn" "${T}/dc-ran" "${T}/dc-differs" || exit 1
cp -- "${SCRIPT_DIR}/test-bin/deny-control/target.sh" "${T}/dcr/test-bin/deny-control/target.sh" || exit 1
cp -- "${SCRIPT_DIR}/test-bin/deny-control/target.sh" "${T}/dc-ran/orbit-target.sh" || exit 1
printf '#!/bin/bash\nexit 97\n' >"${T}/dc-differs/orbit-target.sh" || exit 1
by_name_copy() {
    sed -e "s#${DC_PATH}#${T}/$1/orbit-target.sh#g" \
        -e 's#^timeout 60 /bin/bash /dev/fd/3 211 3< \(.*\)$#timeout 60 /bin/bash \1 211#' "${DENY}" >"${T}/dcr/deny-$1.sh"
    [ "$(fd_calls "${T}/dcr/deny-$1.sh")" -eq 0 ] && ! grep -q -- '/srv/deploy-test/deny-control/' "${T}/dcr/deny-$1.sh" \
        && [ "$(grep -cxF -- "timeout 60 /bin/bash ${T}/$1/orbit-target.sh 211" "${T}/dcr/deny-$1.sh")" -eq 1 ]
}
if ! by_name_copy dc-ran; then
    fail "a deny control whose target ran says the guard did NOT refuse (3): the copy was not rewritten: $(grep -n -- 'timeout 60' "${T}/dcr/deny-dc-ran.sh")"
else
    OUT="$(/bin/bash "${T}/dcr/deny-dc-ran.sh" 2>&1)"; RC=$?
    if [ "${RC}" -eq 3 ] && [[ "${OUT}" == *'did NOT refuse'* && "${OUT}" != *'read the refusal'* && "${OUT}" != *'absent'* ]]; then
        pass 'a deny control whose target ran says the guard did NOT refuse (3)'
    else
        fail "a deny control whose target ran says the guard did NOT refuse (3): rc ${RC}: ${OUT}"
    fi
fi
if ! by_name_copy dc-differs; then
    fail "a deny control whose laid target differs from the committed copy says so (4): the copy was not rewritten: $(grep -n -- 'timeout 60' "${T}/dcr/deny-dc-differs.sh")"
else
    OUT="$(/bin/bash "${T}/dcr/deny-dc-differs.sh" 2>&1)"; RC=$?
    if [ "${RC}" -eq 4 ] && [[ "${OUT}" == *'differs'* && "${OUT}" != *'did NOT refuse'* && "${OUT}" != *'read the refusal'* ]]; then
        pass 'a deny control whose laid target differs from the committed copy says so (4)'
    else
        fail "a deny control whose laid target differs from the committed copy says so (4): rc ${RC}: ${OUT}"
    fi
fi
if ! by_name_copy dc-ran || ! cp -- "${T}/dcr/deny-dc-ran.sh" "${T}/dcn/deny-dc-ran.sh"; then
    fail 'a deny control with no committed copy beside it cannot compare (4): the copy was not rewritten'
else
    OUT="$(/bin/bash "${T}/dcn/deny-dc-ran.sh" 2>&1)"; RC=$?
    if [ "${RC}" -eq 4 ] && [[ "${OUT}" == *'cannot compare'* && "${OUT}" != *'did NOT refuse'* && "${OUT}" != *'read the refusal'* ]]; then
        pass 'a deny control with no committed copy beside it cannot compare (4)'
    else
        fail "a deny control with no committed copy beside it cannot compare (4): rc ${RC}: ${OUT}"
    fi
fi

# shellcheck source=scripts/lib/gate/harness-copy.sh
. "${SCRIPT_DIR}/lib/gate/harness-copy.sh"
mkdir -p "${T}/hc-src/sub" "${T}/hc-there" "${T}/hc-lsrc"
ln -s sub "${T}/hc-lsrc/l"
printf 'one\n' >"${T}/hc-src/sub/f"
lay() { # <dest> [<source>] -> its REFUSED line, then "|rc=<rc>"
    harness_copy "${2:-${T}/hc-src}" "${T}/$1" 2>"${T}/lay.err"
    local rc=$?
    printf '%s|rc=%s' "$(grep '^REFUSED' "${T}/lay.err")" "${rc}"
}
equals 'a harness copy is laid, sealed and passes its check' "$(lay hc-ok):$(find "${T}/hc-ok" -perm /222 | wc -l)" '|rc=0:0'
equals 'a harness copy onto a dir that exists is refused' "$(lay hc-there)" \
    "REFUSED: could not lay the harness copy ${T}/hc-there from ${T}/hc-src|rc=1"
chmod u+w "${T}/hc-ok/sub/f"
equals 'a harness copy with a writable file is refused' "$(harness_copy_check "${T}/hc-src" "${T}/hc-ok" 2>&1)" \
    "REFUSED: the harness copy ${T}/hc-ok is writable: ${T}/hc-ok/sub/f"
chmod a-w "${T}/hc-ok/sub/f"
equals 'a harness copy another uid owns is refused' "$(HARNESS_COPY_OWNER=4242; harness_copy_check "${T}/hc-src" "${T}/hc-ok" 2>&1)" \
    "REFUSED: the harness copy ${T}/hc-ok is not its runner's, uid 4242: ${T}/hc-ok"
printf 'two\n' >>"${T}/hc-src/sub/f"
equals 'a harness copy whose source changed since is refused' "$(harness_copy_check "${T}/hc-src" "${T}/hc-ok" 2>&1)" \
    "REFUSED: the harness copy ${T}/hc-ok differs from ${T}/hc-src: compare them with: diff -rq ${T}/hc-src ${T}/hc-ok"
equals 'a harness copy holding a symbolic link is refused' "$(lay hc-linked "${T}/hc-lsrc")" \
    "REFUSED: the harness copy ${T}/hc-linked holds a symbolic link, which the seal does not cover: ${T}/hc-linked/l|rc=1"
harness_copy_remove "${T}/hc-ok"
equals 'and a sealed copy is removed by its runner' "$(yes_no dt_present "${T}/hc-ok")" no

equals 'every run line in deploy-test.sh is under its own case' "$(dt_call_sites "${SCRIPT_DIR}/deploy-test.sh")" ''
equals 'deploy-test.sh lays exactly the cases its list names' \
    "$(dt_case_list "${SCRIPT_DIR}/deploy-test.sh" "${SCRIPT_DIR}/deploy-test-cases.txt")" ''

if [ "${fails}" -eq 0 ]; then
    printf '\ndeploy-test-guards-test: all checks passed\n'
    exit 0
fi
printf '\ndeploy-test-guards-test: %s check(s) failed\n' "${fails}" >&2
exit 1
