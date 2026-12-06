# shellcheck shell=bash
# A root suite's fixed work dir, so every PATH it builds is literal text. decision: root-suites-work-in-a-literal-dir

tr_refuse() { printf '%s: REFUSED: %s\n' "${TR_SUITE:-test-root}" "$1" >&2; return 1; }

# A real directory (no symlink), owned by root, that neither group nor others can write.
tr_dir_safe() {
    case "$(stat -c '%u %A' -- "$1" 2>/dev/null)" in
        "0 "d????-??-?) return 0 ;;
    esac
    return 1
}

# parent, run dir, lock: read-only fd 9 holds the lock for the whole run, so a run dir already there is a killed run's.
tr_take_root() {
    [ -e "$1" ] || [ -L "$1" ] || mkdir -m 755 -- "$1" || tr_refuse "cannot make $1" || return 1
    tr_dir_safe "$1" || tr_refuse "$1 is not a real directory only root can write" || return 1
    [ ! -L "$3" ] || tr_refuse "the lock $3 is a symlink" || return 1
    { : >>"$3" && exec 9<"$3"; } || tr_refuse "cannot open the lock $3" || return 1
    flock -w 300 9 || tr_refuse "waited 300 s for the lock $3, which another run still holds" || return 1
    if [ -e "$2" ] || [ -L "$2" ]; then
        tr_dir_safe "$2" || tr_refuse "$2 is left from a killed run but is not a real directory only root can write, so it stays" || return 1
        rm -rf -- "$2" || tr_refuse "cannot remove $2, left from a killed run" || return 1
    fi
    mkdir -m 755 -- "$2" || tr_refuse "cannot make $2" || return 1
}

# parent, run dir: removed only while both are still real directories only root can write.
tr_drop_root() {
    if tr_dir_safe "$1" && tr_dir_safe "$2"; then
        rm -rf -- "$2"
    else
        tr_refuse "$2 is left in place, as it or $1 is not a real directory only root can write"
    fi
}
