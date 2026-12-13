# shellcheck shell=bash
# Without -k, timeout waits forever on a child that outlives its TERM (GNU and uutils alike).
# Call it as `run_capped ... &`: exec makes $! the session leader, and run_capped_stop $! ends all of it.
RUN_CAPPED_GRACE=10

run_capped() { # <seconds> <command...>
    exec setsid timeout -k "${RUN_CAPPED_GRACE}" "$@"
}

# The session, not the group: a nested timeout leaves the group, and the traps above it wait on it.
run_capped_stop() { # <pid of a `run_capped ... &`>
    pkill -TERM -s "$1"
}

# pkill lists the session before it signals it, so a child forked in between outlives one pass and refills the dir.
run_capped_drop() { # <pid of a `run_capped ... &`, or ''> <dir to remove, or ''>
    local tries=0
    if [ -n "$1" ]; then
        run_capped_stop "$1"
        wait "$1" 2>/dev/null
        while pgrep -s "$1" >/dev/null && [ "${tries}" -lt 50 ]; do
            pkill -KILL -s "$1"
            tries=$((tries + 1))
            sleep 0.1
        done
        ! pgrep -s "$1" >/dev/null || printf 'run-capped: session %s still had processes after %s KILL passes\n' "$1" "${tries}" >&2
    fi
    [ -z "$2" ] || rm -rf -- "$2"
}

# 124 and 137 are timeout's own endings; a run stopped early by its caller can end either way too.
run_capped_timed_out() { # <rc>
    [ "$1" -eq 124 ] || [ "$1" -eq 137 ]
}
