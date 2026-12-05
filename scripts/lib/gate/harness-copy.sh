# shellcheck shell=bash
# A harness reads its scripts from a sealed copy, never from the caller's tree. decision: harness-copies-are-sealed
HARNESS_COPY_OWNER=${EUID}

harness_copy() { # <source dir> <absent dest>: lays, seals and checks the copy, or says REFUSED and returns 1
    if ! { /usr/bin/mkdir -- "$2" && /usr/bin/cp -r -- "$1/." "$2/" && /usr/bin/chmod -R a-w -- "$2"; }; then
        printf 'REFUSED: could not lay the harness copy %s from %s\n' "$2" "$1" >&2
        return 1
    fi
    harness_copy_check "$1" "$2"
}

harness_copy_check() { # <source dir> <copy>
    local found
    found=$(/usr/bin/find "$2" -type l -print -quit 2>&1)
    if [ -n "${found}" ]; then
        printf 'REFUSED: the harness copy %s holds a symbolic link, which the seal does not cover: %s\n' "$2" "${found}" >&2
        return 1
    fi
    found=$(/usr/bin/find "$2" -perm /222 -print -quit 2>&1)
    if [ -n "${found}" ]; then
        printf 'REFUSED: the harness copy %s is writable: %s\n' "$2" "${found}" >&2
        return 1
    fi
    found=$(/usr/bin/find "$2" ! -user "${HARNESS_COPY_OWNER}" -print -quit 2>&1)
    if [ -n "${found}" ]; then
        printf "REFUSED: the harness copy %s is not its runner's, uid %s: %s\n" "$2" "${HARNESS_COPY_OWNER}" "${found}" >&2
        return 1
    fi
    if ! /usr/bin/diff -rq --no-dereference -- "$1" "$2" >/dev/null 2>&1; then
        printf 'REFUSED: the harness copy %s differs from %s: compare them with: diff -rq %s %s\n' "$2" "$1" "$1" "$2" >&2
        return 1
    fi
}

# <dir>: a sealed tree is removed only after its runner can write it again.
harness_copy_remove() { /usr/bin/chmod -R u+w -- "$1" && /usr/bin/rm -rf -- "$1"; }
