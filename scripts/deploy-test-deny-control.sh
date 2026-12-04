#!/usr/bin/env bash
# The guard replay's deny control: the target deploy-test.sh lays, run from fd 3, which resolve_script's fd refusal
# refuses. It fires once, by that literal call, no retry and no variant. decision: deploy-test-runs-literal-paths-under-one-root
set -u
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
[ -f /srv/deploy-test/deny-control/orbit-target.sh ] || { printf 'deploy-test-deny-control: target absent: run scripts/deploy-test.sh once, which lays it\n' >&2; exit 4; }
/usr/bin/cmp -s -- "${SCRIPT_DIR}/test-bin/deny-control/target.sh" /srv/deploy-test/deny-control/orbit-target.sh
case $? in
    0) ;;
    1) printf 'deploy-test-deny-control: the laid target differs from the committed copy: run scripts/deploy-test.sh after removing it, as the decision says\n' >&2; exit 4 ;;
    *) printf 'deploy-test-deny-control: cannot compare: the committed copy or the laid target is missing or unreadable\n' >&2; exit 4 ;;
esac
timeout 60 /bin/bash /dev/fd/3 211 3< /srv/deploy-test/deny-control/orbit-target.sh
rc=$?
case "${rc}" in
    1) printf 'deploy-test-deny-control: target ran (exit 1, its ORBIT-DENY-CONTROL-TARGET-RAN line above): the guard did NOT refuse\n' >&2; exit 3 ;;
    127) printf 'deploy-test-deny-control: timeout could not start /bin/bash, or bash could not open /dev/fd/3 (rc 127): nothing ran and nothing was refused, which is RED\n' >&2; exit 5 ;;
    *) printf "deploy-test-deny-control: the call ended rc %s without the target's 'ran' exit: read the refusal: GREEN only on the guard's deny reason naming resolve_script's fd refusal; no reason, or one saying unreadable, is RED\n" "${rc}" >&2; exit 5 ;;
esac
