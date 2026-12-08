#!/usr/bin/env bash
# Guards scripts/lib/gate/mutant-verdict.sh, how deploy-mutants.sh reads a mutant's run, on fakes only.
#
#   bash scripts/mutant-verdict-test.sh <tree>
set -uo pipefail

[ $# -eq 1 ] && [ -d "$1/scripts" ] || { printf 'usage: mutant-verdict-test.sh <tree with a scripts/ directory>\n' >&2; exit 2; }
SCRIPTS="$(cd -- "$1" && pwd -P)/scripts"
# shellcheck source=scripts/lib/gate/mutant-verdict.sh
. "${SCRIPTS}/lib/gate/mutant-verdict.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
equals() {
    if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi
}

verdict() { # <log text> <rc> <expected check>: prints its rows, then rc=<its status>
    printf '%s\n' "$1" >"${WORK}/run.log"
    mutant_verdict 'probe' "${WORK}/run.log" "$2" "$3"
    printf 'rc=%s\n' "$?"
}

OUT="$(verdict 'deploy-test: REFUSED: /srv/deploy-test/orbit already exists, so an earlier run left it' 1 'the named check')"
equals 'a run that exits 1 with no FAIL line stops the harness' "${OUT##*$'\n'}" "rc=${MUTANT_STOP}"
equals 'and says so first' "${OUT%%:*}" 'STOPPED probe'
case ${OUT} in *GREEN* | *'red  '*) fail "and it was counted as a row: ${OUT}" ;; *) pass 'and it is counted neither GREEN nor caught' ;; esac
case ${OUT} in *'already exists'*) pass 'and it quotes the run'"'"'s last lines' ;; *) fail "and it does not quote the run: ${OUT}" ;; esac
equals 'a run killed by its watcher with no FAIL line stops too' "$(verdict 'ok   a check' 143 'the named check' | tail -n 1)" "rc=${MUTANT_STOP}"

OUT="$(verdict 'FAIL another check — detail' 1 'the named check')"
equals 'a run whose only FAIL is another check is not caught' "${OUT}" $'GREEN probe | [the named check] never failed (test rc=1)\nrc=1'
OUT="$(verdict 'FAIL the named check two' 1 'the named check')"
equals 'nor is one whose FAIL merely starts with the name' "${OUT##*$'\n'}" 'rc=1'
OUT="$(verdict 'FAIL the named check — detail' 0 'the named check')"
equals 'nor is a named FAIL from a run that exited 0' "${OUT##*$'\n'}" 'rc=1'
OUT="$(verdict 'FAIL the named check — detail' 1 'the named check')"
equals 'a run that FAILs the named check is caught' "${OUT}" $'red  probe | FAIL the named check\nrc=0'

ROOT="${WORK}/deploy-test/orbit"
LOCK="${WORK}/deploy-test/orbit.lock"
mkdir -p "${WORK}/deploy-test"
OUT="$(mutant_root_absent "${ROOT}" "${LOCK}" 'after mutation 7, probe'; printf 'rc=%s' "$?")"
equals 'no run root left lets the next mutant start' "${OUT}" 'rc=0'
mkdir -m 0700 "${ROOT}"
OUT="$(mutant_root_absent "${ROOT}" "${LOCK}" 'after mutation 7, probe'; printf '\nrc=%s' "$?")"
equals 'a run root a mutant left stops the harness' "${OUT##*$'\n'}" "rc=${MUTANT_STOP}"
equals 'and names the mutant and the root' "${OUT%% exists*}" "STOPPED after mutation 7, probe: ${ROOT}"
rmdir "${ROOT}"
ln -s "${WORK}/nowhere" "${ROOT}"
equals 'a dangling link at the root stops it too' \
    "$(mutant_root_absent "${ROOT}" "${LOCK}" x >/dev/null; printf 'rc=%s' "$?")" "rc=${MUTANT_STOP}"
rm "${ROOT}"
mkdir -m 0700 "${ROOT}"
(
    exec 8>>"${LOCK}"
    /usr/bin/flock 8
    : >"${WORK}/held"
    sleep 1
    rmdir "${ROOT}"
) &
holder=$!
until [ -e "${WORK}/held" ]; do sleep 0.1; done
equals 'a root another run holds under the lock, then removes, is waited for, not called left' \
    "$(mutant_root_absent "${ROOT}" "${LOCK}" x; printf 'rc=%s' "$?")" 'rc=0'
wait "${holder}"

mkdir -m 0700 "${ROOT}"
OUT="$(mutant_root_absent "${ROOT}" "${LOCK}" "after mutation 74, probe$(mutant_run_end 137 612)")"
equals 'a root left by a KILLed run says the harness was killed before its wipe' "${OUT%%: ${ROOT} exists*}" \
    'STOPPED after mutation 74, probe, whose harness was killed after 612s, before its wipe ran (rc 137: its TERM did not end it inside the grace)'
equals 'and still names the count and the decision' "${OUT#*exists, }" \
    "and every later deploy-test.sh run would refuse on it; count it with \`find ${ROOT} | wc -l\`, then remove it as decision deploy-test-runs-literal-paths-under-one-root says"
equals 'a run that hit its timeout says so, and leaves the wipe to its wipe line' "$(mutant_run_end 124 600)" \
    ', whose harness hit its timeout after 600s (rc 124; its wipe line below says whether wipe_root ran)'
equals 'a run that ended by itself adds nothing' "$(mutant_run_end 1 30)$(mutant_run_end 143 30)" ''
rmdir "${ROOT}"

{ seq -f 'ok   %g' 1 50; printf 'deploy-test: removing /srv/deploy-test/orbit, 8595 entries\nrm: cannot remove x\n'; } >"${WORK}/left.log"
OUT="$(mutant_left_root_log "${WORK}/left.log")"
equals 'a left root quotes the run'"'"'s wipe line' "$(head -n 1 <<<"${OUT}")" \
    'its wipe line: deploy-test: removing /srv/deploy-test/orbit, 8595 entries'
equals 'and its last 40 lines, ending where the run ended' "$(sed -n '3p;$p' <<<"${OUT}" | paste -sd'|')" 'ok   13|rm: cannot remove x'
printf 'ok   a check\n' >"${WORK}/nowipe.log"
equals 'a run that never wiped says so' "$(mutant_left_root_log "${WORK}/nowipe.log" | head -n 1)" \
    'its wipe line: none, so wipe_root never printed'
equals 'a missing log says so, not that the wipe never ran' "$(mutant_left_root_log "${WORK}/no-such.log")" \
    "its log: missing, ${WORK}/no-such.log"

MUT="${SCRIPTS}/deploy-mutants.sh"
# The real list, run through stubs: per named check, how often its own suite and the other four print it.
# A gate loop names "$(basename "${gate}") ..." where a mutant names "check.sh ...", so both spellings count.
scored() { (
    # shellcheck disable=SC2329 # the list below calls them
    mutant() {
        local target=$2 suite check spelt n own other
        shift 3
        suite=$(mutant_harness "${target}")
        for check in "$@"; do
            spelt=$(printf '%s' "${check}" | sed 's/^\(check\|e2e\)\.sh /$(basename "${gate}") /')
            own=0 other=0
            for s in deploy-test.sh check-test.sh verify-test.sh deploy-test-guards-test.sh deploy-lib-test.sh; do
                n=$(($(grep -cF -- "${check}" "${SCRIPTS}/${s}") + $(grep -cF -- "${spelt}" "${SCRIPTS}/${s}")))
                if [ "${s}" = "${suite}" ]; then own=${n}; else other=$((other + n)); fi
            done
            printf '%s\t%s\t%s\t%s\t%s\n' "${own}" "${other}" "${suite}" "${target}" "${check}"
        done
    }
    # shellcheck disable=SC2329
    guards_mutant() { GUARDS_HARNESS=1 mutant "$@"; }
    # shellcheck disable=SC2329
    deploy_test_mutant() { DEPLOY_TEST_HARNESS=1 mutant "$@"; }
    eval "$(awk '/^(mutant|guards_mutant|deploy_test_mutant) /{ s = 1 } /^if \[ -n "\$\{ONLY\}" \]; then$/{ exit } s' "${MUT}")"
); }
scored >"${WORK}/scored.tsv"
equals 'every mutant in the list is read, one row or more each' \
    "$(($(wc -l <"${WORK}/scored.tsv") >= $(grep -cE '^ *(mutant|guards_mutant|deploy_test_mutant) ' "${MUT}")))" 1
equals 'no mutant is scored by a suite that lacks its named check while another suite has it' \
    "$(awk -F'\t' '$1 == 0 && $2 > 0 { print $3 ": " $5 }' "${WORK}/scored.tsv")" ''
equals 'the check gate'"'"'s four ledger mutants are scored by deploy-test.sh, which prints their checks' \
    "$(awk -F'\t' '$4 == "check.sh" && $3 == "deploy-test.sh" && $1 > 0' "${WORK}/scored.tsv" | wc -l)" 4
equals 'and run_mutant takes its suite from mutant_harness' \
    "$(grep -cxF '    harness="${dir}/scripts/$(mutant_harness "${target}")"' "${MUT}")" 1
equals 'deploy-mutants.sh checks the literal run root before each mutant' \
    "$(grep -cxF '    mutant_root_absent /srv/deploy-test/orbit /srv/deploy-test/orbit.lock "before mutation ${n}, ${name}" || exit "${MUTANT_STOP}"' "${MUT}")" 1
equals 'and after it, quoting the run when its root was left' \
    "$(grep -A1 -xF '    mutant_root_absent /srv/deploy-test/orbit /srv/deploy-test/orbit.lock "after mutation ${n}, ${name}$(mutant_run_end "${rc}" "$((SECONDS - started))")" \' "${MUT}" | tail -n 1)" \
    '        || { mutant_left_root_log "${log}"; exit "${MUTANT_STOP}"; }'
equals 'and once its run returned, with any rc, wipes a left root itself before that check' \
    "$(grep -cxF '. "${SCRIPT_DIR}/lib/gate/deploy-test-guards.sh"' "${MUT}"):$(grep -A3 -xF '    wait "${watcher}" 2>/dev/null' "${MUT}" | sed -n '3p;4s/ \/srv.*//p' | paste -sd'|')" \
    '1:    dt_wipe_left_root /srv/deploy-test /srv/deploy-test/orbit /srv/deploy-test/orbit.lock|    mutant_root_absent'
equals 'and copies each mutant from its sealed copies, never from the caller'"'"'s tree' \
    "$(grep -cxF 'harness_copy "${SCRIPT_DIR}" "${PRISTINE}" && harness_copy "${DEPLOY_LIB}" "${PRISTINE_LIB}" || exit 1' "${MUT}"):$(grep -cE '^ +cp .*"\$\{(SCRIPT_DIR|DEPLOY_LIB)\}' "${MUT}")" 1:0
equals 'and lays each mutant the runbook from its sealed copy, which verify-test.sh reads beside its scripts/' \
    "$(grep -cxF 'harness_copy "${SCRIPT_DIR%/*}/.claude/commands" "${PRISTINE_RUNBOOK}" || exit 1' "${MUT}"):$(grep -cxF '    mkdir -p "${dir}/.claude" && cp -r "${PRISTINE_RUNBOOK}" "${dir}/.claude/commands" || exit "${MUTANT_STOP}"' "${MUT}")" 1:1
equals 'and times each run from just before its launch' \
    "$(grep -A3 -xF '    started=${SECONDS}' "${MUT}" | tail -n 1)" '    TMPDIR="${dir}/tmp" DEPLOY_MD="${dir}/.claude/commands/deploy.md" \'
equals 'and reads each run through mutant_verdict, stopping on its stop' \
    "$(grep -cE '^    mutant_verdict "\$\{name\}" "\$\{log\}" "\$\{rc\}" "\$@"$|^        \*\) exit "\$\{MUTANT_STOP\}" ;;$' "${MUT}")" 2
equals 'and a slot turns that stop into the 255 that stops run_slots' \
    "$(grep -cE '^    \[ "\$\{rc\}" -eq '"${MUTANT_STOP}"' \] && return 255$' "${MUT}")" 1
equals 'and the watcher stops a run by its session, never by a kill of its own' \
    "$(grep -cE '^            all_red "\$\{log\}" "\$@" && \{ run_capped_stop "\$\{pid\}"; break; \}$' "${MUT}"):$(grep -c 'kill -- -' "${MUT}")" 1:0
SLOTS_SRC="$(awk '/^run_slots\(\) \{/{ s = 1 } s { print } s && /^}/{ exit }' "${MUT}")"
equals 'run_slots is read from deploy-mutants.sh as one function and nothing after it' \
    "$(grep -cE '^[[:alnum:]_]+\(\) \{' <<<"${SLOTS_SRC}"):$(head -n 1 <<<"${SLOTS_SRC}" | cut -d'(' -f1):$(tail -n 1 <<<"${SLOTS_SRC}")" \
    '1:run_slots:}'
eval "${SLOTS_SRC}"
equals 'and defines run_slots' "$(declare -F run_slots)" run_slots
fake_slot() { # <i> <dir> <"i:rc:delay" ...>: logs "<i> <slots live>", sleeps, returns; others 0 after 0.05s
    local rc=0 delay=0.05 s
    local -a specs
    read -ra specs <<<"$3"
    for s in "${specs[@]}"; do [ "${s%%:*}" = "$1" ] && { delay=${s##*:}; rc=${s#*:}; rc=${rc%%:*}; }; done
    : >"$2/live.$1"
    printf '%s %s\n' "$1" "$(compgen -G "$2/live.*" | wc -l)" >>"$2/ran"
    sleep "${delay}"
    rm -f "$2/live.$1"
    return "${rc}"
}
slots() { # <jobs> <count> <spec>: prints <rc>:<slots started, sorted>:<most slots live at once>
    local d rc
    d="$(mktemp -d "${WORK}/slots.XXXXXX")"
    run_slots "$1" "$2" fake_slot "${d}" "$3"
    rc=$?
    printf '%s:%s:%s' "${rc}" "$(cut -d' ' -f1 "${d}/ran" | sort -n | paste -sd' ')" "$(cut -d' ' -f2 "${d}/ran" | sort -n | tail -n 1)"
}
equals 'and run_slots starts no slot after a 255, one at a time' "$(slots 1 3 '2:255:0')" '255:1 2:1'
equals 'but runs every slot past any other failure, and says one failed' "$(slots 1 3 '2:7:0')" '1:1 2 3:1'
equals 'and two at a time runs each slot once, never three at once' "$(slots 2 5 '1:0:0.2')" '0:1 2 3 4 5:2'
OUT="$(slots 2 4 '1:1:0.2 2:255:0')"
equals 'and a slow slot failing after a fast 255 neither undoes the stop nor starts another' "${OUT%:*}" '255:1 2'

if [ "${fails}" -ne 0 ]; then
    printf '\nmutant-verdict-test: %s check(s) failed\n' "${fails}" >&2
    exit 1
fi
printf '\nmutant-verdict-test: all checks passed\n'
