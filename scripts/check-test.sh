#!/usr/bin/env bash
# Runs scripts/check.sh from a copy of <tree>'s scripts/ in a throwaway root, git and docker faked:
# the CI_GIT seam, the stack guard, the lint list, the W7, unzip, vendor, T9, run-as-nobody and npm advisory steps, the stock-image floors wrapper and the overlay's mounts, networks and Composer cache, each refusal's red row, and the test-root lock helper.
# On the host as root, as the gate's other host suites. docs/DECISIONS.md, deploy-lib-is-not-vendored
#
#   bash scripts/check-test.sh <tree>
set -uo pipefail

if [ "$(id -u)" -ne 0 ]; then
    printf 'check-test.sh: runs only as root: the gate does, and check.sh reads the deploy lib as root\n' >&2
    exit 1
fi
[ $# -eq 1 ] && [ -f "$1/scripts/check.sh" ] || { printf 'usage: check-test.sh <tree with scripts/check.sh>\n' >&2; exit 2; }
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib/gate/test-root.sh
. "${SCRIPT_DIR}/lib/gate/test-root.sh"
TR_SUITE=check-test
tr_take_root /srv/worker-scratch /srv/worker-scratch/orbit-check-test /srv/worker-scratch/orbit-check-test.lock || exit 1
trap 'tr_drop_root /srv/worker-scratch /srv/worker-scratch/orbit-check-test' EXIT
# The committed fakes, copied to a literal dir, as the root guard reads only literal PATH text; runuser is in /usr/sbin.
# decision: host-suites-run-committed-fakes
(
    umask 022
    mkdir -- /srv/worker-scratch/orbit-check-test/bin /srv/worker-scratch/orbit-check-test/node || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/check/docker" /srv/worker-scratch/orbit-check-test/bin/docker || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/check/git" /srv/worker-scratch/orbit-check-test/bin/git || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/check/tar" /srv/worker-scratch/orbit-check-test/bin/tar || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/check-node/node" /srv/worker-scratch/orbit-check-test/node/node || exit 1
    cp -- "${SCRIPT_DIR}/test-bin/check-node/npm" /srv/worker-scratch/orbit-check-test/node/npm || exit 1
) || { printf 'check-test.sh: REFUSED: could not copy the fakes into /srv/worker-scratch/orbit-check-test\n' >&2; exit 1; }
CHECK_BIN=/srv/worker-scratch/orbit-check-test/bin
TREE="$(cd -- "$1" && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"; tr_drop_root /srv/worker-scratch /srv/worker-scratch/orbit-check-test' EXIT
chmod 755 "${WORK}"
ZEROS=0000000000000000000000000000000000000000

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
contains() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1 — no [$3] in:"$'\n'"$2" ;; esac; }
absent() { case "$2" in *"$3"*) fail "$1 — [$3] is in:"$'\n'"$2" ;; *) pass "$1" ;; esac; }
equals() { if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi; }
ledger_rows() { awk '{ print $1, $2, $4 }' "${C}/ledger" 2>/dev/null; }
refused_red() { # <label> <reason>
    equals "$1 fails the gate" "${RC}" 1
    contains "$1, and says why" "${OUT}" "$2"
    equals "$1, and records one red row" "$(ledger_rows)" "${ZEROS} ci 1"
}

FAKE_GIT="${CHECK_BIN}/git"

# new_root <name>: C is the case, R a throwaway root holding a copy of the tree's scripts/ and .fleet/, B its stubs.
new_root() {
    C="${WORK}/$1"
    B="${C}/bin"
    mkdir -p "${C}/root" "${B}"
    cp -a "${TREE}/scripts" "${C}/root/scripts" && cp -a "${TREE}/.fleet" "${C}/root/.fleet"
    printf '{}\n' >"${C}/root/composer.json"
    R="$(cd "${C}/root" && pwd -P)"
    (cd "${R}" && find scripts -type f -print0 | sort -z) >"${C}/scripts.list"
    printf '#!/bin/sh\nprintf "%%s|%%s\\n" "$DECISIONS_GIT" "$*" >>%s\nexit "${FAKE_DECISIONS_RC:-0}"\n' "${C}/decisions.log" >"${B}/decisions-check"
    swap /srv/engineering-standards/scripts/decisions-check.sh "${B}/decisions-check" 1 \
        'the canonical decisions-check path is not in check.sh exactly once, so a real one would run'
    swap /var/cache/orbit-gate-composer "${C}/composer-cache" 1 \
        "the gate's Composer cache path is not in check.sh exactly once, so an overlay run would make the real one"
    if grep -qF /var/cache/orbit-gate-composer "${R}/scripts/check.sh"; then
        printf 'check-test.sh: REFUSED: the real Composer cache path is still in the copy of check.sh\n' >&2
        exit 1
    fi
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>%s\nexit "${FAKE_UNZIP_RC:-0}"\n' "${C}/unzip.log" >"${B}/dockerfile-unzip-check"
    swap /srv/engineering-standards/scripts/dockerfile-unzip-check.sh "${B}/dockerfile-unzip-check" 1 \
        'the canonical dockerfile-unzip-check path is not in check.sh exactly once, so a real one would run'
    # Every script check.sh names is a stub but the wrappers in KEEP_REAL, so no mutant can start a real host suite.
    for step in $(cd "${R}/scripts" && grep -oE 'scripts/[a-z0-9-]+\.sh' check.sh | sed 's#.*/##' | sort -u); do
        case " check.sh ${KEEP_REAL} " in *" ${step} "*) continue ;; esac
        [ -f "${R}/scripts/${step}" ] || continue
        printf '#!/bin/sh\necho "%s: all checks passed"\n' "${step%.sh}" >"${R}/scripts/${step}"
        chmod 755 "${R}/scripts/${step}"
    done
}
KEEP_REAL='guard-lint.sh stock-image-floors.sh'

# run_check <mode|-> [VAR=value...]: OUT, RC and SECONDS_TAKEN; - runs check.sh with no argument.
run_check() {
    local mode=$1 started
    shift
    started=$(date +%s)
    OUT="$(cd "${R}" && env -u CI_GIT -u FAKE_GIT_FILES -u GATE_RECORDED -u GATE_SUITE_PASSED -u COMPOSE_PROJECT_NAME -u DECISIONS_BASE_REF \
        PATH=/srv/worker-scratch/orbit-check-test/bin:/usr/sbin:/usr/bin:/bin GATE_LEDGER="${C}/ledger" ORBIT_GATE_LOG=- \
        FAKE_LOG="${C}/docker.log" FAKE_GIT_LOG="${C}/git.log" FAKE_SCRIPTS_LIST="${C}/scripts.list" \
        FAKE_MADE="${C}/made.log" FAKE_STDIN="${C}/stdin.log" FAKE_GIT_HEAD="${ZEROS}" "$@" \
        timeout 120 bash -- "${R}/scripts/check.sh" ${mode/#-/} 2>&1)"
    RC=$?
    SECONDS_TAKEN=$(($(date +%s) - started))
}

# swap <find> <replace> <count> <why>: in the root's copy of check.sh, exactly <count> times.
swap() {
    local n
    n=$(grep -cF -- "$1" "${R}/scripts/check.sh")
    [ "${n}" -eq "$3" ] || fail "$4 (found ${n}, expected $3)"
    sed -i "s#$(printf '%s' "$1" | sed 's/[#.[*^$]/\\&/g')#$2#g" "${R}/scripts/check.sh"
}

# --- 0. a top-level script check.sh names, in any spelling, is stubbed or listed in KEEP_REAL --------
new_root stubs
for path in "${R}"/scripts/*.sh; do
    name="${path##*/}"
    case " check.sh ${KEEP_REAL} " in *" ${name} "*) continue ;; esac
    grep -qF -- "${name}" "${R}/scripts/check.sh" || continue
    equals "0 ${name}, which check.sh names, is a stub here" "$(sed -n 2p "${path}")" "echo \"${name%.sh}: all checks passed\""
done

# --- 1. the secrets step lists the tree through CI_GIT --------------------------------------
SEAM_CALLS="rev-parse HEAD"$'\n'"ls-files -z --cached -- scripts"$'\n'"ls-files -z --cached --others --exclude-standard"$'\n'"rev-parse HEAD"
new_root seam
run_check dev CI_GIT="${FAKE_GIT} --as=orbit" FAKE_GIT_FIRST=--as=orbit FAKE_GIT_HEAD= FAKE_GIT_LOG="${C}/seam.log" FAKE_FAIL_ON='*pint*'
equals '1 the stubbed Pint step stops the seamed run' "${RC}" 1
contains '1 the run reached the secrets step' "${OUT}" 'Gitleaks (secrets)'
contains '1 and the step after it' "${OUT}" 'Pint (code style)'
equals '1 every git call goes through the seam, with no -C of its own' "$(cat "${C}/seam.log" 2>/dev/null)" "${SEAM_CALLS}"

new_root plain
run_check dev FAKE_GIT_HEAD= FAKE_FAIL_ON='*pint*'
equals '1 without CI_GIT the stubbed Pint step stops the run' "${RC}" 1
equals '1 without CI_GIT every git call is plain git' "$(cat "${C}/git.log" 2>/dev/null)" "${SEAM_CALLS}"

new_root elsewhere
run_check dev CI_GIT="${FAKE_GIT} --as=orbit -C /elsewhere" FAKE_GIT_FIRST=--as=orbit FAKE_GIT_HEAD= FAKE_GIT_LOG="${C}/seam.log"
equals '1 a seam naming another tree stops the run' "${RC}" 2
contains '1 and the refusal names both directories' "${OUT}" 'check.sh: CI_GIT points at /elsewhere but this script runs in'
absent '1 and nothing was listed against the wrong tree' "$(cat "${C}/seam.log" 2>/dev/null)" 'ls-files'

new_root matching
run_check dev CI_GIT="${FAKE_GIT} --as=orbit -C ${R}" FAKE_GIT_FIRST=--as=orbit FAKE_GIT_HEAD= FAKE_GIT_LOG="${C}/seam.log" FAKE_FAIL_ON='*pint*'
equals "1 the runbook's own pair, one tree named twice, passes the guard" "${RC}" 1
equals '1 and still lists through the seam' "$(cat "${C}/seam.log" 2>/dev/null)" "${SEAM_CALLS}"

new_root usage
run_check -
equals '1 a mode-less call prints the usage and stops' "${RC}" 2
contains '1 and the usage names the seam' "${OUT}" 'CI_GIT'

# --- 2. the stack guard ------------------------------------------------------------------------
REFUSAL='Refusing to run the gate against it.'
FIRST_STEP='Decisions (W7, decisions-check.sh)'
RECIPE_BUILD='COMPOSE_PROJECT_NAME=orbit-<name> docker compose -f docker-compose.yml -f docker-compose.ci.yml build --pull app'
RECIPE_UP='COMPOSE_PROJECT_NAME=orbit-<name> docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d postgres redis app'
refused() { # <label> <reason>
    equals "$1 is refused" "${RC}" 2
    contains "$1, and the refusal names why" "${OUT}" "$2"
    contains "$1, and its recipe builds app with a fresh base" "${OUT}" "${RECIPE_BUILD}"
    contains "$1, and then brings the stack up" "${OUT}" "${RECIPE_UP}"
    absent "$1, and gates nothing" "${OUT}" "${FIRST_STEP}"
}

new_root sandbox
run_check dev FAKE_PS="printf '%s\n' c0ffee1234" FAKE_INSPECT="printf '%s\n' '${R}'" FAKE_FAIL_ON='*shellcheck*'
absent '2 a stack started from this directory is not refused' "${OUT}" "${REFUSAL}"
contains '2 and the run reaches its first step' "${OUT}" "${FIRST_STEP}"
equals '2 and the stubbed lint is what fails it' "${RC}" 1
LINT="$(grep shellcheck "${C}/docker.log")"
equals '2 the gate lints the shell exactly once' "$(printf '%s\n' "${LINT}" | grep -c .)" 1
contains '2 from a version-pinned image' "${LINT}" 'koalaman/shellcheck:v0.11.0'
contains '2 at warning' "${LINT}" '-S warning'
contains '2 with the tree mounted read-only' "${LINT}" "${R}:/mnt:ro"
LINTED="$(printf '%s\n' "${LINT#* -S warning }" | tr ' ' '\n' | sort)"
ON_DISK="$(cd "${R}" && find scripts -type f | sort | while IFS= read -r f; do
    case "${f}" in *.sh) printf '%s\n' "${f}"; continue ;; esac
    head -2 "${f}" | grep -qE '^#!.*sh|^# shellcheck shell=' && printf '%s\n' "${f}"
done)"
equals '2 the lint covers every shell file under scripts/, sourced libraries included' "${LINTED}" "${ON_DISK}"
for f in $(cd "${R}" && find scripts -type f -name '*.sh'); do
    case $'\n'"${LINTED}"$'\n' in *$'\n'"${f}"$'\n'*) ;; *) fail "2 ${f} is a shell script by its name and was not linted" ;; esac
done

new_root undeclared
printf 'echo hi\n' >"${R}/scripts/undeclared.sh"
printf 'not shell\n' >"${R}/scripts/plain.txt"
printf 'scripts/check.sh\0scripts/plain.txt\0scripts/undeclared.sh\0' >"${C}/scripts.list"
run_check dev FAKE_FAIL_ON='*shellcheck*'
LINT="$(grep shellcheck "${C}/docker.log")"
equals '2 a .sh with no declaration is linted, a file that is neither is not' \
    "$(printf '%s\n' "${LINT#* -S warning }" | tr ' ' '\n' | sort | paste -sd ' ')" 'scripts/check.sh scripts/undeclared.sh'

new_root elsewhere-stack
run_check dev FAKE_PS="printf '%s\n' c0ffee1234" FAKE_INSPECT="printf '%s\n' /var/www/orbit"
refused '2 a stack started from another directory' 'has a container started from /var/www/orbit'

new_root elsewhere-overlay
run_check overlay FAKE_PS="printf '%s\n' c0ffee1234" FAKE_INSPECT="printf '%s\n' /var/www/orbit"
equals '2 overlay against a stack from another directory is refused' "${RC}" 2
contains '2 and says overlay needs no stack up' "${OUT}" 'Overlay needs no stack up'
contains '2 and names its own project for overlay' "${OUT}" 'COMPOSE_PROJECT_NAME=orbit-<name> bash scripts/check.sh overlay'
absent '2 and never asks for a stack overlay does not use' "${OUT}" 'up -d postgres redis app'
absent '2 and gates nothing' "${OUT}" "${FIRST_STEP}"

new_root no-list
run_check dev FAKE_PS='exit 1'
refused '2 a container list docker will not give' "docker did not list this project's containers (exited 1)"

new_root no-inspect
run_check dev FAKE_PS="printf '%s\n' c0ffee1234" FAKE_INSPECT='exit 1'
refused '2 a container docker will not describe' 'docker did not say where container c0ffee1234 was started from (exited 1)'

new_root no-label
run_check dev FAKE_PS="printf '%s\n' c0ffee1234" FAKE_INSPECT="printf '%s\n' ''"
refused '2 a container with no working-directory label' 'container c0ffee1234 carries no working-directory label'

new_root hang
run_check dev FAKE_PS='exec sleep 40'
refused '2 a docker that hangs' "docker did not list this project's containers (timed out)"
[ "${SECONDS_TAKEN}" -lt 25 ] && pass '2 and it was timed out, not waited on' || fail "2 the guard waited ${SECONDS_TAKEN}s for a hung docker"

new_root nothing-up
run_check dev FAKE_FAIL_ON='*shellcheck*'
absent "2 a project with nothing up, the deploy's own gate, is not refused" "${OUT}" "${REFUSAL}"
contains '2 and it reaches its first step' "${OUT}" "${FIRST_STEP}"
equals '2 and the stubbed lint is what fails it' "${RC}" 1

# --- 3. the image-tag step (T9), run with a stand-in checker ------------------------------------
STEP='Image tags (T9)'
NEXT_STEP='Deploy mutants (scripts/deploy-mutants.sh)'
t9_root() { # <name> <exit> <stderr|stdout> <report, %s = root>
    new_root "$1"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>%s\n' "${C}/checker.log" >"${B}/gate-image-tags"
    # shellcheck disable=SC2059
    printf "$4" "${R}" "${R}" >"${C}/report"
    if [ "$3" = stderr ]; then printf 'cat %s >&2\n' "${C}/report"; else printf 'cat %s\n' "${C}/report"; fi >>"${B}/gate-image-tags"
    printf 'exit %s\n' "$2" >>"${B}/gate-image-tags"
    chmod 700 "${B}/gate-image-tags"
    swap /srv/engineering-standards/scripts/gate-image-tags.sh "${B}/gate-image-tags" 1 \
        '3 the canonical checker path is not in check.sh exactly once, so this is not the step it says'
    swap 'chown -R ' ': ' 2 '3 the overlay hands two paths to the app user; a third would run for real'
    for step in $(cd "${R}/scripts" && grep -oE '"\$here/scripts/[a-z0-9-]+\.sh"' check.sh | sed 's#.*/##; s#"##' | sort -u); do
        printf '#!/bin/sh\necho "%s: all checks passed"\n' "${step%.sh}" >"${R}/scripts/${step}"
        chmod 755 "${R}/scripts/${step}"
    done
    # shellcheck disable=SC2016 # expanded by the stub, as the user it runs as
    printf '#!/bin/sh\necho "deploy-test-nonroot ran as uid $(id -u), in a TMPDIR of mode $(stat -c %%a "$TMPDIR")"\n' \
        >"${R}/scripts/deploy-test-nonroot.sh"
}
OK_REPORT='gate-image-tags: %s
  gate files:       docker-compose.ci.yml, docker-compose.e2e.yml
  production files: docker-compose.yml
  images:           14 resolved, 0 unresolved
  built tags:       2
ok %s: 2 built image tag(s), none shared between the gate and production\n'
for mode in dev overlay; do
    t9_root "t9-ok-${mode}" 0 stdout "${OK_REPORT}"
    run_check "${mode}"
    equals "3 the ${mode} runner hands this checkout to the check" "$(cat "${C}/checker.log" 2>/dev/null)" "${R}"
    equals "3 and a check that counted a built tag lets the ${mode} gate on" "${RC}" 0
    contains '3 and the report reaches the operator' "${OUT}" 'built tags:       2'
    contains "3 the ${mode} runner builds the web image under the gate's files" "$(cat "${C}/docker.log")" 'compose build --pull web'
    contains "3 and reaches the floors step" "${OUT}" 'Stock images at their package floors (scripts/stock-image-floors.sh)'
    contains "3 the ${mode} runner runs the deploy-test cases that refuse root as nobody" "${OUT}" \
        'deploy-test-nonroot ran as uid 65534, in a TMPDIR of mode 1777'
done
t9_case() { # <label> <reason>
    run_check dev
    refused_red "$@"
    contains "$1, after reaching the step" "${OUT}" "${STEP}"
    absent "$1, and the gate stops there" "${OUT}" "${NEXT_STEP}"
}
t9_root t9-missing 0 stdout "${OK_REPORT}"
rm -f -- "${B}/gate-image-tags"
t9_case '3 a checker that is missing' 'is missing or not executable, so nothing read which image'
t9_root t9-no-summary 0 stdout 'gate-image-tags: %s\nok %s\n'
t9_case '3 a checker that exits 0 and prints no summary' 'counted no built tags in'
t9_root t9-refused 1 stdout 'gate-image-tags: %s\nrefused %s: orbit/app:latest is built by the gate and run in production\n'
t9_case '3 a tag the gate builds and production runs' 'is built by the gate and run in production'
t9_root t9-no-compose 2 stderr 'gate-image-tags: %s\ngate-image-tags: no compose file beside this root — nothing was examined, so %s is refused, not passed (T9)\n'
t9_case '3 a root with no compose file' 'no compose file beside this root'
t9_root t9-zero 0 stdout "${OK_REPORT//built tags:       2/built tags:       0}"
t9_case '3 a summary that counted no built tag' 'counted 0 built image tag(s) in'
t9_root t9-unjudged 0 stdout "${OK_REPORT//14 resolved, 0 unresolved/13 resolved, 1 unresolved}"
t9_case '3 an image value it could not judge' 'left 1 image value(s) unjudged in'
t9_root t9-status 1 stdout "${OK_REPORT}"
t9_case '3 a checker that fails over a report that reads as a pass' 'built tags:       2'

# --- 4. the overlay runner removes the mount points it caused, and only those -------------------
mount_root() {
    new_root "$1"
    swap 'chown -R ' ': ' 2 '4 the overlay hands two paths to the app user; a third would run for real'
    printf 'scripts/check.sh\0' >"${C}/scripts.list"
}
mount_root mounts-failed
mkdir -p "${R}/bootstrap/cache"
printf '*\n' >"${R}/bootstrap/cache/.gitignore"
run_check overlay FAKE_MOUNTS=1
equals '4 the fake composer install fails the overlay run mid-way' "${RC}" 1
contains '4 the fake docker made vendor/' "$(cat "${C}/made.log" 2>/dev/null)" vendor
[ ! -e "${R}/vendor" ] && pass '4 a vendor/ the run created is gone after it failed' || fail '4 vendor/ was absent before the gate and is still there'
[ -e "${R}/bootstrap/cache/.gitignore" ] && pass '4 a directory that was there before keeps what it held' || fail '4 bootstrap/cache lost its .gitignore'

mount_root mounts-kept
mkdir -p "${R}/vendor" "${R}/node_modules" "${R}/bootstrap/cache"
run_check overlay FAKE_MOUNTS=1
equals '4 the overlay run over existing directories fails at the fake install' "${RC}" 1
[ -d "${R}/vendor" ] && [ -d "${R}/node_modules" ] && [ -d "${R}/bootstrap/cache" ] \
    && pass '4 empty directories that predate the run are left alone' || fail '4 the gate removed an empty directory it did not create'

mount_root mounts-filled
mkdir -p "${R}/bootstrap/cache"
run_check overlay FAKE_MOUNTS=fill
equals '4 the filling overlay run fails at the fake install' "${RC}" 1
[ -e "${R}/vendor/autoload.php" ] && pass '4 rmdir only: what was written into a mount point is never deleted' || fail '4 the gate deleted what was written into vendor/'
contains '4 and the gate says it left it' "${OUT}" "check.sh: left ${R}/vendor in place: absent when the gate started, and it could not rmdir it"

mount_root mounts-other
FOREIGN="$(mktemp -d /var/tmp/orbit-gate.test-XXXXXXXX)"
run_check overlay FAKE_MOUNTS=1
[ -d "${FOREIGN}" ] && pass "4 another run's scratch survives the gate" || fail "4 the gate deleted ${FOREIGN}, another run's scratch"
contains '4 and the notice says it was not removed' "${OUT}" 'not removed: another gate may own them; remove by name'
contains '4 and names it' "${OUT}" "${FOREIGN}"
rmdir -- "${FOREIGN}" 2>/dev/null

# --- 5. a caller's GATE_RECORDED never stops the run's own row (card 702) ---------------------
new_root recorded
run_check dev GATE_RECORDED=1 FAKE_FAIL_ON='*pint*'
equals '5 the stubbed Pint step stops the run' "${RC}" 1
equals '5 and a caller'"'"'s GATE_RECORDED=1 still leaves the red row' "$(ledger_rows)" "${ZEROS} ci 1"

# --- 6. storage/ is handed over without following a link planted in it ------------------------
new_root chown-link
swap 'chown -R 115:119 "$gate"' ': "$gate"' 1 '6 the overlay scratch chown is stubbed; only storage/ is chowned for real'
printf 'scripts/check.sh\0' >"${C}/scripts.list"
mkdir -p "${R}/storage"
touch "${C}/sentinel"
ln -s "${C}/sentinel" "${R}/storage/planted"
run_check overlay FAKE_MOUNTS=1
equals '6 the overlay run fails at the fake install, after the storage chown' "${RC}" 1
equals '6 storage/ itself went to the app user' "$(stat -c %u "${R}/storage")" 115
equals '6 a file a link in storage/ points at keeps its owner' "$(stat -c %u "${C}/sentinel")" 0

# --- 7. the W7 step runs the central checker first, through CI_GIT, and its finding stops the gate --
new_root decisions-seam
run_check dev CI_GIT="${FAKE_GIT} --as=orbit" FAKE_GIT_FIRST=--as=orbit FAKE_GIT_HEAD= FAKE_GIT_LOG="${C}/seam.log" FAKE_FAIL_ON='*shellcheck*'
equals "7 the checker is handed the gate's git and this root" "$(cat "${C}/decisions.log" 2>/dev/null)" "${FAKE_GIT} --as=orbit|${R}"

new_root decisions-red
run_check dev FAKE_DECISIONS_RC=1
equals '7 a checker finding fails the gate' "${RC}" 1
contains '7 after reaching the step' "${OUT}" "${FIRST_STEP}"
absent '7 and stops it before ShellCheck' "${OUT}" 'ShellCheck (shell scripts)'

new_root decisions-base-ref
run_check dev DECISIONS_BASE_REF=HEAD FAKE_FAIL_ON='*shellcheck*'
refused_red '7 an exported DECISIONS_BASE_REF' 'DECISIONS_BASE_REF is exported'
equals '7 and the checker never runs' "$(cat "${C}/decisions.log" 2>/dev/null)" ''

new_root decisions-base-ref-empty
run_check dev DECISIONS_BASE_REF= FAKE_FAIL_ON='*shellcheck*'
refused_red '7 an exported but empty DECISIONS_BASE_REF' 'DECISIONS_BASE_REF is exported'
equals '7 and the checker never runs either' "$(cat "${C}/decisions.log" 2>/dev/null)" ''

# --- 8. the overlay runner removes its own project's networks, and no one else's (card 1005) --
NETS="printf '%s\n' net1 net2"
NET_LS='network ls -q --filter label=com.docker.compose.project=orbit-t1005'
net_calls() { grep '^network ' "${C}/docker.log" 2>/dev/null; }
t9_root net-pass 0 stdout "${OK_REPORT}"
run_check overlay COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS="${NETS}"
equals '8 a passing overlay run exits 0' "${RC}" 0
equals "8 and removes exactly its own project's networks" "$(net_calls)" "${NET_LS}"$'\n'"network rm net1"$'\n'"network rm net2"

mount_root net-failed
run_check overlay COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS="${NETS}" FAKE_MOUNTS=1
equals '8 an overlay run failing mid-way keeps its exit code' "${RC}" 1
equals '8 and still removes its networks' "$(net_calls)" "${NET_LS}"$'\n'"network rm net1"$'\n'"network rm net2"

t9_root net-stuck 0 stdout "${OK_REPORT}"
run_check overlay COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS="${NETS}" FAKE_NET_STUCK=net1
equals '8 a network that will not go fails the passing run' "${RC}" 1
contains '8 and says so, naming the project' "${OUT}" 'check.sh: left network(s) of compose project orbit-t1005 behind'
equals '8 after trying the other one' "$(net_calls | tail -1)" 'network rm net2'
equals '8 and the ledger still records the suite' "$(ledger_rows)" "${ZEROS} ci 0"

t9_root net-stuck-red 0 stdout "${OK_REPORT}"
run_check overlay COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS="${NETS}" FAKE_NET_STUCK=net1 FAKE_FAIL_ON='*pint*' FAKE_FAIL_RC=3
equals '8 a run failing with 3 beside a stuck network keeps its 3' "${RC}" 3
contains '8 and still names the leftover' "${OUT}" 'check.sh: left network(s) of compose project orbit-t1005 behind'

t9_root net-unlisted 0 stdout "${OK_REPORT}"
run_check overlay COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS='exit 1'
equals '8 networks docker will not list fail the passing run' "${RC}" 1
contains '8 and the gate says it may have left them' "${OUT}" 'check.sh: left network(s) of compose project orbit-t1005 behind'

t9_root net-dev 0 stdout "${OK_REPORT}"
run_check dev COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS="${NETS}"
equals '8 the dev runner passes, even with nothing listed' "${RC}" 0
equals '8 and leaves the stack it execs into alone' "$(net_calls)" ''

t9_root net-sandbox 0 stdout "${OK_REPORT}"
run_check overlay COMPOSE_PROJECT_NAME=orbit-t1005 FAKE_NETWORKS="${NETS}" FAKE_PS="printf '%s\n' c0ffee1234" FAKE_INSPECT="printf '%s\n' '${R}'"
equals '8 an overlay run beside a sandbox someone brought up passes' "${RC}" 0
equals "8 and leaves that sandbox's networks alone" "$(net_calls)" ''

for name in unset orbit; do
    t9_root "net-${name}" 0 stdout "${OK_REPORT}"
    if [ "${name}" = orbit ]; then run_check overlay COMPOSE_PROJECT_NAME=orbit FAKE_NETWORKS="${NETS}"; else run_check overlay FAKE_NETWORKS="${NETS}"; fi
    equals "8 an overlay run whose project is production's (${name}) passes" "${RC}" 0
    equals '8 and touches no network' "$(net_calls)" ''
done

# --- 9. the shared unzip and vendor checks run by their canonical paths; a finding, or a vendor check that judged nothing, stops the gate --
new_root unzip-args
run_check dev FAKE_FAIL_ON='*shellcheck*'
equals "9 the unzip check is handed the app stage count and this root's Dockerfile" "$(cat "${C}/unzip.log" 2>/dev/null)" "--stages 1 ${R}/docker/app/Dockerfile"

new_root unzip-red
run_check dev FAKE_UNZIP_RC=1
equals '9 an unzip finding fails the gate' "${RC}" 1
contains '9 after reaching the step' "${OUT}" 'Unzip deleted after every apk change (dockerfile-unzip-check.sh)'
absent '9 and stops it before ShellCheck' "${OUT}" 'ShellCheck (shell scripts)'

VENDOR_STEP='No world-writable path under vendor/ (vendor-perms-check.sh)'
VENDOR_SCRIPT="$(cksum </srv/engineering-standards/scripts/vendor-perms-check.sh)"
for mode in dev overlay; do
    t9_root "vendor-${mode}" 0 stdout "${OK_REPORT}"
    run_check "${mode}"
    equals "9 the ${mode} gate passes with the vendor step" "${RC}" 0
    contains "9 and the ${mode} check's count line reaches the operator" "${OUT}" 'world-writable paths under vendor/: 0 of 2'
    equals "9 and the ${mode} app container is fed the canonical vendor check on stdin" "$(cksum <"${C}/stdin.log" 2>/dev/null)" "${VENDOR_SCRIPT}"
done
equals '9 dev runs it in the stack it execs into' "$(grep -F 'sh -s vendor' "${C}/../vendor-dev/docker.log")" 'compose exec -T app sh -s vendor'
INSTALL_AT="$(grep -nF 'composer install' "${C}/docker.log" | tail -1 | cut -d: -f1)"
VENDOR_AT="$(grep -nF 'sh -s vendor' "${C}/docker.log" | cut -d: -f1)"
[ -n "${INSTALL_AT}" ] && [ -n "${VENDOR_AT}" ] && [ "${INSTALL_AT}" -lt "${VENDOR_AT}" ] \
    && pass '9 overlay runs it after composer install' || fail "9 overlay ran composer install at [${INSTALL_AT}] and the vendor check at [${VENDOR_AT}]"
contains '9 over the overlay vendor/' "$(grep -F 'sh -s vendor' "${C}/docker.log")" ':/var/www/html/vendor '
contains '9 with no TTY, so a terminal run still reads the script from stdin' "$(grep -F 'sh -s vendor' "${C}/docker.log")" 'compose run --rm --no-deps -T '

t9_root vendor-red 0 stdout "${OK_REPORT}"
run_check dev FAKE_FAIL_ON='* sh -s vendor' FAKE_VENDOR_OUT='world-writable paths under vendor/: 3 of 9'
equals '9 a vendor finding fails the gate' "${RC}" 1
contains '9 after reaching the step' "${OUT}" "${VENDOR_STEP}"
absent '9 and stops it before the secrets step' "${OUT}" 'Gitleaks (secrets)'
contains '9 and the finding reaches the operator' "${OUT}" 'world-writable paths under vendor/: 3 of 9'
equals '9 and records one red row' "$(ledger_rows)" "${ZEROS} ci 1"

vendor_case() { # <label> <reason>
    refused_red "$@"
    contains "$1, after reaching the step" "${OUT}" "${VENDOR_STEP}"
    absent "$1, and stops it before the secrets step" "${OUT}" 'Gitleaks (secrets)'
}
NO_COUNT='check.sh: the vendor check printed no "world-writable paths under vendor/: 0 of N"'
t9_root vendor-silent 0 stdout "${OK_REPORT}"
run_check dev FAKE_VENDOR_OUT=
vendor_case '9 a vendor check that exits 0 and prints no count line' "${NO_COUNT}"
t9_root vendor-nonzero-count 0 stdout "${OK_REPORT}"
run_check overlay FAKE_VENDOR_OUT='world-writable paths under vendor/: 3 of 9'
vendor_case '9 an overlay vendor check that exits 0 over a count that is not 0' "${NO_COUNT}"

t9_root vendor-status 0 stdout "${OK_REPORT}"
run_check dev FAKE_FAIL_ON='* sh -s vendor' FAKE_FAIL_RC=3
equals '9 a vendor check that fails over a 0-of-N line fails the gate with its status' "${RC}" 3
contains '9 after reaching the step' "${OUT}" "${VENDOR_STEP}"
absent '9 and stops it before the secrets step' "${OUT}" 'Gitleaks (secrets)'
equals '9 and records that status in one red row' "$(ledger_rows)" "${ZEROS} ci 3"

NO_SCRIPT='vendor-perms-check.sh is missing or empty, and "sh -s" over an'
for script in empty missing; do
    t9_root "vendor-${script}-script" 0 stdout "${OK_REPORT}"
    [ "${script}" = missing ] || : >"${C}/vendor-perms-check.sh"
    swap /srv/engineering-standards/scripts/vendor-perms-check.sh "${C}/vendor-perms-check.sh" 1 \
        '9 the canonical vendor check path is not in check.sh exactly once, so a real one would run'
    run_check dev
    vendor_case "9 a vendor check that is ${script}" "${NO_SCRIPT}"
    absent "9 and the ${script} script is never fed to the app container" "$(cat "${C}/docker.log" 2>/dev/null)" 'sh -s vendor'
done

# --- 10. the npm step judges the audit through the allowlist --------------------------------
NPM_STEP="$(grep -F 'npm audit' "${WORK}/vendor-overlay/docker.log")"
contains '10 the npm step runs the allowlist suite first, and a red suite stops it' "${NPM_STEP}" \
    'sh scripts/tests/npm-audit-allowlist.sh || exit 1; report=$(mktemp);'
contains '10 and judges the audit at high through the allowlist with npm'"'"'s exit beside it' "${NPM_STEP}" \
    'npm audit --audit-level=high --json >"$report" || rc=$?; node scripts/lib/npm-audit-allowlist.mjs scripts/audit-allowlist.txt "$rc" <"$report"'

# --- 11. a refusal after the ERR trap records its own red row (card 1334) ----------------------
new_root refuse-no-shell
: >"${C}/scripts.list"
run_check dev
refused_red '11 a lint list with no shell script' 'git listed no shell script under scripts/'
new_root refuse-no-files
run_check dev FAKE_GIT_FILES=
refused_red '11 a tree git lists no file in' 'git listed no file to scan in'
new_root refuse-allowlist
run_check dev FAKE_GIT_FILES='composer.json scripts/check.sh .gitleaks.toml'
refused_red '11 a tree carrying a gitleaks allowlist' 'the tree carries a gitleaks allowlist file'
new_root refuse-empty-scan
run_check dev FAKE_TAR_EMPTY=1
refused_red '11 a copy that leaves the scan directory empty' 'the scan directory came out empty'

# --- 12. the deploy suites pass on their banner, not on their rc alone (card 1411) ------------
lines_in_check() { grep -cxF -- "$1" "${TREE}/scripts/check.sh"; }
equals '12 banner_suite fails a suite that exits 0 without its banner' "$(lines_in_check \
    '    [[ "${out}" == *"$2"* ]] || { printf '"'"'check.sh: %s exited 0 without its banner [%s], so it ran none of its checks\n'"'"' "$1" "$2" >&2; gate_fail 1; }')" 1
for suite in deploy verify; do
    equals "12 the ${suite} suite runs through banner_suite with its banner" "$(lines_in_check \
        "banner_suite \"\$here/scripts/${suite}-test.sh\" '${suite}-test: all checks passed'")" 1
    equals "12 and no bare ${suite} suite call is left" "$(lines_in_check "\"\$here/scripts/${suite}-test.sh\"")" 0
    t9_root "silent-${suite}-test" 0 stdout "${OK_REPORT}"
    printf '#!/bin/sh\nexit 0\n' >"${R}/scripts/${suite}-test.sh"
    run_check dev
    refused_red "12 a ${suite} suite that exits 0 without its banner" "${suite}-test.sh exited 0 without its banner"
done
t9_root failing-deploy-test 0 stdout "${OK_REPORT}"
printf '#!/bin/sh\necho "deploy-test: all checks passed"\nexit 1\n' >"${R}/scripts/deploy-test.sh"
run_check dev
refused_red '12 a deploy suite that prints its banner and exits 1' 'deploy-test.sh failed (rc 1)'

# --- 13. the stock-image floors wrapper, run for real against the fake docker (card 1414) ----
floors_run() { # [VAR=value...]: the wrapper over orbit/web:ci
    OUT="$(cd "${R}" && env PATH=/srv/worker-scratch/orbit-check-test/bin:/usr/sbin:/usr/bin:/bin FAKE_LOG="${C}/docker.log" "$@" \
        bash -- "${R}/scripts/stock-image-floors.sh" orbit/web:ci 2>&1)"
    RC=$?
}
new_root floors
printf '%s x86_64 {%s} (MIT) [installed]\n' libxml2-2.13.9-r2 libxml2 brotli-libs-1.2.1-r0 brotli curl-8.23.0-r0 curl >"${C}/below"
printf '%s x86_64 {%s} (MIT) [installed]\n' libxml2-2.13.9-r5 libxml2 brotli-libs-1.2.1-r0 brotli curl-8.23.0-r0 curl >"${C}/fixed"
floors_run FAKE_FAIL_ON='run *--entrypoint apk*'
equals '13 a docker run that fails fails the wrapper' "${RC}" 1
contains '13 and says nothing was judged' "${OUT}" 'STOCK FLOORS FAILED: orbit/web:ci: apk list -I exited 1, so nothing was judged'
floors_run FAKE_APK="${C}/below"
equals '13 an image under a floor fails the wrapper' "${RC}" 1
contains '13 and names the package and the version it ships' "${OUT}" 'orbit/web:ci: BELOW: libxml2 2.13.9-r2 is under its floor 2.13.9-r5'
contains '13 and the image' "${OUT}" 'STOCK FLOORS FAILED: orbit/web:ci'
: >"${C}/docker.log"
floors_run FAKE_APK="${C}/fixed"
equals '13 an image at every floor passes the wrapper' "${RC}" 0
contains '13 and says so' "${OUT}" 'stock image floors: 1 image(s), every floored package at or above its floor'
equals '13 judging the local tag only, never one pulled in its place' "$(cat "${C}/docker.log")" \
    'run --rm --pull never --network none --entrypoint apk orbit/web:ci list -I'

# --- 14. npm ci runs whenever node_modules/ was installed from another lock (card 1615) ------
node_root() { # <name> <stamped lock>: a node work dir holding package-lock.json, stamped from <stamped lock>
    t9_root "$1" 0 stdout "${OK_REPORT}"
    N="${C}/node"
    mkdir -p "${N}/node_modules" "${N}/scripts/tests"
    printf 'exit 0\n' >"${N}/scripts/tests/npm-audit-allowlist.sh"
    printf '{"v": 2}\n' >"${N}/package-lock.json"
    : >"${N}/node_modules/.package-lock.json"
    printf '%s\n' "$2" >"${C}/stamped-lock"
    printf '%s  package-lock.json\n' "$(sha256sum <"${C}/stamped-lock" | cut -d' ' -f1)" >"${N}/node_modules/.package-lock.sha256"
}
npm_cis() { grep -cx 'ci --no-audit --fund=false' "${C}/npm.log" 2>/dev/null; }

node_root npm-current '{"v": 2}'
run_check dev FAKE_NODE_DIR="${N}" FAKE_NPM_LOG="${C}/npm.log"
equals '14 node_modules/ stamped from the current lock: the gate passes' "${RC}" 0
equals '14 with no npm ci' "$(npm_cis)" 0
contains '14 and every node step still runs' "$(cat "${C}/npm.log")" 'run test:js'

node_root npm-stale '{"v": 1}'
run_check dev FAKE_NODE_DIR="${N}" FAKE_NPM_LOG="${C}/npm.log"
equals '14 node_modules/ present but stamped from an older lock: the gate passes' "${RC}" 0
equals '14 after exactly one npm ci' "$(npm_cis)" 1
equals '14 which restamps it from the current lock' "$(cat "${N}/node_modules/.package-lock.sha256")" "$(cd "${N}" && sha256sum package-lock.json)"

node_root npm-moved '{"v": 1}'
run_check dev FAKE_NODE_DIR="${N}" FAKE_NPM_LOG="${C}/npm.log" FAKE_NPM_MOVES_LOCK=1
refused_red '14 a lock that moves during npm ci' 'check.sh: node_modules/ still does not match package-lock.json after npm ci'
absent '14 and no node step runs on it' "$(cat "${C}/npm.log")" 'audit --audit-level'

node_root npm-endless '{"v": 2}'
ln -sfn /dev/zero "${N}/node_modules/.package-lock.sha256"
run_check dev FAKE_NODE_DIR="${N}" FAKE_NPM_LOG="${C}/npm.log"
equals '14 a stamp with no end is read to its bound: the gate passes' "${RC}" 0
equals '14 after exactly one npm ci' "$(npm_cis)" 1

# --- 16. only the scripts-free, plugins-free install mounts the Composer cache, which outlives the run (card 1897) --
php_runs() { grep -F ':/var/www/html/vendor ' "${C}/docker.log" 2>/dev/null; }
cached() { php_runs | grep -F -e /composer-cache -e COMPOSER_CACHE_DIR; }
after_overlay() { sed 's#.*:/var/www/html/bootstrap/cache ##'; }
t9_root cache-pass 0 stdout "${OK_REPORT}"
PINNED='-e COMPOSER_VENDOR_DIR=/var/www/html/vendor -e COMPOSER_BIN_DIR=/var/www/html/vendor/bin '
DOWNLOAD="-v ${C}/composer-cache:/composer-cache -e COMPOSER_CACHE_DIR=/composer-cache ${PINNED}app composer install --no-interaction --no-progress --no-scripts --no-plugins"
run_check overlay
equals '16 a passing overlay run exits 0' "${RC}" 0
equals '16 exactly one PHP step mounts the cache or names COMPOSER_CACHE_DIR' "$(cached | wc -l)" 1
equals '16 and it is the install that runs no script and no plugin' "$(cached | after_overlay)" "${DOWNLOAD}"
contains '16 the download pins vendor-dir and bin-dir, so composer.json cannot aim them into the cache' "$(cached)" "${PINNED}app composer install"
equals '16 which is the first composer install' "$(php_runs | grep -m1 -F 'composer install' | after_overlay)" "${DOWNLOAD}"
equals '16 then the full install runs once without the cache' \
    "$(php_runs | after_overlay | grep -cx 'app composer install --no-interaction --no-progress')" 1
OTHERS=$(php_runs | grep -cvF -e /composer-cache -e COMPOSER_CACHE_DIR)
[ "${OTHERS}" -ge 5 ] && pass "16 and ${OTHERS} other PHP steps carry neither" || fail "16 only ${OTHERS} PHP steps carry neither the mount nor the variable"
equals '16 the cache is left in place, owned by the app user' "$(stat -c '%u:%g %a' "${C}/composer-cache" 2>/dev/null)" '115:119 755'
: >"${C}/composer-cache/kept.zip"
: >"${C}/docker.log"
flock "${C}/composer-cache.lock" sh -c ': >"$1"; sleep 2; : >"$2"' _ "${C}/holding" "${C}/released" 9<&- &
HOLDER=$!
for _ in $(seq 50); do [ -e "${C}/holding" ] && break; sleep 0.1; done
run_check overlay FAKE_PROBE="${C}/released"
wait "${HOLDER}"
equals '16 a second run passes' "${RC}" 0
equals '16 and its download ran only after the gate holding the cache lock let go' \
    "$(grep -F -- '--no-plugins' "${C}/released.log" | cut -d' ' -f1)" present
equals '16 and it reuses the same cache path' "$(cached | after_overlay)" "${DOWNLOAD}"
[ -e "${C}/composer-cache/kept.zip" ] && pass '16 what the first run cached survives the second' || fail '16 the gate emptied its Composer cache'

t9_root cache-fail 0 stdout "${OK_REPORT}"
run_check overlay FAKE_FAIL_ON='*composer install*' FAKE_FAIL_RC=7
equals '16 a composer download that fails stops the gate with its rc' "${RC}" 7
equals '16 and says in one line that nothing was tested' "$(grep -c 'nothing was tested' <<<"${OUT}")" 1
contains '16 naming the likely cause' "${OUT}" \
    'check.sh: Composer could not download or install packages (GitHub rate limit or network, rc 7); nothing was tested.'
equals '16 and records one red row' "$(ledger_rows)" "${ZEROS} ci 7"
equals '16 and composer install ran once, not in a loop' "$(grep -c 'composer install' "${C}/docker.log")" 1
absent '16 and no step after it runs' "${OUT}" 'No world-writable path under vendor/'

t9_root cache-fail-full 0 stdout "${OK_REPORT}"
run_check overlay FAKE_FAIL_ON='* app composer install --no-interaction --no-progress' FAKE_FAIL_RC=5
equals '16 a full install that fails after the download stops the gate with its rc' "${RC}" 5
contains '16 with the same line' "${OUT}" \
    'check.sh: Composer could not download or install packages (GitHub rate limit or network, rc 5); nothing was tested.'
equals '16 and records one red row' "$(ledger_rows)" "${ZEROS} ci 5"
absent '16 and no step after it runs' "${OUT}" 'No world-writable path under vendor/'

# --- 15. lib/gate/test-root.sh: one run at a time, a killed run's dir cleared, an open dir refused --
TRP=/srv/worker-scratch/orbit-check-test/tr-parent
mkdir -m 755 "${TRP}" "${TRP}/run" && : >"${TRP}/run/left-by-a-killed-run"
flock "${TRP}/run.lock" sh -c ': >"$1"; sleep 3' _ "${TRP}/holding" 9<&- &
HOLDER=$!
for _ in $(seq 50); do [ -e "${TRP}/holding" ] && break; sleep 0.1; done
T0="$(date +%s%N)"
OUT="$(tr_take_root "${TRP}" "${TRP}/run" "${TRP}/run.lock" 2>&1 && echo TAKEN)"
WAITED_MS=$(( ($(date +%s%N) - T0) / 1000000 ))
wait "${HOLDER}"
contains '15 test-root: a second run takes the dir once the lock is free' "${OUT}" 'TAKEN'
[ "${WAITED_MS}" -ge 2000 ] && pass '15 test-root: it waited for the run holding the lock' \
    || fail "15 test-root: it waited for the run holding the lock — it took ${WAITED_MS} ms"
[ -d "${TRP}/run" ] && [ ! -e "${TRP}/run/left-by-a-killed-run" ] && pass "15 test-root: a killed run's dir is removed and made afresh" \
    || fail "15 test-root: a killed run's dir is removed and made afresh — $(ls -la "${TRP}/run" 2>&1)"
mkdir -m 777 "${TRP}/open-run"
OUT="$(tr_take_root "${TRP}" "${TRP}/open-run" "${TRP}/open-run.lock" 2>&1)"
contains "15 test-root: a killed run's dir others can write is refused" "${OUT}" 'is not a real directory only root can write, so it stays'
TRO=/srv/worker-scratch/orbit-check-test/tr-open
mkdir -m 777 "${TRO}"
OUT="$(tr_take_root "${TRO}" "${TRO}/run" "${TRO}/run.lock" 2>&1)"
contains '15 test-root: a parent others can write is refused' "${OUT}" "${TRO} is not a real directory only root can write"
[ ! -e "${TRO}/run" ] && pass '15 test-root: and no run dir is made in it' || fail '15 test-root: a run dir was made in a parent others can write'
ln -s "${TRP}/lock-target" "${TRP}/sym-run.lock"
OUT="$(tr_take_root "${TRP}" "${TRP}/sym-run" "${TRP}/sym-run.lock" 2>&1)"
contains '15 test-root: a lock that is a symlink is refused' "${OUT}" "the lock ${TRP}/sym-run.lock is a symlink"
[ ! -e "${TRP}/lock-target" ] && [ ! -e "${TRP}/sym-run" ] && pass '15 test-root: and nothing is written through it' \
    || fail '15 test-root: the symlinked lock was followed or a run dir was made'
mkdir -m 755 "${TRP}/drop-safe" && mkdir -m 777 "${TRP}/drop-open"
OUT="$(tr_drop_root "${TRP}" "${TRP}/drop-safe" 2>&1; tr_drop_root "${TRP}" "${TRP}/drop-open" 2>&1)"
[ ! -e "${TRP}/drop-safe" ] && pass '15 test-root: drop removes a run dir only root can write' || fail '15 test-root: drop left a safe run dir'
contains '15 test-root: drop refuses a run dir others can write' "${OUT}" "${TRP}/drop-open is left in place"
[ -d "${TRP}/drop-open" ] && pass '15 test-root: and that dir stays' || fail '15 test-root: drop removed a run dir others can write'
mkdir -m 755 "${TRO}/drop-run"
OUT="$(tr_drop_root "${TRO}" "${TRO}/drop-run" 2>&1)"
contains '15 test-root: drop refuses a run dir under a parent others can write' "${OUT}" "${TRO}/drop-run is left in place"
[ -d "${TRO}/drop-run" ] && pass '15 test-root: and the run dir under that parent stays' || fail '15 test-root: drop removed a run dir under a parent others can write'

if [ "${fails}" -ne 0 ]; then
    printf '\ncheck-test: %s check(s) failed\n' "${fails}" >&2
    exit 1
fi
printf '\ncheck-test: all checks passed\n'
