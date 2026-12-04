#!/usr/bin/env bash
# Guards the paths scripts/e2e.sh makes: in the app-owned tree links are refused and root's writes run
# as the owner (nobody stands in, proved by uid); the env is root's copy in a folder only root writes.
# E2E_ENV_LIB/E2E_SH test a copy.
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
E2E_ENV_LIB="${E2E_ENV_LIB:-${SCRIPT_DIR}/lib/e2e-env.sh}"
E2E_SH="${E2E_SH:-${SCRIPT_DIR}/e2e.sh}"

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
check() { # LABEL COMMAND...
    local label=$1
    shift
    if "$@"; then pass "$label"; else fail "$label"; fi
}

for file in "${E2E_ENV_LIB}" "${E2E_SH}"; do
    [ -f "${file}" ] || { printf 'FAIL %s is not a file\n' "${file}" >&2; exit 1; }
done

[ "$(id -u)" -eq 0 ] || { echo 'e2e-env-test: run as root, as e2e.sh must; nobody plays the owner' >&2; exit 1; }
OWNER_UID=65534 OWNER_GID=65534

WORK="$(mktemp -d -p /tmp)" || exit 1
trap 'rm -rf -- "${WORK:?}"' EXIT
chmod 755 "${WORK}"

# shellcheck source=scripts/lib/e2e-env.sh
. "${E2E_ENV_LIB}"
# shellcheck source=scripts/lib/gate/deploy-lib.sh
. "${SCRIPT_DIR}/lib/gate/deploy-lib.sh"
# shellcheck source=/srv/engineering-standards/scripts/lib/deploy/compose.sh
. "${DEPLOY_LIB}/compose.sh"

SHIMS="${WORK}/shims" UIDS="${WORK}/uids.log"
mkdir "${SHIMS}"
: >"${UIDS}"
chmod 666 "${UIDS}"
real_mkdir="$(command -v mkdir)" || exit 1
printf '#!/bin/sh\nprintf "mkdir %%s\\n" "$(id -u)" >>%s\nexec %s "$@"\n' "${UIDS}" "${real_mkdir}" >"${SHIMS}/mkdir"
chmod 755 "${SHIMS}/mkdir"

ran_as_owner() { # TOOL... — each ran at least once, and every logged run had the owner's uid
    local tool
    for tool in "$@"; do grep -q "^${tool} " "${UIDS}" || return 1; done
    ! grep -qv " ${OWNER_UID}\$" "${UIDS}"
}

fresh_case() { # NAME — a tree the owner holds, and a sentinel outside it the owner cannot write
    CASE="${WORK}/$1"
    mkdir -p "${CASE}/tree" "${CASE}/outside"
    chown "${OWNER_UID}:${OWNER_GID}" "${CASE}/tree"
    printf 'SENTINEL\n' >"${CASE}/outside/sentinel"
    chmod 644 "${CASE}/outside/sentinel"
    SENTINEL_STAT="$(stat -c '%u:%g %a' "${CASE}/outside/sentinel")"
}

sentinel_untouched() {
    [ "$(cat "${CASE}/outside/sentinel")" = 'SENTINEL' ] \
        && [ "$(stat -c '%u:%g %a' "${CASE}/outside/sentinel")" = "${SENTINEL_STAT}" ]
}

root_made_nothing() { test -z "$(find "${CASE}/tree" -mindepth 1 -user 0 -not -path '*/e2e/specs')"; }

hand_over() {
    : >"${UIDS}"
    (cd "${CASE}/tree" && PATH="${SHIMS}:${PATH}" && e2e_hand_over_dirs "${OWNER_UID}" "${OWNER_GID}") 2>"${CASE}/stderr"
}

# --- 1. the env is root's copy, outside the tree, in a folder only root writes (card 716) --
REAL_INSTALL="$(command -v install)" || exit 1
ENV_ROOT="${WORK}/env-root"
ENV_DIR="${ENV_ROOT}/orbit-e2e"
copy_env() { # CONTENT [PATH-DIR] — e2e_env_copy_dir, then e2e_env_copy_write, as e2e.sh calls them
    (PATH="${2:+$2:}${PATH}" && e2e_env_copy_dir "${ENV_ROOT}" "${ENV_DIR}" "${OWNER_GID}" \
        && printf '%s\n' "$1" | e2e_env_copy_write "${ENV_DIR}/e2e.env" "${OWNER_GID}") 2>"${WORK}/env-stderr"
}

copy_env 'APP_KEY=fresh'
check 'the env copy is written' test $? -eq 0
check 'with the content given' test "$(cat "${ENV_DIR}/e2e.env")" = 'APP_KEY=fresh'
check 'the copy is 0640 root:<app group>' test "$(stat -c '%u:%g %a' "${ENV_DIR}/e2e.env")" = "0:${OWNER_GID} 640"
check 'its folder is 0750 root:<app group>' test "$(stat -c '%u:%g %a' "${ENV_DIR}")" = "0:${OWNER_GID} 750"
copy_env 'APP_KEY=new'
check 'a second write replaces it' test "$(cat "${ENV_DIR}/e2e.env")" = 'APP_KEY=new'

fresh_case env-dir-link
OUTSIDE_STAT="$(stat -c '%u:%g %a' "${CASE}/outside")"
rm -rf -- "${ENV_ROOT:?}" && mkdir -m 755 "${ENV_ROOT}" && ln -s "${CASE}/outside" "${ENV_DIR}"
copy_env 'APP_KEY=planted'
check 'a link planted at the env folder is refused' test $? -ne 0
check 'and the refusal names it' grep -q "^${ENV_DIR} is a symbolic link" "${WORK}/env-stderr"
check 'and nothing is written behind it' test "$(ls -A "${CASE}/outside")" = sentinel
check "and the folder behind it keeps its owner and mode" test "$(stat -c '%u:%g %a' "${CASE}/outside")" = "${OUTSIDE_STAT}"
check "and the sentinel's content, owner and mode are unchanged" sentinel_untouched

# install -d re-owns a folder already there, so only a swap straight after it reaches the check.
RACE="${WORK}/race"
mkdir -m 755 "${RACE}"
cat >"${RACE}/install" <<RACE_SHIM
#!/bin/sh
for last; do :; done
${REAL_INSTALL} "\$@" || exit
[ "\$1" = -d ] && [ "\$last" = "${ENV_DIR}" ] || exit 0
case "\$RACE_MODE" in
    link) rm -rf -- "\$last" && ln -s "\$RACE_TARGET" "\$last" ;;
    nobody-owned) chown 65534 -- "\$last" ;;
esac
RACE_SHIM
chmod 755 "${RACE}/install"
for mode in nobody-owned link; do
    fresh_case "env-race-${mode}"
    rm -rf -- "${ENV_ROOT:?}"
    export RACE_MODE="${mode}" RACE_TARGET="${CASE}/outside"
    copy_env 'APP_KEY=raced' "${RACE}"
    check "an env folder made ${mode} right after install is refused" test $? -ne 0
    check 'and the refusal says why' grep -q 'is not a folder only root writes' "${WORK}/env-stderr"
    check 'and no copy is written' test ! -e "${ENV_DIR}/e2e.env" -a "$(ls -A "${CASE}/outside")" = sentinel
done
unset RACE_MODE RACE_TARGET

# --- 3. e2e/'s directories ---------------------------------------------------------------
for planted in e2e e2e/artifacts e2e/baselines; do
    fresh_case "dirs-${planted//\//-}"
    mkdir -p "${CASE}/tree/$(dirname "${planted}")"
    chown "${OWNER_UID}:${OWNER_GID}" "${CASE}/tree/$(dirname "${planted}")" "${CASE}/outside"
    ln -s "${CASE}/outside" "${CASE}/tree/${planted}"
    hand_over
    check "a link at ${planted} is refused" test $? -ne 0
    check "and the refusal names it" grep -q "^${planted} is a symbolic link" "${CASE}/stderr"
    check "and nothing is made through it" test -z "$(find "${CASE}/outside" -mindepth 1 -not -name sentinel)"
    check "and the sentinel is unchanged" sentinel_untouched
done

fresh_case dirs-new
mkdir -p "${CASE}/tree/e2e/specs"
chown "${OWNER_UID}:${OWNER_GID}" "${CASE}/tree/e2e"
SPECS_STAT="$(stat -c '%u:%g' "${CASE}/tree/e2e/specs")"
hand_over
check 'e2e/artifacts and e2e/baselines are made' test -d "${CASE}/tree/e2e/artifacts" -a -d "${CASE}/tree/e2e/baselines"
check 'by the owner rather than by root' test "$(stat -c '%u:%g' "${CASE}/tree/e2e/artifacts") $(stat -c '%u:%g' "${CASE}/tree/e2e/baselines")" = "${OWNER_UID}:${OWNER_GID} ${OWNER_UID}:${OWNER_GID}"
check 'and nothing already there is chowned' test "$(stat -c '%u:%g' "${CASE}/tree/e2e/specs")" = "${SPECS_STAT}"
check 'and root made nothing in the tree' root_made_nothing
check 'and mkdir ran with the owner uid' ran_as_owner mkdir

# --- 4. a tree the owner does not hold is refused --------------------------------------
fresh_case owner-held
check 'a tree held by the uid the files are made as is accepted' e2e_refuse_foreign_owner "${CASE}/tree" "${OWNER_UID}"
fresh_case owner-foreign
other_uid=$((OWNER_UID + 1))
e2e_refuse_foreign_owner "${CASE}/tree" "${other_uid}" 2>"${CASE}/stderr"
check 'a tree held by another uid is refused' test $? -ne 0
check 'and the refusal names the owner it needs' grep -qF "so it needs a tree uid ${other_uid} owns" "${CASE}/stderr"

# --- 5. scripts/e2e.sh goes through the library, and refuses before any write -------------
check 'e2e.sh sources the library from its own scripts/' grep -qF '. "${SCRIPTS}/lib/e2e-env.sh"' "${E2E_SH}"
sourced="$(grep -E '^[[:space:]]*(\.|source)[[:space:]]' "${E2E_SH}")"
check 'e2e.sh sources its three libraries' test "$(printf '%s\n' "${sourced}" | grep -c .)" -ge 3
check 'and sources nothing from the tree it judges: every source names ${SCRIPTS} or ${DEPLOY_LIB}' \
    test -z "$(printf '%s\n' "${sourced}" | grep -vE '^[[:space:]]*(\.|source)[[:space:]]+"\$\{(SCRIPTS|DEPLOY_LIB)\}/')"
check 'a lane run refuses copies that differ from its tree' grep -qxF '    e2e_lane_copy_matches "$CONFIG_DIR" "$ROOT" || exit 1' "${E2E_SH}"
check "a lane run's compose is e2e_lane_compose's, on root's copies and env file" \
    grep -qxF '    e2e_lane_compose "$E2E_PROJECT" "$ROOT" "$CONFIG_DIR" "$E2E_ENV_MOUNT"' "${E2E_SH}"
check "the deployed project's name is read from root's copy" \
    grep -qF 's/^name:[[:space:]]*//p'\'' "${CONFIG_DIR}/docker-compose.yml"' "${E2E_SH}"
check 'e2e.sh writes the env only through e2e_env_copy_write' grep -qE '^ +e2e_env_copy_write "\$E2E_ENV_MOUNT" ' "${E2E_SH}"
check 'e2e.sh makes e2e/ only through e2e_hand_over_dirs' grep -qE '^e2e_hand_over_dirs ' "${E2E_SH}"
writes_there="$(grep -vE '^ *#' "${E2E_SH}" \
    | grep -nE '(>|\b(tee|cp|install|mv|chown|chmod|mkdir|touch|ln)\b)[^#]*(\.env\.e2e|(^|[ "'\''=])e2e(/|[ "'\'']|$))')"
check 'and nothing else writes, moves or chowns those paths' test -z "${writes_there}"
refusal_line="$(grep -nE '^e2e_refuse_links e2e e2e/artifacts e2e/baselines ' "${E2E_SH}" | cut -d: -f1)"
first_write="$(grep -nE '^    write_env_file$' "${E2E_SH}" | head -1 | cut -d: -f1)"
check 'e2e.sh refuses links up front, before the first write' \
    test -n "${refusal_line}" -a -n "${first_write}" -a "${refusal_line:-0}" -lt "${first_write:-0}"
owner_line="$(grep -nE '^e2e_refuse_foreign_owner "\$ROOT" "\$APP_UID" \|\| fail ' "${E2E_SH}" | cut -d: -f1)"
check 'e2e.sh refuses a tree uid 115 does not hold, before the first write' \
    test -n "${owner_line}" -a -n "${first_write}" -a "${owner_line:-0}" -lt "${first_write:-0}"
dir_line="$(grep -nE '^e2e_env_copy_dir "\$E2E_ENV_ROOT" "\$E2E_ENV_DIR" "\$APP_GID" \|\| fail ' "${E2E_SH}" | cut -d: -f1)"
check "e2e.sh checks the env folder is root's alone, before the first write" \
    test -n "${dir_line}" -a -n "${first_write}" -a "${dir_line:-0}" -lt "${first_write:-0}"
check 'e2e.sh keeps the env under a pinned folder, read from no caller' grep -qx 'E2E_ENV_ROOT=/run/orbit-e2e' "${E2E_SH}"
check 'the browser reads the copy, mounted read-only outside the tree' \
    grep -qF -- '-v "${E2E_ENV_MOUNT}":/run/orbit-e2e.env:ro' "${E2E_SH}"
check 'and nothing in e2e.sh reads or writes .env.e2e' \
    test -z "$(grep -vE '^ *#' "${E2E_SH}" | grep -F '.env.e2e')"

# --- 6. the lane rerun runs root's copy of scripts/, never a file in the tree it hands over (card 1672)
# git, cp, chown and the child bash are fakes that log; the run is nobody's, so a missed fake chowns nothing.
LANE="${WORK}/lane" LANE_LOG="${WORK}/lane/log"
mkdir -p "${LANE}/bin" "${LANE}/lanes"
real_cp="$(command -v cp)" || exit 1
printf '%s\n' '#!/bin/sh' '[ "$1" = clone ] && { mkdir -p "$6/scripts/lib" "$6/docker/app" "$6/docker/web" && echo child >"$6/scripts/e2e.sh"' \
    'for f in docker-compose.yml docker-compose.e2e.yml docker-compose.e2e-lane.yml docker/app/Dockerfile docker/web/Dockerfile; do echo "$f" >"$6/$f"; done; exit; }' \
    'case "$3:$4" in rev-parse:HEAD) echo 0123abcd0123abcd ;; "rev-parse:HEAD^{tree}") echo tree ;; esac' >"${LANE}/bin/git"
printf '#!/bin/sh\necho "cp $*" >>%s\nexec %s "$@"\n' "${LANE_LOG}" "${real_cp}" >"${LANE}/bin/cp"
printf '#!/bin/sh\necho "chown $*" >>%s\n' "${LANE_LOG}" >"${LANE}/bin/chown"
printf '#!/bin/sh\necho "bash $2 tree=${E2E_LANE_TREE:-}" >>%s\n' "${LANE_LOG}" >"${LANE}/bin/bash"
chmod 755 "${LANE}/bin/git" "${LANE}/bin/cp" "${LANE}/bin/chown" "${LANE}/bin/bash"
chown -R "${OWNER_UID}:${OWNER_GID}" "${LANE}/lanes"
: >"${LANE_LOG}" && chown "${OWNER_UID}:${OWNER_GID}" "${LANE_LOG}"
setpriv --reuid="${OWNER_UID}" --regid="${OWNER_GID}" --clear-groups env PATH="${LANE}/bin:${PATH}" \
    /bin/bash -c '. "$1" && e2e_lane_rerun /src/tree "$2" "$3" "$3" --x' _ "${E2E_ENV_LIB}" "${LANE}/lanes" "${OWNER_UID}" \
    >"${LANE}/out" 2>&1
check 'the lane rerun returns the child rc' test $? -eq 0
handed="$(sed -n 's/^chown -R [0-9:]* -- //p' "${LANE_LOG}")"
child="$(sed -n 's/^bash \([^ ]*\) tree=.*/\1/p' "${LANE_LOG}")"
check 'it hands one clone to the uid and runs one child' test -n "${handed}" -a -n "${child}"
check "and the child root runs lies outside the tree it hands over" test "${child#"${handed}"/}" = "${child}"
check 'and is a copy made before the hand-over, from the root-owned clone' \
    test "$(grep -oE '^(cp|chown)' "${LANE_LOG}" | uniq | tr '\n' ' ')" = 'cp chown '
check 'the child judges the handed-over tree' grep -qxF "bash ${child} tree=${handed}" "${LANE_LOG}"
for f in docker-compose.yml docker-compose.e2e.yml docker-compose.e2e-lane.yml docker/app docker/web; do
    check "root copies ${f} beside the tree it hands over" grep -qxF "cp -R -P -- ${handed}/${f} ${handed%/repo}/${f}" "${LANE_LOG}"
done

CPY="${WORK}/copy-src"
mkdir -p "${CPY}/scripts/lib" "${CPY}/docker/app" "${CPY}/docker/web" "${WORK}/copy-dst" "${WORK}/copy-dst2"
for f in "${E2E_LANE_FILES[@]}" docker/app/Dockerfile docker/web/Dockerfile docker/app/.dockerignore; do echo "$f" >"${CPY}/${f}"; done
e2e_lane_copy "${CPY}" "${WORK}/copy-dst"
check 'e2e_lane_copy copies scripts/, the lane files and the build contexts' \
    test $? -eq 0 -a -d "${WORK}/copy-dst/scripts/lib" -a -f "${WORK}/copy-dst/docker/web/Dockerfile"
check "and the build context's .dockerignore comes from the copy" cmp -s "${CPY}/docker/app/.dockerignore" "${WORK}/copy-dst/docker/app/.dockerignore"
e2e_lane_copy_matches "${WORK}/copy-dst" "${CPY}"
check 'copies equal to their tree are accepted' test $? -eq 0
e2e_lane_config_ok "${WORK}/copy-dst" 2>"${WORK}/copy-err"
check "root's own build contexts are accepted" test $? -eq 0

# Each build-context refusal on its own copy: a file the uid owns, and a context that is a link.
cp -R -P -- "${WORK}/copy-dst" "${WORK}/ctx-owned" && chown "${OWNER_UID}" "${WORK}/ctx-owned/docker/web/Dockerfile"
e2e_lane_config_ok "${WORK}/ctx-owned" 2>"${WORK}/copy-err"
check 'a build context holding a file root does not own is refused' test $? -ne 0
check 'and the refusal names that context' grep -qF "${WORK}/ctx-owned/docker/web is a link, not a folder, or holds a file root does not own" "${WORK}/copy-err"
cp -R -P -- "${WORK}/copy-dst" "${WORK}/ctx-link" && mv -- "${WORK}/ctx-link/docker/app" "${WORK}/ctx-app" \
    && ln -s -- "${WORK}/ctx-app" "${WORK}/ctx-link/docker/app"
e2e_lane_config_ok "${WORK}/ctx-link" 2>"${WORK}/copy-err"
check 'a build context that is a link is refused' test $? -ne 0
check 'and the refusal names that context' grep -qF "${WORK}/ctx-link/docker/app is a link, not a folder, or holds a file root does not own" "${WORK}/copy-err"
check 'e2e.sh refuses a lane whose compose or build contexts fail that check' \
    grep -qxF '    e2e_lane_config_ok "$CONFIG_DIR" || exit 1' "${E2E_SH}"

echo moved >>"${CPY}/docker/app/Dockerfile"
e2e_lane_copy_matches "${WORK}/copy-dst" "${CPY}" 2>"${WORK}/copy-err"
check 'a tree whose Dockerfile changed after the copy is refused' test $? -ne 0
check 'and the refusal names its build context' grep -qF "${CPY}/docker/app differs from" "${WORK}/copy-err"
rm -rf -- "${CPY}/docker/app" && ln -s /etc "${CPY}/docker/app"
e2e_lane_copy "${CPY}" "${WORK}/copy-dst2" 2>"${WORK}/copy-err"
check 'a linked build context is refused, not copied' test $? -ne 0 -a ! -e "${WORK}/copy-dst2/docker/app"
# A link anywhere under scripts/, and one inside a build context root already copied.
mkdir -p "${WORK}/scripts-link/scripts/lib" "${WORK}/copy-dst3" && ln -s /etc/passwd "${WORK}/scripts-link/scripts/lib/planted"
e2e_lane_copy "${WORK}/scripts-link" "${WORK}/copy-dst3" 2>"${WORK}/copy-err"
check 'a link under scripts/ is refused, and scripts/ not copied' test $? -ne 0 -a ! -e "${WORK}/copy-dst3/scripts"
check 'and the refusal names scripts/' grep -qF "${WORK}/scripts-link/scripts holds a link; refusing to copy it" "${WORK}/copy-err"
cp -R -P -- "${WORK}/copy-dst" "${WORK}/ctx-inner" && ln -s /etc/passwd "${WORK}/ctx-inner/docker/web/planted"
e2e_lane_config_ok "${WORK}/ctx-inner" 2>"${WORK}/copy-err"
check 'a link inside a build context is refused' test $? -ne 0
check 'and the refusal names that context' grep -qF "${WORK}/ctx-inner/docker/web holds a link; refusing to build from it" "${WORK}/copy-err"

# --- 7. a lane's compose reads root's copies and env file, no inherited COMPOSE_* and never the clone's .env (card 1672)
CMP="${WORK}/compose"
mkdir -p "${CMP}/bin" "${CMP}/tree" "${CMP}/copy"
printf '%s\n' 'COMPOSE_FILE=/x' 'ORBIT_E2E=${PLANTED_1672:-from-the-clone}' >"${CMP}/tree/.env"
printf 'ORBIT_E2E=1\n' >"${CMP}/root.env"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$@" >"$FAKE_OUT/argv"' 'env >"$FAKE_OUT/env"' >"${CMP}/bin/docker"
chmod 755 "${CMP}/bin/docker"
env COMPOSE_FILE=/x COMPOSE_ENV_FILES="${CMP}/tree/.env" COMPOSE_PROJECT_NAME=orbit FAKE_OUT="${CMP}" PATH="${CMP}/bin:${PATH}" \
    bash -c '. "$1" && e2e_lane_compose orbit-e2e "$2" "$3" "$4" && "${E2E_COMPOSE[@]}" up' \
    _ "${E2E_ENV_LIB}" "${CMP}/tree" "${CMP}/copy" "${CMP}/root.env" >"${CMP}/out" 2>&1
check 'a lane compose call runs' test $? -eq 0
argv_after() { grep -A1 -xF -- "$1" "${CMP}/argv" | sed -n 2p; }
check "it names root's env file with --env-file" test "$(argv_after --env-file)" = "${CMP}/root.env"
check 'and only that one' test "$(grep -cxF -- --env-file "${CMP}/argv")" = 1
check 'the clone is only its project directory' test "$(argv_after --project-directory)" = "${CMP}/tree"
check "every -f is root's copy" test "$(grep -A1 -xF -- -f "${CMP}/argv" | grep -vxF -e -f -e -- | tr '\n' ' ')" \
    = "${CMP}/copy/docker-compose.e2e.yml ${CMP}/copy/docker-compose.e2e-lane.yml "
check 'no inherited COMPOSE_ variable reaches compose' test -z "$(grep -E '^COMPOSE_' "${CMP}/env")"
check "nothing points compose at the clone's .env" test -z "$(grep -hF "${CMP}/tree/.env" "${CMP}/argv" "${CMP}/env")"

# --- 8. root's lane compose files, as text: no privilege, host namespace, include, or interpolated or out-of-tree mount or build
# Only ever on root's copies: e2e.sh runs it on its lane folder, this case on a copy made the same way.
POLICY="${WORK}/policy"
mkdir -p "${POLICY}"
e2e_lane_copy "$(cd "${SCRIPT_DIR}/.." && pwd)" "${POLICY}"
check "the lane's root copy is made from this tree" test $? -eq 0
check "root's lane compose files ask for no privilege, host namespace, include, or interpolated or out-of-tree mount or build" \
    test -z "$(e2e_compose_policy "${POLICY}/docker-compose.e2e.yml" "${POLICY}/docker-compose.e2e-lane.yml" | tee "${WORK}/policy.out")"
[ -s "${WORK}/policy.out" ] && cat -- "${WORK}/policy.out" >&2
check 'and that policy flags the saved privileged mutant' \
    test -n "$(e2e_compose_policy "${SCRIPT_DIR}/tests/fixtures/e2e-compose/privileged.yml" | grep -F 'privilege or include')"
check "the env mount it allows is the one line docker-compose.e2e.yml carries" \
    grep -qxF "      - '${E2E_ENV_MOUNT_LINE}'" "${POLICY}/docker-compose.e2e.yml"
printf '%s\n' 'services:' '  app:' '    volumes:' "      - '\${E2E_ENV_MOUNT:?x}:/var/www/html/.env:rw'" \
    '    build:' '      additional_contexts:' '        up: ..' >"${WORK}/policy-bad.yml"
check 'any other E2E_ENV_MOUNT volume is flagged' \
    test -n "$(e2e_compose_policy "${WORK}/policy-bad.yml" | grep -F 'interpolated volume')"
check 'and so is additional_contexts' \
    test -n "$(e2e_compose_policy "${WORK}/policy-bad.yml" | grep -F 'additional_contexts')"
check 'no compose call in scripts/ reads a fixture as a compose file' \
    test -z "$(grep -rnE 'docker[[:space:]]+compose|COMPOSE\[@\]|E2E_[C]OMPOSE' "${SCRIPT_DIR}" --include='*.sh' | grep -F 'fixtures/')"
check "the nginx.conf bind it allows is the one line docker-compose.e2e-lane.yml carries" \
    grep -qxF "      - '${E2E_NGINX_MOUNT_LINE}'" "${POLICY}/docker-compose.e2e-lane.yml"
printf '%s\n' 'services:' '  web:' '    build:' "      context: '../docker/web'" '    volumes:' "      - '${E2E_NGINX_MOUNT_LINE}'" \
    >"${WORK}/policy-nginx.yml"
check 'policy: the pinned nginx.conf bind passes' test -z "$(e2e_compose_policy "${WORK}/policy-nginx.yml")"
printf '%s\n' 'services:' '  web:' '    volumes:' "      - '../docker/web/other.conf:/etc/nginx/nginx.conf:ro'" \
    '      - ../docker/web/nginx.conf:/etc/nginx/nginx.conf:rw' >"${WORK}/policy-dotdot.yml"
check 'policy: any other .. bind is flagged, each one' \
    test "$(e2e_compose_policy "${WORK}/policy-dotdot.yml" | grep -cF 'bind outside the tree')" = 2
printf '%s\n' 'services:' '  app:' '    build:' '      context: ../elsewhere' >"${WORK}/policy-context.yml"
check 'policy: a build context outside the pinned set is flagged' \
    test -n "$(e2e_compose_policy "${WORK}/policy-context.yml" | grep -F 'build context not pinned')"
printf '%s\n' 'services:' '  app:' '    build: ./x' >"${WORK}/policy-short.yml"
check 'policy: a short-form build path is flagged' \
    test -n "$(e2e_compose_policy "${WORK}/policy-short.yml" | grep -F 'build context not pinned')"

# --- 9. the env compose mounts is a root-owned file in the pinned folder, and no link is on its way (card 1672)
MNT="${WORK}/mnt/root"
mkdir -p "${MNT}/orbit-e2e" && printf 'ORBIT_E2E=1\n' >"${MNT}/orbit-e2e/e2e.env"
e2e_env_mount_ok "${MNT}" "${MNT}/orbit-e2e/e2e.env"
check "root's env file in the pinned folder is accepted" test $? -eq 0
e2e_env_mount_ok "${MNT}" / 2>/dev/null
check 'a mount outside the pinned folder is refused' test $? -ne 0
e2e_env_mount_ok "${MNT}" "${MNT}/orbit-e2e/../orbit-e2e/e2e.env" 2>/dev/null
check 'and so is one that climbs out with ..' test $? -ne 0
mkdir -p "${MNT}/orbit-e2e/x" && printf 'ORBIT_E2E=1\n' >"${MNT}/orbit-e2e/x/e2e.env"
e2e_env_mount_ok "${MNT}" "${MNT}/orbit-e2e/x/e2e.env" 2>/dev/null
check 'and so is a root-owned one a folder deeper than the pinned one' test $? -ne 0
mv -- "${MNT}/orbit-e2e/e2e.env" "${WORK}/mnt/real.env" && ln -s -- "${WORK}/mnt/real.env" "${MNT}/orbit-e2e/e2e.env"
e2e_env_mount_ok "${MNT}" "${MNT}/orbit-e2e/e2e.env" 2>"${WORK}/mnt.err"
check 'an env file that is a link is refused' test $? -ne 0
check 'and the refusal names it' grep -qF "${MNT}/orbit-e2e/e2e.env is not a root-owned file in ${MNT}" "${WORK}/mnt.err"
rm -f -- "${MNT}/orbit-e2e/e2e.env" && mv -- "${WORK}/mnt/real.env" "${MNT}/orbit-e2e/e2e.env" \
    && chown "${OWNER_UID}" "${MNT}/orbit-e2e"
e2e_env_mount_ok "${MNT}" "${MNT}/orbit-e2e/e2e.env" 2>/dev/null
check 'an env folder root does not own is refused' test $? -ne 0
check 'e2e.sh checks the mount before compose reads it, in a run and in --down' \
    test "$(grep -cxE ' *e2e_env_mount_ok "\$E2E_ENV_ROOT" "\$E2E_ENV_MOUNT" \|\| exit 1' "${E2E_SH}")" = 2
check 'and drops any E2E_ENV_MOUNT it inherits' grep -qx 'unset E2E_ENV_MOUNT' "${E2E_SH}"

# --- 10. compose's resolved lane config builds only app and web, from root's copies, and mounts root's nginx.conf (card 1672)
# A missing jq fails here rather than skipping: without it every lane run refuses to build.
check 'jq is installed, so a lane run can read the resolved config' test -n "$(command -v jq)"
RES="${WORK}/resolved" RC="${WORK}/resolved/lane"
mkdir -p "${RES}"
resolved_json() { # APP_CONTEXT APP_DOCKERFILE WEB_CONTEXT NGINX_SOURCE POSTGRES_EXTRA
    printf '{"services":{"app":{"build":{"context":"%s","dockerfile":"%s"}},"web":{"build":{"context":"%s","dockerfile":"Dockerfile"},"volumes":[{"type":"bind","source":"%s","target":"/etc/nginx/nginx.conf","read_only":true}]},"postgres":{"image":"postgres:16"%s}}}\n' "$@"
}
resolved_json "${RC}/docker/app" Dockerfile "${RC}/docker/web" "${RC}/docker/web/nginx.conf" '' >"${RES}/good.json"
resolved_json "${RC}/repo/docker/app" Dockerfile "${RC}/docker/web" "${RC}/docker/web/nginx.conf" '' >"${RES}/clone-context.json"
resolved_json "${RC}/docker/app" Dockerfile "${RC}/docker/web" "${RC}/repo/docker/web/nginx.conf" '' >"${RES}/clone-nginx.json"
resolved_json "${RC}/docker/app" Dockerfile "${RC}/docker/web" "${RC}/docker/web/nginx.conf" ',"build":{"context":"/x"}' >"${RES}/extra.json"
resolved_json "${RC}/docker/app" /etc/Dockerfile "${RC}/docker/web" "${RC}/docker/web/nginx.conf" '' >"${RES}/dockerfile-abs.json"
resolved_json "${RC}/docker/app" ../../repo/Dockerfile "${RC}/docker/web" "${RC}/docker/web/nginx.conf" '' >"${RES}/dockerfile-up.json"
: >"${RES}/empty.json"
e2e_lane_resolved_ok "${RC}" <"${RES}/good.json" 2>"${RES}/err"
check "resolved: root's contexts, Dockerfile and nginx.conf are accepted" test $? -eq 0
resolved_refused() { # LABEL JSON STDERR_TEXT
    e2e_lane_resolved_ok "${RC}" <"${RES}/$2" 2>"${RES}/err"
    check "resolved: $1 is refused" test $? -ne 0
    check "resolved: and the refusal for $1 says why" grep -qF "$3" "${RES}/err"
}
resolved_refused 'an app context in the clone' clone-context.json "app builds from ${RC}/repo/docker/app"
resolved_refused "web's nginx.conf bound from the clone" clone-nginx.json "web mounts nginx.conf from ${RC}/repo/docker/web/nginx.conf"
resolved_refused 'an extra built service' extra.json 'postgres builds from /x'
resolved_refused 'an absolute Dockerfile' dockerfile-abs.json 'app builds with dockerfile /etc/Dockerfile'
resolved_refused 'a Dockerfile path with ..' dockerfile-up.json 'app builds with dockerfile ../../repo/Dockerfile'
resolved_refused 'empty stdin' empty.json "jq could not read the resolved compose config for ${RC}"
check 'e2e.sh checks the resolved config, read once, before the build' \
    grep -qxF '[ -z "${E2E_LANE_TREE:-}" ] || e2e_lane_resolved_checked "$CONFIG_DIR" "$ROOT" "$E2E_PROJECT" "$E2E_ENV_MOUNT" "${COMPOSE[@]}" || exit 1' "${E2E_SH}"
check 'and sources the fleet compose policy from DEPLOY_LIB' grep -qxF '. "${DEPLOY_LIB}/compose.sh"' "${E2E_SH}"

# The same JSON under the deploy's FLEET_COMPOSE_POLICY: its F rules, and P paths only in the clone, <lane>/docker or the env file.
RENV="${WORK}/run/e2e.env"
jq -c --arg t "${RC}/repo" --arg e "${RENV}" '.name = "orbit-e2e"
    | .networks = {"orbit-e2e": {"name": "orbit-e2e_orbit-e2e", "driver": "bridge"}}
    | .services.app.volumes = [{"type": "bind", "source": $t, "target": "/var/www/html"},
        {"type": "bind", "source": $e, "target": "/var/www/html/.env", "read_only": true}]' \
    "${RES}/good.json" >"${RES}/fleet-good.json"
fake_compose() { cat -- "${FAKE_JSON}"; }
fleet_checked() { # JSON [COMPOSE] — e2e_lane_resolved_checked with a compose that prints RES/JSON
    FAKE_JSON="${RES}/$1" e2e_lane_resolved_checked "${RC}" "${RC}/repo" orbit-e2e "${RENV}" "${2:-fake_compose}" 2>"${RES}/err"
}
fleet_checked fleet-good.json
check 'fleet policy: the lane config, with its clone and env-file binds, passes' test $? -eq 0
fleet_refused() { # LABEL NAME JQ STDERR_TEXT
    jq -c "$3" "${RES}/fleet-good.json" >"${RES}/fleet-$2.json"
    fleet_checked "fleet-$2.json"
    check "fleet policy: $1 is refused" test $? -ne 0
    check "fleet policy: and the refusal for $1 says why" grep -qF "$4" "${RES}/err"
}
fleet_refused 'security_opt seccomp:unconfined' seccomp '.services.app.security_opt = ["seccomp:unconfined"]' 'compose app sets security_opt, which'
fleet_refused 'network_mode container:' netns '.services.app.network_mode = "container:x"' 'compose app sets network_mode (container:), which'
fleet_refused 'volumes_from container:' volfrom '.services.app.volumes_from = ["container:x"]' 'compose app sets volumes_from (container:), which'
fleet_refused 'privileged' priv '.services.app.privileged = true' 'compose app sets privileged, which'
fleet_refused 'cap_add' cap '.services.app.cap_add = ["SYS_ADMIN"]' 'compose app sets cap_add, which'
fleet_refused 'build.ssh' ssh '.services.app.build.ssh = ["default"]' 'compose app sets build.ssh, which'
fleet_refused 'build.entitlements' ent '.services.web.build.entitlements = ["network.host"]' 'compose web sets build.entitlements, which'
fleet_refused 'an env_file outside root'"'"'s copies' envfile '.services.app.env_file = [{"path": "/etc/hostname", "required": true}]' 'compose app: env_file reaches outside'
fleet_refused 'a top-level secret file' secret '.secrets = {"s": {"file": "/etc/hostname"}}' 'compose secret s: file reaches outside'
fleet_refused 'a volume with driver_opts' drvopts '.volumes = {"v": {"driver_opts": {"type": "none", "o": "bind", "device": "/"}}}' 'compose volume v sets driver_opts, which'
fleet_refused 'an external network' extnet '.networks.n = {"name": "bridge", "external": true}' 'compose network n sets external (not on the shared list), which'
fleet_refused 'a bind in the lane folder outside its docker copies' lanebind \
    '.services.web.volumes += [{"type": "bind", "source": "'"${RC}"'/bare.git", "target": "/x"}]' 'compose web: volumes reaches outside'
fleet_refused 'a bind of a path inside the clone' clonesub \
    '.services.app.volumes += [{"type": "bind", "source": "'"${RC}"'/repo/storage", "target": "/x"}]' 'compose app: volumes reaches outside'
fleet_refused 'an env_file inside the clone' cloneenv \
    '.services.app.env_file = [{"path": "'"${RC}"'/repo/.env", "required": true}]' 'compose app: env_file reaches outside'
(unset FLEET_COMPOSE_POLICY; fleet_checked fleet-good.json)
check 'fleet policy: an unloaded policy is refused' test $? -ne 0
check 'fleet policy: and the refusal for an unloaded policy says why' grep -qF 'the fleet compose policy is not loaded' "${RES}/err"
fleet_checked empty.json
check 'resolved: an empty compose config is refused' test $? -ne 0
check 'resolved: and that refusal says why' grep -qF "compose config failed or printed nothing for ${RC}" "${RES}/err"
e2e_lane_fleet_policy_ok "${RC}" "${RC}/repo" orbit-e2e "${RENV}" '' 2>"${RES}/err"
check 'fleet policy: an empty config, passed to the policy on its own, is refused' test $? -ne 0
check 'fleet policy: and that refusal says why' grep -qF "compose config printed nothing for ${RC}" "${RES}/err"
fleet_checked fleet-good.json false
check 'resolved: a failed compose config is refused, though its output would pass' test $? -ne 0

# --- 11. a lane's --down line runs root's copy, and root refuses to run a lane clone's own scripts (card 1672)
check 'e2e_lane_line prints the line that runs root'"'"'s copy on the clone' \
    test "$(e2e_lane_line /srv/worker-scratch/t-e2e-1/repo /srv/worker-scratch/t-e2e-1/scripts --down)" \
    = 'E2E_LANE_TREE=/srv/worker-scratch/t-e2e-1/repo bash /srv/worker-scratch/t-e2e-1/scripts/e2e.sh --down'
check 'and quotes each path for the shell' \
    test "$(e2e_lane_line '/a b/repo' '/a b/scripts' --down)" = 'E2E_LANE_TREE=/a\ b/repo bash /a\ b/scripts/e2e.sh --down'
LR="${WORK}/lane-root"
e2e_lane_not_direct "${LR}/x-e2e-1/repo" "${LR}" --down 2>"${WORK}/not-direct.err"
check 'not-direct: a root run in a lane clone is refused' test $? -ne 0
check "and the refusal prints root's copy's line" \
    grep -qF "E2E_LANE_TREE=${LR}/x-e2e-1/repo bash ${LR}/x-e2e-1/scripts/e2e.sh --down" "${WORK}/not-direct.err"
e2e_lane_not_direct "${LR}/x-ci-1/repo" "${LR}" --down 2>"${WORK}/not-direct.err"
check 'a tree that is not a lane clone is allowed' test $? -eq 0
check 'e2e.sh refuses a root run in a lane clone before the ledger names HEAD' \
    grep -qxF '[ -n "${E2E_LANE_TREE:-}" ] || [ "$(id -u)" -ne 0 ] || e2e_lane_not_direct "$ROOT" "$E2E_LANE_ROOT" "$@" || exit 1' "${E2E_SH}"
check "e2e.sh's lane --down line comes from e2e_lane_line" \
    grep -qxF '    DOWN_LINE="$(e2e_lane_line "$ROOT" "$SCRIPTS" --down)"' "${E2E_SH}"
check 'and the --keep note prints it' grep -qxF '        note "tear it down with: ${DOWN_LINE}"' "${E2E_SH}"

if [ "$fails" -gt 0 ]; then
    printf '\n%d check(s) failed\n' "$fails" >&2
    exit 1
fi
printf '\nall checks passed\n'
