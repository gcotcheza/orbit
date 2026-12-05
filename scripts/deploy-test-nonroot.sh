#!/usr/bin/env bash
# The deploy-test cases that left the root-run suite, because each needs a generated
# or edited copy of a script. decision: deploy-test-runs-literal-paths-under-one-root
#
#   bash scripts/deploy-test-nonroot.sh     as any user but root
#
# rollback-record runs here. app-owned and e2e-preflight need root to chown a tree that
# root then runs, so they run nowhere until a harness without that shape exists.
set -uo pipefail
[ "$(id -u)" -ne 0 ] || { printf 'deploy-test-nonroot: REFUSED: run as a user other than root.\n' >&2; exit 1; }
umask 022

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
RUNBOOK="${DEPLOY_MD:-${SCRIPT_DIR}/../.claude/commands/deploy.md}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/orbit-deploy-test-nonroot.XXXXXXXX")" || exit 1
trap 'rm -rf -- "${WORK:?}"' EXIT

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }

contains() {
    case "$2" in
        *"$3"*) pass "$1" ;;
        *) fail "$1 — no [$3] in:"$'\n'"$2" ;;
    esac
}

absent() {
    case "$2" in
        *"$3"*) fail "$1 — [$3] is there and must not be:"$'\n'"$2" ;;
        *) pass "$1" ;;
    esac
}

equals() {
    if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi
}

# --- rollback-record: the runbook's two rollback blocks, run as edited copies ---
RB_A="${WORK}/rollback-fence-a.sh"
RB_B="${WORK}/rollback-fence-b.sh"
RB_SRC="${WORK}/rollback-src"
RB_FILE="${RB_SRC}/orbit-rollback-summary.sh"
rb_fence() {
    awk -v want="$1" '/^```bash$/ { inb = 1; buf = ""; next }
        /^```$/ && inb { inb = 0; if (index(buf, want)) { n++; out = buf }; next }
        inb { buf = buf $0 "\n" }
        END { if (n != 1) exit 1; printf "%s", out }' "${RUNBOOK}"
}
if ! rb_fence 'summary.sh >/var/lib/fleet/deploy-src/orbit-rollback-summary.sh' >"${RB_A}"; then
    fail 'the rollback record copy is not exactly one bash block in deploy.md'
elif ! rb_fence 'deploy_record_rollback' >"${RB_B}"; then
    fail 'the rollback record run is not exactly one bash block in deploy.md'
else
    RB_TEXT=$(cat -- "${RB_A}" "${RB_B}")
    absent 'the rollback record takes no random directory' "${RB_TEXT}" 'mktemp'
    equals 'every path it names under deploy-src is a fixed literal' \
        "$(grep -ohE "/var/lib/fleet/deploy-src[^ '\";)|]*" "${RB_A}" "${RB_B}" | sort -u | tr '\n' ' ')" \
        '/var/lib/fleet/deploy-src /var/lib/fleet/deploy-src/orbit-rollback-summary.sh '
    absent 'the block that writes the copy never runs it' "$(cat -- "${RB_A}")" 'deploy_record_rollback'
    contains 'the other sources it by that path in a child shell' "$(cat -- "${RB_B}")" \
        "bash -c '. /var/lib/fleet/deploy-src/orbit-rollback-summary.sh && deploy_record_rollback"
    absent 'and never through a positional parameter' "${RB_TEXT}" '$1'
    # summary.sh's root-only check judges BASH_SOURCE[last]; sourced from a saved block, that is the block's file.
    printf '%s\n' '[ "${BASH_SOURCE[-1]}" = "${BASH_SOURCE[0]}" ] || { echo "REFUSED: judged ${BASH_SOURCE[-1]}"; return 1; }' \
        'deploy_record_rollback() { echo "RECORDED $1 $2 ${ROOT} $(stat -c %a -- "${BASH_SOURCE[0]}")"; }' \
        >"${WORK}/rollback-summary-stub.sh"
    RB_UID=$(id -u)
    sed -E -i -e "s#git -C / --git-dir=[^ ]+ show [^ ]+#cat -- ${WORK}/rollback-summary-stub.sh#" \
        -e "s#(\\) in .?)0([\\ ])#\\1${RB_UID}\\2#" \
        -e "s#/var/lib/fleet/deploy-src#${RB_SRC}#g" "${RB_A}"
    sed -E -i -e 's#git-as orbit -C /var/www/orbit rev-parse --verify HEAD#printf %s rollbacktarget-sha#' \
        -e "s#(= .)0( 600.)#\\1${RB_UID}\\2#" \
        -e "s#/var/lib/fleet/deploy-src#${RB_SRC}#g" "${RB_B}"
    if grep -qE '/var/lib/fleet|git-as |git -C ' "${RB_A}" "${RB_B}" \
        || ! grep -qF "in ${RB_UID}\\ d" "${RB_A}" || ! grep -qF "= '${RB_UID} 600'" "${RB_B}"; then
        fail 'the rollback record stand-in still names the real folder, git or root, so it was not run'
    else
        mkdir -m 755 -- "${RB_SRC}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1 && bash -- "${RB_B}" 2>&1)
        contains 'the rollback record runs from a 600 copy at its fixed path' "${RB_OUT}" \
            'RECORDED rollbacktarget-sha runbook /var/www/orbit 600'
        equals 'and removes it on the way out' "$(ls -A -- "${RB_SRC}")" ''
        printf 'deploy_record_rollback() { echo PLANTED; }\n' >"${RB_FILE}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1)
        contains 'a copy already there is refused' "${RB_OUT}" \
            'REFUSED: orbit-rollback-summary.sh is already there; read it, remove it, start again'
        equals 'and it is left for a person to read' "$(cat -- "${RB_FILE}")" 'deploy_record_rollback() { echo PLANTED; }'
        rm -f -- "${RB_FILE}"
        ln -s -- "${RB_SRC}/nowhere" "${RB_FILE}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1)
        contains 'a dangling symlink there is refused' "${RB_OUT}" \
            'REFUSED: orbit-rollback-summary.sh is already there; read it, remove it, start again'
        equals 'and it is left, with nothing written through it' "$(ls -A -- "${RB_SRC}")" 'orbit-rollback-summary.sh'
        rm -f -- "${RB_FILE}"
        grep -v '^  umask 077$' "${RB_A}" >"${WORK}/rollback-fence-a-umask.sh"
        RB_OUT=$(umask 022 && bash -- "${WORK}/rollback-fence-a-umask.sh" 2>&1 && bash -- "${RB_B}" 2>&1)
        contains 'a copy that is not root 600 is refused' "${RB_OUT}" 'REFUSED: orbit-rollback-summary.sh is not root 600'
        absent 'and it is not sourced' "${RB_OUT}" 'RECORDED'
        equals 'and it is removed' "$(ls -A -- "${RB_SRC}")" ''
        chmod 775 -- "${RB_SRC}"
        RB_OUT=$(bash -- "${RB_A}" 2>&1)
        contains 'a deploy-src others can write to is refused' "${RB_OUT}" \
            "REFUSED: ${RB_SRC} is not writable by root alone"
        equals 'and nothing is written there' "$(ls -A -- "${RB_SRC}")" ''
    fi
fi

if [ "${fails}" -eq 0 ]; then
    printf '\ndeploy-test-nonroot: all checks passed\n'
    exit 0
fi
printf '\ndeploy-test-nonroot: %s check(s) failed\n' "${fails}" >&2
exit 1
