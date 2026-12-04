#!/usr/bin/env bash
# Guards scripts/test-bin/.shim, the one door deploy-test.sh's fakes go through:
# its confinement, its fixed list of real tools, and that nothing shipped names it.
#   bash scripts/test-bin-test.sh      (deploy-test.sh runs it first)
# decision: deploy-test-fakes-go-through-a-committed-shim
set -uo pipefail
umask 022

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SHIM_DIR="${SCRIPT_DIR}/test-bin"

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
contains() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1 — no [$3] in:"$'\n'"$2" ;; esac; }
equals() { if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi; }

# shellcheck source=scripts/lib/gate/lane-work-dir.sh
. "${SCRIPT_DIR}/lib/gate/lane-work-dir.sh"
if [ -n "${DEPLOY_TEST_ROOT:-}" ]; then
    WORK="$(mktemp -d "${DEPLOY_TEST_ROOT}/orbit-deploy-test.XXXXXXXX")" || exit 1
else
    WORK="$(gate_lane_work_dir "${SCRIPT_DIR}/.." orbit-deploy-test)" || exit 1
fi
trap 'rm -rf "${WORK:?}"' EXIT

PIN_ALL=$(grep -rlE 'test-bin|FAKE_BIN' "${SCRIPT_DIR}/.." --exclude-dir=.git --exclude-dir=vendor \
    --exclude-dir=node_modules --exclude-dir=storage 2>/dev/null | sed "s|^${SCRIPT_DIR}/\.\./||")
equals 'the pin sees deploy-test.sh and the shim, so it is reading the tree' \
    "$(grep -cxE 'scripts/deploy-test\.sh|scripts/test-bin/\.shim' <<<"${PIN_ALL}")" '2'
PIN_OUT=$(grep -vxE 'scripts/deploy-(test|mutants)\.sh|scripts/test-bin-test\.sh|scripts/test-bin/.*|docs/DECISIONS\.md' <<<"${PIN_ALL}")
equals 'test-bin and FAKE_BIN are named only by deploy-test.sh, its mutants, the shim, its test and its decision' "${PIN_OUT}" ''
equals 'deploy-test.sh puts test-bin on PATH in one top-level line, and the fake dir nowhere' \
    "$(grep -cE '^[[:space:]]*PATH=.*test-bin' "${SCRIPT_DIR}/deploy-test.sh"):$(grep -cxF 'PATH="${SCRIPT_DIR}/test-bin:${PATH}"' "${SCRIPT_DIR}/deploy-test.sh"):$(grep -cE 'PATH="?[$]\{BIN\}' "${SCRIPT_DIR}/deploy-test.sh")" '1:1:0'
equals 'and this test puts nothing on PATH' "$(grep -cE '^[[:space:]]*PATH=' "${SCRIPT_DIR}/test-bin-test.sh")" '0'

T="${WORK}/shim-test"
mkdir -m 755 "${T}" "${T}/bin" "${T}/group-writable" "${T}/names"
printf '#!/bin/sh\necho "fake find $*"\n' >"${T}/bin/find"
chmod 0755 "${T}/bin/find"
shim_run() { OUT=$(env FAKE_BIN="$1" FAKE_BIN_ROOT="${WORK}" "${@:2}" 2>&1); RUN_RC=$?; }

shim_run "${T}/bin" "${SHIM_DIR}/find" -x
equals 'a fake in FAKE_BIN runs with its argv' "${RUN_RC}:${OUT}" '0:fake find -x'
shim_run "${WORK}/.." "${SHIM_DIR}/find" "${T}/bin" -maxdepth 0
contains 'a FAKE_BIN outside the work dir is refused' "${RUN_RC}:${OUT}" '126:test-bin: REFUSED: find: FAKE_BIN'
chmod 775 "${T}/group-writable"
shim_run "${T}/group-writable" "${SHIM_DIR}/find" "${T}/bin" -maxdepth 0
equals 'a group-writable FAKE_BIN is refused' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: find: ${T}/group-writable is group- or world-writable"
OUT=$(env FAKE_BIN="${T}/bin" FAKE_BIN_ROOT="${T}" "${SHIM_DIR}/find" "${T}/bin" -maxdepth 0 2>&1); RUN_RC=$?
equals 'a FAKE_BIN_ROOT that is not a deploy-test work dir is refused' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: find: FAKE_BIN_ROOT ${T} is not a deploy-test work dir"
LOOK="${T}/orbit-deploy-test.abcdefgh"
mkdir -m 755 "${LOOK}" "${LOOK}/bin"
OUT=$(env FAKE_BIN="${LOOK}/bin" FAKE_BIN_ROOT="${LOOK}" "${SHIM_DIR}/find" "${T}/bin" -maxdepth 0 2>&1); RUN_RC=$?
equals 'a look-alike work dir that is not 700 is refused' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: find: FAKE_BIN_ROOT ${LOOK} is not a 700 dir owned by uid $(id -u), as mktemp makes it"
if [ "$(id -u)" -eq 0 ]; then
    mkdir -m 755 "${T}/other-owner"
    /usr/bin/chown 65534 "${T}/other-owner"
    shim_run "${T}/other-owner" "${SHIM_DIR}/find" "${T}/bin" -maxdepth 0
    equals 'a FAKE_BIN another uid owns is refused' "${RUN_RC}:${OUT}" \
        "126:test-bin: REFUSED: find: ${T}/other-owner is not owned by uid 0"
fi
ln -s -- "${SHIM_DIR}/.shim" "${T}/names/true"
shim_run "${T}/bin" "${T}/names/true"
equals 'a name with no fake and no listed real tool is refused' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: true: no fake in ${T}/bin, and no real tool is listed for this name"
printf 'echo "target ran $*"\n' >"${T}/target.sh"
printf '#!/bin/bash\nexec /bin/bash -- "${DEPLOY_UNDER_TEST:?}" "$@"\n' >"${T}/bin/deploy-under-test"
chmod 0755 "${T}/bin/deploy-under-test"
shim_run "${T}/bin" DEPLOY_UNDER_TEST="${T}/target.sh" /bin/bash "${SHIM_DIR}/deploy-under-test" -x
equals 'deploy-under-test runs a target under the work dir with its argv' "${RUN_RC}:${OUT}" '0:target ran -x'
OUTSIDE=$(/usr/bin/realpath -e -- "${SCRIPT_DIR}/lib/gate/lane-work-dir.sh")
shim_run "${T}/bin" DEPLOY_UNDER_TEST="${OUTSIDE}" /bin/bash "${SHIM_DIR}/deploy-under-test" -x
equals 'deploy-under-test refuses a target outside the work dir' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: deploy-under-test: DEPLOY_UNDER_TEST ${OUTSIDE} is not under the work dir ${WORK}"
ln -s -- "${OUTSIDE}" "${T}/escape.sh"
shim_run "${T}/bin" DEPLOY_UNDER_TEST="${T}/escape.sh" /bin/bash "${SHIM_DIR}/deploy-under-test" -x
equals 'and one a link under the work dir points out of it' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: deploy-under-test: DEPLOY_UNDER_TEST ${OUTSIDE} is not under the work dir ${WORK}"
shim_run "${T}/bin" DEPLOY_UNDER_TEST="${T}/missing.sh" /bin/bash "${SHIM_DIR}/deploy-under-test" -x
equals 'and one that does not exist' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: deploy-under-test: DEPLOY_UNDER_TEST ${T}/missing.sh does not resolve"
mkdir -m 755 "${T}/other-fake"
printf '#!/bin/bash\nexec /bin/bash -- %s "$@"\n' "${OUTSIDE}" >"${T}/other-fake/deploy-under-test"
chmod 0755 "${T}/other-fake/deploy-under-test"
shim_run "${T}/other-fake" DEPLOY_UNDER_TEST="${T}/target.sh" /bin/bash "${SHIM_DIR}/deploy-under-test" -x
equals 'a deploy-under-test fake in any other form is refused' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: deploy-under-test: ${T}/other-fake/deploy-under-test is not the fixed deploy-under-test fake"
LINKS='chown curl deploy-under-test docker find gh git-as git-stalls gpg heavy-work'
FALLBACK='chown find'
equals 'test-bin links exactly these names to the shim' \
    "$(for f in "${SHIM_DIR}"/*; do printf '%s>%s ' "${f##*/}" "$(readlink -- "${f}")"; done)" \
    "$(for n in ${LINKS}; do printf '%s>.shim ' "${n}"; done)"
equals 'and the shim lets exactly these reach a real tool' \
    "$(grep -cxF "    ${FALLBACK// /|}) ;;" "${SHIM_DIR}/.shim")" '1'
mkdir -m 755 "${T}/empty"
for n in ${LINKS}; do
    OUT=$(env PATH=/nonexistent FAKE_BIN="${T}/empty" FAKE_BIN_ROOT="${WORK}" DEPLOY_UNDER_TEST="${T}/target.sh" \
        "${SHIM_DIR}/${n}" --version 2>&1); RUN_RC=$?
    case " ${FALLBACK} " in
        *" ${n} "*) contains "${n} with no fake reaches the real tool" "${RUN_RC}:${OUT}" "0:${n} " ;;
        *) equals "${n} with no fake is refused, never the real tool" "${RUN_RC}:${OUT}" \
            "126:test-bin: REFUSED: ${n}: no fake in ${T}/empty, and no real tool is listed for this name" ;;
    esac
done
ln -s -- /usr/bin/true "${T}/bin/curl"
shim_run "${T}/bin" "${SHIM_DIR}/curl" --version
equals 'a fake that is a symlink is refused, not passed to the real tool' "${RUN_RC}:${OUT}" \
    "126:test-bin: REFUSED: curl: ${T}/bin/curl is not an executable regular file"
shim_run '' "${SHIM_DIR}/find" "${T}/bin" -maxdepth 0
equals 'outside a case it refuses' "${RUN_RC}:${OUT}" \
    '126:test-bin: REFUSED: find: FAKE_BIN or FAKE_BIN_ROOT is not set, so no deploy-test case is running'

if [ "${fails}" -eq 0 ]; then
    printf '\ntest-bin-test: all checks passed\n'
    exit 0
fi
printf '\ntest-bin-test: %s check(s) failed\n' "${fails}" >&2
exit 1
