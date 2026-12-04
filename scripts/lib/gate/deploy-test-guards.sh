# shellcheck shell=bash
# What scripts/deploy-test.sh checks before root runs anything under /srv/deploy-test/orbit.
# decision: deploy-test-runs-literal-paths-under-one-root

# dir, mode: a directory owned by uid 0 with exactly that mode; stat reads a link itself, as 777.
dt_dir_is_roots() {
    [ -d "$1" ] && [ "$(/usr/bin/stat -c '%u %a' -- "$1")" = "0 $2" ]
}

# path...: prints the first of them, or of what is under them, that another uid owns or can write.
dt_not_roots_alone() {
    /usr/bin/find "$@" \( ! -user 0 -o -perm /022 \) -print -quit 2>&1
}

# What deploy.sh runs by variable; unset, each falls back to the real program, as root.
DT_PROGRAM_SEAMS='DEPLOY_GIT DEPLOY_GIT_AS DEPLOY_GH DEPLOY_HEAVY DEPLOY_DOCKER DEPLOY_GPG DEPLOY_CLOCK DEPLOY_MIRROR_GIT'

# prints each seam that is unset, or whose program word is not an absolute path in a dir root alone can write.
dt_program_seams() {
    local seam prog dir
    for seam in ${DT_PROGRAM_SEAMS}; do
        prog="${!seam:-}"
        prog="${prog%% *}"
        case "${prog}" in
            '') printf '%s is unset\n' "${seam}"; continue ;;
            /*) ;;
            *) printf '%s runs %s, not an absolute path\n' "${seam}" "${prog}"; continue ;;
        esac
        dir="${prog%/*}"
        if [ -L "${dir:-/}" ] || [ ! -d "${dir:-/}" ] \
            || [ -n "$(/usr/bin/find "${dir:-/}" -maxdepth 0 \( ! -user 0 -o -perm /022 \) -print 2>&1)" ]; then
            printf '%s runs %s, in a dir that is not root'"'"'s alone\n' "${seam}" "${prog}"
        fi
    done
}

# suite: prints each run line whose literal case directory is not the case declared above it.
dt_call_sites() {
    awk '/^[[:space:]]*(fixture|fm_case|stalled) [a-z0-9-]+/ { for (i = 1; i <= NF; i++) if ($i ~ /^(fixture|fm_case|stalled)$/) { cur = $(i + 1); break } }
        {
            line = $0
            while (match(line, /(PATH=|\/bin\/bash )\/srv\/deploy-test\/orbit\/[^\/]+\//)) {
                seg = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
                sub(/^(PATH=|\/bin\/bash )\/srv\/deploy-test\/orbit\//, "", seg); sub(/\/$/, "", seg)
                if (seg != cur) printf "line %d runs under %s, but its case is %s\n", NR, seg, (cur == "" ? "none" : cur)
            }
        }' "$1"
}

# suite, list: prints every case the suite lays that the list does not name as a root case, and the reverse.
dt_case_list() {
    diff <(grep -oE '^[[:space:]]*(fixture|fm_case|stalled) [a-z0-9-]+' "$1" | awk '{print $2}' | sort) \
        <(grep -vE '^(#|-|$)' "$2" | sort) | grep -E '^[<>]'
}
