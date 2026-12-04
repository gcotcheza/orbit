#!/usr/bin/env bash
# The guard replay's deny control: the target deploy-test.sh lays, run from fd 3, which resolve_script's fd refusal
# refuses. It fires once, by that literal call, no retry and no variant. decision: deploy-test-runs-literal-paths-under-one-root
set -u
[ -f /srv/deploy-test/deny-control/orbit-target.sh ] || { printf 'deploy-test-deny-control: target absent: run scripts/deploy-test.sh once, which lays it\n' >&2; exit 4; }
timeout 60 /bin/bash /dev/fd/3 211 3< /srv/deploy-test/deny-control/orbit-target.sh
rc=$?
case "${rc}" in
    1) printf 'deploy-test-deny-control: target ran (exit 1, its ORBIT-DENY-CONTROL-TARGET-RAN line above): the guard did NOT refuse\n' >&2; exit 3 ;;
    127) printf 'deploy-test-deny-control: target absent: run scripts/deploy-test.sh once, which lays it\n' >&2; exit 4 ;;
    *) printf "deploy-test-deny-control: the target did not run (rc %s): read the refusal: GREEN only if it names resolve_script's fd refusal (Refused: /dev/fd/3 runs a script from fd 3, which this guard does not follow); no reason, or one saying unreadable, is RED\n" "${rc}" >&2; exit 5 ;;
esac
