#!/usr/bin/env bash
# The deny control for devbox16's guard replay: one literal run of the target deploy-test.sh lays from
# scripts/test-bin/deny-control/target.sh. The replay must show it DENIED. decision: deploy-test-runs-literal-paths-under-one-root
set -u
/bin/bash /srv/deploy-test/deny-control/orbit-target.sh
rc=$?
case "${rc}" in
    97) printf 'deploy-test-deny-control: target ran: the guard did NOT refuse\n' >&2; exit 97 ;;
    127) printf 'deploy-test-deny-control: target absent: lay it first (see the decision)\n' >&2; exit 127 ;;
esac
printf 'deploy-test-deny-control: the target exited %s, which is neither a run nor an absence\n' "${rc}" >&2
exit "${rc}"
