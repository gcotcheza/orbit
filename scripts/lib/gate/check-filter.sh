# shellcheck shell=bash
# Which cases of scripts/deploy-test.sh a mutant runs, by argv only: --write-map <file> maps each passing check to its
# case, and --checks <file> --map <file> runs only the cases the named checks pass in. decision: a-mutant-runs-only-the-cases-it-names
CF_MODE=''
CF_MAP_OUT=''
CF_MAP_BROKEN=''
CF_CASE=-
CF_CASE_LIST=''
CF_NAMES=()
CF_SEEN=()

cf_refuse() { printf 'check-filter: REFUSED: %s\n' "$1" >&2; return 2; }

# text, name: the six ways find_red (lib/gate/mutant-verdict.sh) lets a check name end.
cf_name_matches() {
    case $1 in
        "$2" | "$2,"* | "$2:"* | "$2 ("* | "$2 — "* | "$2 is ["*) return 0 ;;
    esac
    return 1
}

# checks file, map file: prints each case the named checks pass in, once; refuses before any case runs.
cf_cases_for() {
    local checks=$1 map=$2 name line text found cases='' n=0
    [ -f "${map}" ] && [ -s "${map}" ] || { cf_refuse "the map ${map} is missing or empty, so no check can be found in it"; return; }
    [ -f "${checks}" ] || { cf_refuse "the checks file ${checks} is missing"; return; }
    while IFS= read -r line; do
        case ${line} in
            ?*$'\t'?*) ;;
            *) cf_refuse "the map ${map} has a line that is not case<TAB>check: [${line}]"; return ;;
        esac
    done <"${map}"
    while IFS= read -r name; do
        [ -n "${name}" ] || continue
        n=$((n + 1))
        found=''
        while IFS= read -r line; do
            text=${line#*$'\t'}
            cf_name_matches "${text}" "${name}" || continue
            found=1
            line=${line%%$'\t'*}
            [ "${line}" != - ] || { cf_refuse "the check [${name}] passes outside any case, so only the whole suite runs it"; return; }
            case $'\n'"${cases}" in *$'\n'"${line}"$'\n'*) ;; *) cases+="${line}"$'\n' ;; esac
        done <"${map}"
        [ -n "${found}" ] || { cf_refuse "the map holds no check named [${name}]; a name must be a whole check name, never a fragment of one"; return; }
    done <"${checks}"
    [ "${n}" -gt 0 ] || { cf_refuse "the checks file ${checks} names nothing, so no case would run"; return; }
    printf '%s' "${cases}"
}

# map, checks files: prints the first of each set of files whose checks select the same cases; a refused one is skipped.
cf_distinct_cases() {
    local map=$1 f key seen=$'\n'
    shift
    for f in "$@"; do
        key="$(cf_cases_for "${f}" "${map}" 2>/dev/null)" || continue
        key="$(printf '%s' "${key}" | LC_ALL=C sort | paste -sd ' ')"
        case ${seen} in *$'\n'"${key}"$'\n'*) continue ;; esac
        seen+="${key}"$'\n'
        printf '%s\n' "${f}"
    done
}

# rc, log, checks file of one pristine filtered run: 0 when green, else shows the run and names its checks.
# The caller runs the suite by literal text, since root's exec guard refuses a program word built at run time.
cf_prove_case_set() {
    [ "$1" = 0 ] && return 0
    tail -20 "$2" >&2
    printf 'deploy-mutants: MUTANT_STOP: the unmutated suite is not green filtered to [%s] (rc %s), so no mutant was run\n' \
        "$(paste -sd '|' "$3")" "$1" >&2
    return 1
}

# The suite's own "$@": nothing, --write-map <file>, or --checks <file> --map <file>.
cf_parse_args() {
    local usage='usage: deploy-test.sh [--write-map <file> | --checks <file> --map <file>]'
    [ $# -gt 0 ] || return 0
    if [ "$1" = --write-map ] && [ $# -eq 2 ]; then
        { : >"$2"; } 2>/dev/null || { cf_refuse "cannot write the map $2"; return; }
        CF_MODE=map CF_MAP_OUT=$2
        return 0
    fi
    if [ "$1" = --checks ] && [ $# -eq 4 ] && [ "$3" = --map ]; then
        CF_CASE_LIST="$(cf_cases_for "$2" "$4")" || return 2
        mapfile -t CF_NAMES < <(grep -v '^$' "$2")
        CF_MODE=filter
        return 0
    fi
    [ "$1" != --checks ] || [ $# -ne 2 ] || { cf_refuse "--checks came with no --map, so no check can be found"; return; }
    cf_refuse "${usage}"
}

# case: true when it is to run; each ok line until cf_case_end is mapped to it.
cf_case_wanted() {
    CF_CASE=$1
    [ "${CF_MODE}" = filter ] || return 0
    case $'\n'"${CF_CASE_LIST}"$'\n' in *$'\n'"$1"$'\n'*) return 0 ;; esac
    return 1
}

cf_case_end() {
    CF_CASE=-
}

cf_ok() {
    case ${CF_MODE} in
        map) printf '%s\t%s\n' "${CF_CASE}" "${1%%$'\n'*}" >>"${CF_MAP_OUT}" || CF_MAP_BROKEN=1 ;;
        filter) CF_SEEN+=("${1%%$'\n'*}") ;;
    esac
}

cf_failed() {
    [ "${CF_MODE}" != filter ] || CF_SEEN+=("${1%%$'\n'*}")
}

# One line per problem the suite must fail on: a named check that printed neither ok nor FAIL, or a map not written.
cf_finish() {
    local name seen found
    [ -z "${CF_MAP_BROKEN}" ] || printf 'the map %s could not be written in full\n' "${CF_MAP_OUT}"
    [ "${CF_MODE}" = filter ] || return 0
    for name in "${CF_NAMES[@]}"; do
        found=''
        for seen in "${CF_SEEN[@]}"; do
            cf_name_matches "${seen}" "${name}" && { found=1; break; }
        done
        [ -n "${found}" ] || printf 'the named check [%s] printed neither ok nor FAIL\n' "${name}"
    done
}

# suite: each case opens on a `$`-free line under `if cf_case_wanted <it>; then` and closes on `cf_case_end`, `fi # <it>`,
# with no function inside, so a skipped case takes nothing another case needs and leaves nothing to the next.
cf_unwrapped_cases() {
    awk '
        /^(fixture|fm_case|stalled) [a-z0-9-]+/ {
            if (open != $2 || prev !~ /^if cf_case_wanted /) printf "line %d: case %s is not opened by if cf_case_wanted %s; then\n", NR, $2, $2
            if (index($0, "$")) printf "line %d: case %s opens on a value another case left: %s\n", NR, $2, $0
        }
        /^if cf_case_wanted / { name = $3; sub(/;$/, "", name); if (open != "") printf "line %d: case %s opens inside case %s\n", NR, name, open; open = name }
        /^fi # / {
            if ($3 != open) printf "line %d: fi # %s closes case [%s]\n", NR, $3, open
            if (prev != "cf_case_end") printf "line %d: case %s closes without cf_case_end\n", NR, $3
            open = ""
        }
        /^[a-z_]+\(\) *\{/ { if (open != "") printf "line %d: a function is defined inside case %s\n", NR, open }
        { prev = $0 }
        END { if (open != "") printf "case %s is never closed\n", open }
    ' "$1"
}
