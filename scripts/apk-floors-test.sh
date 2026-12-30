#!/bin/bash
# Runs <tree>'s scripts/lib/gate/apk-floors.sh over `apk list -I` fixtures written to disk; no container is involved.
#   bash scripts/apk-floors-test.sh <tree>
set -uo pipefail

[ $# -eq 1 ] && [ -f "$1/scripts/lib/gate/apk-floors.sh" ] || { printf 'usage: apk-floors-test.sh <tree with scripts/lib/gate/apk-floors.sh>\n' >&2; exit 2; }
CHECK="$(cd -- "$1" && pwd -P)/scripts/lib/gate/apk-floors.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
FLOORS=(libxml2=2.13.9-r5 brotli-libs=1.2.1-r0 curl=8.23.0-r0 libcurl=8.23.0-r0 busybox=1.37.0-r35 zlib=1.4-r0)

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
contains() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1 — no [$3] in:"$'\n'"$2" ;; esac; }
absent() { case "$2" in *"$3"*) fail "$1 — [$3] is in:"$'\n'"$2" ;; *) pass "$1" ;; esac; }
equals() { if [ "$2" = "$3" ]; then pass "$1 is [$3]"; else fail "$1 is [$2], expected [$3]"; fi; }

# listing <name> <name-version>…: an `apk list -I` file, one installed package a line.
listing() {
    local file="${WORK}/$1" nv
    shift
    : >"${file}"
    for nv in "$@"; do printf '%s x86_64 {%s} (MIT) [installed]\n' "${nv}" "${nv%%-[0-9]*}" >>"${file}"; done
}
run_check() { # <fixture> [floors…]
    local fixture=$1
    shift
    [ $# -gt 0 ] || set -- "${FLOORS[@]}"
    OUT="$(bash -- "${CHECK}" "$@" <"${WORK}/${fixture}" 2>&1)"
    RC=$?
}

listing old musl-1.2.5-r10 libxml2-2.13.9-r2 brotli-libs-1.2.0-r1 libcurl-8.22.0-r0
listing fixed libxml2-utils-2.13.9-r1 libxml2-2.13.9-r5 brotli-libs-1.2.1-r0 curl-dev-8.20.0-r0 curl-8.23.0-r0 libcurl-8.23.0-r10 busybox-1.37.0-r35 zlib-1.4-r0
listing oldbusybox libxml2-2.13.9-r5 brotli-libs-1.2.1-r0 curl-8.23.0-r0 libcurl-8.23.0-r0 busybox-1.37.0-r31 zlib-1.4-r0
listing oldzlib libxml2-2.13.9-r5 brotli-libs-1.2.1-r0 curl-8.23.0-r0 libcurl-8.23.0-r0 busybox-1.37.0-r35 zlib-1.3.2-r1
listing bare musl-1.2.5-r10 alpine-baselayout-3.7.2-r1
listing empty

run_check old
equals '1 a listing under its floors fails' "${RC}" 1
contains '1 and names the package and the version it ships' "${OUT}" 'BELOW: libxml2 2.13.9-r2 is under its floor 2.13.9-r5'
contains '1 a lower patch is under its floor' "${OUT}" 'BELOW: brotli-libs 1.2.0-r1 is under its floor 1.2.1-r0'
contains '1 a lower minor is under its floor' "${OUT}" 'BELOW: libcurl 8.22.0-r0 is under its floor 8.23.0-r0'
contains '1 a package not installed has no floor to meet' "${OUT}" 'absent: curl'
contains '1 and the count says what was judged' "${OUT}" 'floors: 3 present, 3 failing'
run_check oldbusybox
equals '1 a listing with only busybox under its floor fails' "${RC}" 1
contains '1 and names busybox' "${OUT}" 'BELOW: busybox 1.37.0-r31 is under its floor 1.37.0-r35'
run_check oldzlib
equals '1 a listing with only zlib under its floor fails' "${RC}" 1
contains '1 and names zlib' "${OUT}" 'BELOW: zlib 1.3.2-r1 is under its floor 1.4-r0'

run_check fixed
equals '2 a listing at or above every floor passes' "${RC}" 0
contains '2 an equal version is at its floor' "${OUT}" 'ok: libxml2 2.13.9-r5 (floor 2.13.9-r5)'
contains '2 a release r10 is above r0, numerically' "${OUT}" 'ok: libcurl 8.23.0-r10 (floor 8.23.0-r0)'
contains '2 curl-dev is not read as curl' "${OUT}" 'ok: curl 8.23.0-r0 (floor 8.23.0-r0)'
absent '2 libxml2-utils is not read as libxml2' "${OUT}" '2.13.9-r1'
contains '2 and the count says all six were judged' "${OUT}" 'floors: 6 present, 0 failing'

run_check fixed 'libcurl=8.23.0-r9'
equals '3 r10 is above r9, not below it as text would sort' "${RC}" 0
run_check old 'libxml2=2.13.10-r0'
equals '3 2.13.9 is below 2.13.10, not above it as text would sort' "${RC}" 1
contains '3 and says so' "${OUT}" 'BELOW: libxml2 2.13.9-r2 is under its floor 2.13.10-r0'

run_check bare
equals '4 a listing with none of the floored packages judged nothing and fails' "${RC}" 1
contains '4 and the count shows it' "${OUT}" 'floors: 0 present, 0 failing'

run_check empty
equals '5 an empty listing fails' "${RC}" 1

if [ "${fails}" -ne 0 ]; then
    printf '\napk-floors-test: %s check(s) failed\n' "${fails}" >&2
    exit 1
fi
printf '\napk-floors-test: all checks passed\n'
