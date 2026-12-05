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

# 124 and 137 are timeout's own endings; a run stopped early by its caller can end either way too.
run_capped_timed_out() { # <rc>
    [ "$1" -eq 124 ] || [ "$1" -eq 137 ]
}
