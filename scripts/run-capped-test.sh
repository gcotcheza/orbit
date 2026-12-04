#!/usr/bin/env bash
# Guards scripts/lib/gate/run-capped.sh with children that ignore TERM, in a temp directory only.
#
#   scripts/run-capped-test.sh
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/gate/run-capped.sh
. "${RUN_CAPPED_LIB:-${SCRIPT_DIR}/lib/gate/run-capped.sh}"
RUN_CAPPED_GRACE=2
WATCHDOG=20

W="$(mktemp -d)" || exit 1
trap 'rm -rf "${W:?}"' EXIT

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }

printf '%s\n' "trap '' TERM" 'printf "%s\n" "$$" >"$1"' 'while :; do sleep 0.1; done' >"${W}/stubborn.sh"

# <pid> <case>: waits at most WATCHDOG seconds, then kills the group itself and fails the case.
bounded_wait() {
    local pid=$1 i
    for ((i = 0; i < WATCHDOG * 10; i++)); do
        kill -0 "${pid}" 2>/dev/null || { wait "${pid}"; RC=$?; return 0; }
        sleep 0.1
    done
    kill -9 -- -"${pid}" 2>/dev/null
    wait "${pid}" 2>/dev/null
    fail "$2: still running after ${WATCHDOG}s"
    return 1
}

child_gone() { # <pidfile> <case>
    local child
    child=$(cat "$1" 2>/dev/null)
    if [ -z "${child}" ]; then
        fail "$2: the child never started"
    elif kill -0 "${child}" 2>/dev/null; then
        kill -9 "${child}" 2>/dev/null
        fail "$2: the child outlived the cap"
    else
        pass "$2: and the child is gone"
    fi
}

start=${SECONDS}
run_capped 1 bash -- "${W}/stubborn.sh" "${W}/1.pid" &
if bounded_wait $! '1 a child that ignores TERM is ended at its own timeout'; then
    run_capped_timed_out "${RC}" && pass "1 a child that ignores TERM is ended at its own timeout (rc ${RC}, $((SECONDS - start))s)" \
        || fail "1 the rc ${RC} does not read as timed out"
fi
child_gone "${W}/1.pid" 1

run_capped 60 bash -- "${W}/stubborn.sh" "${W}/2.pid" &
pid=$!
for ((i = 0; i < 50; i++)); do [ -s "${W}/2.pid" ] && break; sleep 0.1; done
run_capped_stop "${pid}"
bounded_wait "${pid}" '2 the caller stopping the run ends a child that ignores TERM' \
    && pass '2 the caller stopping the run ends a child that ignores TERM'
child_gone "${W}/2.pid" 2

CAPPED_SEEN=from-caller run_capped 5 sh -c 'printf %s "${CAPPED_SEEN:-}"' >"${W}/3.out" &
bounded_wait $! '3 env' && [ "$(cat "${W}/3.out")" = from-caller ] \
    && pass '3 an assignment before run_capped reaches the command' \
    || fail "3 an assignment before run_capped did not reach the command: [$(cat "${W}/3.out")]"

run_capped 5 sh -c 'exit 3' &
bounded_wait $! '4 rc' && [ "${RC}" -eq 3 ] && ! run_capped_timed_out "${RC}" \
    && pass "4 a command's own exit status comes back and is not a timeout" \
    || fail "4 expected rc 3, got ${RC:-none}"

# deploy-test.sh's shape: an EXIT trap that wipes its root, and a stall under a timeout of its own.
printf '%s\n' 'mkdir "$1"' 'trap "rm -rf \"\$1\"; printf wiped >\"\$1.trap\"" EXIT' "trap 'exit 143' TERM" \
    "/usr/bin/timeout $((WATCHDOG + 10)) /bin/sleep $((WATCHDOG + 10))" >"${W}/nested.sh"
run_capped 60 bash -- "${W}/nested.sh" "${W}/5.root" &
pid=$!
for ((i = 0; i < 50; i++)); do pgrep -s "${pid}" -x sleep >/dev/null && break; sleep 0.1; done
pgrep -s "${pid}" -x sleep >/dev/null || fail '5 the stall never started'
run_capped_stop "${pid}"
if bounded_wait "${pid}" '5 a stall under its own timeout'; then
    if [ ! -e "${W}/5.root" ] && [ "$(cat "${W}/5.root.trap" 2>/dev/null)" = wiped ]; then
        pass '5 stopping the run reaches a stall under its own timeout: root removed, trap log wiped'
    else
        fail "5 the EXIT trap never ran: root $([ -e "${W}/5.root" ] && echo left || echo gone), trap log [$(cat "${W}/5.root.trap" 2>/dev/null)]"
    fi
fi

# deploy-test.sh's own TERM and INT traps, with a slow wipe that a second TERM lands in.
TRAPS="$(grep -xE "trap '.*' (TERM|INT)" "${SCRIPT_DIR}/deploy-test.sh")"
[ "$(grep -c . <<<"${TRAPS}")" -eq 2 ] || fail "6 deploy-test.sh has not exactly one TERM and one INT trap: [${TRAPS}]"
printf '%s\n' 'mkdir "$1"' 'wipe() { : >"$1.wiping"; sleep 1; rm -rf "$1"; printf wiped >"$1.trap"; }' 'trap "wipe \"\$1\"" EXIT' \
    "${TRAPS}" ': >"$1.ready"' 'while :; do sleep 0.1; done' >"${W}/twice.sh"
bash -- "${W}/twice.sh" "${W}/6.root" &
pid=$!
for ((i = 0; i < 50; i++)); do [ -e "${W}/6.root.ready" ] && break; sleep 0.1; done
kill -TERM "${pid}"
for ((i = 0; i < 50; i++)); do [ -e "${W}/6.root.wiping" ] && break; sleep 0.1; done
[ -e "${W}/6.root.wiping" ] || fail '6 the first TERM never started the wipe'
kill -TERM "${pid}" 2>/dev/null
if bounded_wait "${pid}" '6 a second TERM'; then
    if [ ! -e "${W}/6.root" ] && [ "$(cat "${W}/6.root.trap" 2>/dev/null)" = wiped ]; then
        pass '6 a second TERM during the wipe leaves it to finish: root removed, trap log wiped'
    else
        fail "6 a second TERM cut the wipe short: root $([ -e "${W}/6.root" ] && echo left || echo gone), trap log [$(cat "${W}/6.root.trap" 2>/dev/null)]"
    fi
fi

[ "${fails}" -eq 0 ] || { printf '%s case(s) failed\n' "${fails}" >&2; exit 1; }
printf 'run-capped: all cases passed\n'
