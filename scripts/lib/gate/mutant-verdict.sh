# shellcheck shell=bash
# How scripts/deploy-mutants.sh reads one mutant's run, apart from it so scripts/mutant-verdict-test.sh can run it on fakes.
# docs/DECISIONS.md, deploy-test-runs-literal-paths-under-one-root
MUTANT_STOP=3

# A check name must end where the harness ends it, or a name another one starts
# with answers for it. These six are how fail()'s callers end one.
find_red() {
    local name=$2 line
    while IFS= read -r line; do
        case ${line} in
            "FAIL ${name}" | "FAIL ${name},"* | "FAIL ${name}:"* | "FAIL ${name} ("* \
                | "FAIL ${name} — "* | "FAIL ${name} is ["*)
                printf '%s\n' "${line}"
                return 0
                ;;
        esac
    done <"$1"
    return 1
}

all_red() {
    local log=$1 expect
    shift
    for expect in "$@"; do
        find_red "${log}" "${expect}" >/dev/null || return 1
    done
}

# The suite that scores a mutant of <target>; guards_mutant and deploy_test_mutant set the two flags.
mutant_harness() { # <target>
    local h=deploy-test.sh
    [ "$1" = verify.sh ] && h=verify-test.sh
    [ "$1" = lib/gate/deploy-test-guards.sh ] && h=deploy-test-guards-test.sh
    [ -z "${GUARDS_HARNESS:-}" ] || h=deploy-test-guards-test.sh
    if [ "$1" = lib/gate/deploy-lib.sh ]; then
        h=deploy-lib-test.sh
    elif [ "$1" = check.sh ] && [ -z "${DEPLOY_TEST_HARNESS:-}" ]; then
        h=check-test.sh
    fi
    printf '%s\n' "${h}"
}

# One row per expected check; returns 0 caught, 1 missed, MUTANT_STOP when the test broke instead of judging.
mutant_verdict() { # <name> <log> <rc> <expected check...>
    local name=$1 log=$2 rc=$3 expect red missed=0
    shift 3
    if [ "${rc}" -ne 0 ] && ! grep -q '^FAIL ' "${log}"; then
        printf 'STOPPED %s: the test exited %s without one FAIL line, so it broke and judged nothing; its last lines:\n' "${name}" "${rc}"
        tail -n 5 "${log}"
        return "${MUTANT_STOP}"
    fi
    for expect in "$@"; do
        red="$(find_red "${log}" "${expect}")"
        if [ "${rc}" -ne 0 ] && [ -n "${red}" ]; then
            printf 'red  %s | %s\n' "${name}" "${red%% — *}"
        else
            printf 'GREEN %s | [%s] never failed (test rc=%s)\n' "${name}" "${expect}" "${rc}"
            missed=1
        fi
    done
    return "${missed}"
}

# How a run ended, for the stop on a left root: a KILL means its EXIT trap, wipe_root, never ran.
mutant_run_end() { # <harness rc> <seconds it ran>
    case $1 in
        137) printf ', whose harness was killed after %ss, before its wipe ran (rc 137: its TERM did not end it inside the grace)' "$2" ;;
        124) printf ', whose harness hit its timeout after %ss (rc 124; its wipe line below says whether wipe_root ran)' "$2" ;;
    esac
}

# Read under the suite's own lock, so a root another run is using now is not called left.
mutant_root_absent() { # <literal run root> <its lock file> <when>
    { [ ! -e "$1" ] && [ ! -L "$1" ]; } && return 0
    { /usr/bin/flock -w 900 8 && [ ! -e "$1" ] && [ ! -L "$1" ]; } 8>>"$2" && return 0
    printf 'STOPPED %s: %s exists, and every later deploy-test.sh run would refuse on it; count it with `find %s | wc -l`, then remove it as decision deploy-test-runs-literal-paths-under-one-root says\n' "$3" "$1" "$1"
    return "${MUTANT_STOP}"
}

# The harness log dies with the work dir, so a left root's only trace is what this prints.
mutant_left_root_log() { # <harness log>
    local wipe
    [ -f "$1" ] || { printf 'its log: missing, %s\n' "$1"; return 0; }
    wipe="$(grep -E '^deploy-test: (removing|REFUSED)' "$1")"
    printf 'its wipe line: %s\n' "${wipe:-none, so wipe_root never printed}"
    printf 'its last 40 lines:\n'
    tail -n 40 "$1"
}
