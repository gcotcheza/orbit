#!/usr/bin/env bash
# Guards scripts/lib/gate/check-filter.sh on fakes in a temp directory, and that no gate or deploy passes its argv.
#
#   scripts/check-filter-test.sh
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/gate/check-filter.sh
. "${SCRIPT_DIR}/lib/gate/check-filter.sh"
# shellcheck source=scripts/lib/gate/mutant-verdict.sh
. "${SCRIPT_DIR}/lib/gate/mutant-verdict.sh"

W="$(mktemp -d)" || exit 1
trap 'rm -rf "${W:?}"' EXIT

fails=0
pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; fails=$((fails + 1)); }
equals() {
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — got [$2], expected [$3]"; fi
}

# --- a name is a whole check name, ended the way find_red ends one -------------
matches() { cf_name_matches "$1" "$2" && echo yes || echo no; }
equals 'a check is its own name' "$(matches 'and it asks gh nothing' 'and it asks gh nothing')" yes
equals 'equals ends a name with " is ["' "$(matches 'and it asks gh nothing is []' 'and it asks gh nothing')" yes
equals 'a name may end on a comma' "$(matches 'a check, with more' 'a check')" yes
equals 'a name may end on a colon' "$(matches 'a check: with more' 'a check')" yes
equals 'a name may end on " ("' "$(matches 'a check (with more)' 'a check')" yes
equals 'a name may end on a dash' "$(matches 'a check — with more' 'a check')" yes
equals 'a fragment of a name is not that name' "$(matches 'and it asks gh nothing is []' 'and it asks gh')" no
equals 'a name longer than the check is not it' "$(matches 'a check' 'a check that is longer')" no
equals 'a name is matched as text, never as a glob' "$(matches 'a b' 'a [b]*')" no

# The filter must accept exactly the names find_red can see go red.
printf 'FAIL %s\n' 'and it asks gh nothing is [x], expected []' 'a check, with more' 'a check in alpha — no [y]' >"${W}/red.log"
agree=''
for name in 'and it asks gh nothing' 'and it asks gh' 'a check' 'a check in alpha' 'a check in' 'alpha'; do
    while IFS= read -r line; do
        text=${line#FAIL }
        printf '%s\n' "${line}" >"${W}/one.log"
        f=no; find_red "${W}/one.log" "${name}" >/dev/null && f=yes
        [ "$(matches "${text}" "${name}")" = "${f}" ] || agree+="[${name}] on [${text}] "
    done <"${W}/red.log"
done
equals 'cf_name_matches agrees with find_red on every name and line' "${agree}" ''

# --- a checks file and a map name the cases to run ------------------------------
printf '%s\t%s\n' - 'a check outside any case' alpha 'a check in alpha' alpha 'and it asks gh nothing is []' \
    beta 'and it asks gh nothing is []' beta 'a check, with more' >"${W}/map"
cases() { printf '%s\n' "$@" >"${W}/checks"; cf_cases_for "${W}/checks" "${W}/map" 2>"${W}/err"; echo "rc=$?"; }
equals 'a check is run in the case it passed in' "$(cases 'a check in alpha')" $'alpha\nrc=0'
equals 'a check two cases print runs both, each once' "$(cases 'and it asks gh nothing' 'a check in alpha')" $'alpha\nbeta\nrc=0'
equals 'a name ending on a comma finds that check only' "$(cases 'a check')" $'beta\nrc=0'
equals 'blank lines in the checks file are not names' "$(cases '' 'a check in alpha' '')" $'alpha\nrc=0'

refused() { # label, expected rc:message start, checks file, map file
    local out
    out="$(cf_cases_for "$3" "$4" 2>&1 >/dev/null)"
    equals "$1" "$?:${out:0:$((${#2} - 2))}" "$2"
}
printf '%s\n' 'a check in alpha' 'a check outside any case' >"${W}/outside"
refused 'a check that passes outside every case is refused, so its mutant runs unfiltered' \
    "2:check-filter: REFUSED: the check [a check outside any case] passes outside any case" "${W}/outside" "${W}/map"
printf '%s\n' 'a check nobody prints' >"${W}/unknown"
refused 'a name the map lacks is refused' "2:check-filter: REFUSED: the map holds no check named [a check nobody prints]" "${W}/unknown" "${W}/map"
printf '%s\n' 'and it asks gh' >"${W}/fragment"
refused 'a fragment of a name is refused' "2:check-filter: REFUSED: the map holds no check named [and it asks gh]" "${W}/fragment" "${W}/map"
printf '\n\n' >"${W}/blank"
refused 'a checks file naming nothing is refused' "2:check-filter: REFUSED: the checks file ${W}/blank names nothing" "${W}/blank" "${W}/map"
: >"${W}/empty-checks"
refused 'an empty checks file is refused' "2:check-filter: REFUSED: the checks file ${W}/empty-checks names nothing" "${W}/empty-checks" "${W}/map"
refused 'a missing checks file is refused' "2:check-filter: REFUSED: the checks file ${W}/none is missing" "${W}/none" "${W}/map"
refused 'a missing map is refused' "2:check-filter: REFUSED: the map ${W}/no-map is missing or empty" "${W}/fragment" "${W}/no-map"
: >"${W}/empty-map"
refused 'an empty map is refused' "2:check-filter: REFUSED: the map ${W}/empty-map is missing or empty" "${W}/fragment" "${W}/empty-map"
printf 'alpha a check with no tab\n' >"${W}/bad-map"
refused 'a map line that is not case<TAB>check is refused' \
    "2:check-filter: REFUSED: the map ${W}/bad-map has a line that is not case<TAB>check" "${W}/fragment" "${W}/bad-map"

# --- the suite's argv -----------------------------------------------------------
parsed() { ( cf_parse_args "$@" 2>"${W}/err"; rc=$?; printf '%s|%s|%s|%s' "${rc}" "${CF_MODE}" "${CF_CASE_LIST//$'\n'/,}" "$(head -c 60 "${W}/err")" ); }
equals 'no argv is the whole suite' "$(parsed)" '0|||'
printf 'stale\n' >"${W}/out-map"
equals '--write-map is the baseline' "$(parsed --write-map "${W}/out-map")" '0|map||'
equals 'and it starts the map empty' "$(wc -c <"${W}/out-map")" 0
unwritable="check-filter: REFUSED: cannot write the map ${W}/no-dir/map"
equals 'a map that cannot be written is refused' "$(parsed --write-map "${W}/no-dir/map")" "2|||${unwritable:0:60}"
printf '%s\n' 'and it asks gh nothing' >"${W}/checks"
equals '--checks with --map filters to their cases' "$(parsed --checks "${W}/checks" --map "${W}/map")" '0|filter|alpha,beta|'
equals '--checks with no --map is refused' "$(parsed --checks "${W}/checks")" \
    '2|||check-filter: REFUSED: --checks came with no --map, so no ch'
equals 'a refused filter never leaves filter mode set' "$(parsed --checks "${W}/fragment" --map "${W}/map")" \
    '2|||check-filter: REFUSED: the map holds no check named [and it '
equals 'any other argv is a usage refusal' "$(parsed --skip alpha)" \
    '2|||check-filter: REFUSED: usage: deploy-test.sh [--write-map <f'
equals '--map before --checks is a usage refusal' "$(parsed --map "${W}/map" --checks "${W}/checks")" \
    '2|||check-filter: REFUSED: usage: deploy-test.sh [--write-map <f'

# --- which case runs, and what the map and the end of a run say -----------------
wanted() { ( CF_MODE=$1 CF_CASE_LIST=$2; cf_case_wanted "$3" && echo "run ${CF_CASE}" || echo "skip ${CF_CASE}" ); }
equals 'a filtered run runs a case it names' "$(wanted filter $'alpha\nbeta\n' beta)" 'run beta'
equals 'and skips one it does not' "$(wanted filter $'alpha\nbeta\n' gamma)" 'skip gamma'
equals 'and a prefix of a named case is not it' "$(wanted filter $'alpha\n' alph)" 'skip alph'
equals 'an unfiltered run runs every case' "$(wanted '' '' gamma)" 'run gamma'

: >"${W}/written"
(
    CF_MODE=map CF_MAP_OUT="${W}/written"
    cf_ok 'before any case'
    cf_case_wanted alpha
    cf_ok $'a check is [two\nlines]'
    cf_failed 'a failure is not mapped'
    cf_case_end
    cf_ok 'after the case closed'
)
equals 'the map holds one case<TAB>first line per ok, - outside a case' "$(cat "${W}/written")" \
    $'-\tbefore any case\nalpha\ta check is [two\n-\tafter the case closed'
printf '%s\t%s\n' alpha 'a check in alpha' - 'after the case closed' >"${W}/after-map"
printf '%s\n' 'after the case closed' >"${W}/after"
refused 'so a check printed between cases sends its mutant to the whole suite' \
    "2:check-filter: REFUSED: the check [after the case closed] passes outside any case" "${W}/after" "${W}/after-map"

# --- one pristine filtered run per distinct set of cases -----------------------
printf '%s\n' 'a check, with more' 'a check in alpha' >"${W}/set1"; printf '%s\n' 'and it asks gh nothing' >"${W}/set2"
printf '%s\n' 'a check in alpha' >"${W}/set3"; printf '%s\n' 'a check outside any case' >"${W}/set4"
printf '%s\n' 'a check in alpha' 'a check in alpha' >"${W}/set5"
equals 'checks selecting the same cases are one set, and a refused set runs no pristine filtered suite' \
    "$(cf_distinct_cases "${W}/map" "${W}/set1" "${W}/set2" "${W}/set3" "${W}/set4" "${W}/set5")" "${W}/set1"$'\n'"${W}/set3"
printf '%s\n' 'first line' 'the red line' >"${W}/run.log"
equals 'a green pristine filtered run passes, silently' "$(cf_prove_case_set 0 "${W}/run.log" "${W}/set1" 2>&1; echo "rc=$?")" 'rc=0'
equals 'a red one stops, showing the run and naming its checks' "$(cf_prove_case_set 1 "${W}/run.log" "${W}/set1" 2>&1; echo "rc=$?")" \
    $'first line\nthe red line\ndeploy-mutants: MUTANT_STOP: the unmutated suite is not green filtered to [a check, with more|a check in alpha] (rc 1), so no mutant was run\nrc=1'
equals 'and so does a run killed by a signal' "$(cf_prove_case_set 143 "${W}/run.log" "${W}/set1" 2>/dev/null; echo "rc=$?")" 'rc=1'
equals 'a map not written in full is reported' "$( (CF_MODE=map CF_MAP_OUT="${W}/no-dir/map"; cf_ok x 2>/dev/null; cf_finish) )" \
    "the map ${W}/no-dir/map could not be written in full"

finish() { ( CF_MODE=filter; CF_NAMES=("${@}"); cf_ok 'seen ok is [1]'; cf_failed 'seen failed — no [x]'; cf_finish ) }
equals 'a named check that printed ok or FAIL is no problem' "$(finish 'seen ok' 'seen failed')" ''
equals 'a named check that printed neither is one line' "$(finish 'seen ok' 'never printed')" \
    'the named check [never printed] printed neither ok nor FAIL'
printf 'FAIL check-filter: %s\n' "$(finish 'never printed')" >"${W}/unseen.log"
equals 'and the suite'"'"'s FAIL for it is never read as that check going red' \
    "$(find_red "${W}/unseen.log" 'never printed' && echo red || echo 'not red')" 'not red'

# --- every case of the suite is wrapped so it can be skipped alone --------------
printf '%s\n' 'pre() { :; }' 'if cf_case_wanted a; then' 'fixture a' 'contains x "${OUT}"' 'cf_case_end' 'fi # a' 'TIMED=1' \
    'if cf_case_wanted b-2; then' 'stalled b-2 argv' 'cf_case_end' 'fi # b-2' >"${W}/good.sh"
equals 'a suite whose cases are all wrapped passes' "$(cf_unwrapped_cases "${W}/good.sh")" ''
printf '%s\n' 'fixture a' 'contains x' >"${W}/bare.sh"
equals 'a case with no wrapper is named' "$(cf_unwrapped_cases "${W}/bare.sh")" 'line 1: case a is not opened by if cf_case_wanted a; then'
printf '%s\n' 'if cf_case_wanted a; then' 'fm_case b good' 'cf_case_end' 'fi # a' >"${W}/other.sh"
equals 'a wrapper naming another case is named' "$(cf_unwrapped_cases "${W}/other.sh")" 'line 2: case b is not opened by if cf_case_wanted b; then'
printf '%s\n' 'if cf_case_wanted a; then' 'fixture a' 'cf_case_end' 'fi # b' >"${W}/close.sh"
equals 'a close naming another case is named' "$(cf_unwrapped_cases "${W}/close.sh")" 'line 4: fi # b closes case [a]'
printf '%s\n' 'if cf_case_wanted a; then' 'fixture a' 'contains x' 'fi # a' >"${W}/no-end.sh"
equals 'a case closing without cf_case_end is named' "$(cf_unwrapped_cases "${W}/no-end.sh")" 'line 4: case a closes without cf_case_end'
printf '%s\n' 'if cf_case_wanted a; then' 'fm_case a "${FM_GOOD}"' 'cf_case_end' 'fi # a' >"${W}/value.sh"
equals 'a case opening on a value is named' "$(cf_unwrapped_cases "${W}/value.sh")" \
    'line 2: case a opens on a value another case left: fm_case a "${FM_GOOD}"'
printf '%s\n' 'if cf_case_wanted a; then' 'fixture a "$(moved)"' 'cf_case_end' 'fi # a' >"${W}/subst.sh"
equals 'and so is one opening on a substitution' "$(cf_unwrapped_cases "${W}/subst.sh")" \
    'line 2: case a opens on a value another case left: fixture a "$(moved)"'
printf '%s\n' 'if cf_case_wanted a; then' 'fixture a' 'helper() {' '}' 'cf_case_end' 'fi # a' >"${W}/fn.sh"
equals 'a function defined inside a case is named' "$(cf_unwrapped_cases "${W}/fn.sh")" 'line 3: a function is defined inside case a'
printf '%s\n' 'if cf_case_wanted a; then' 'fixture a' 'if cf_case_wanted b; then' 'fixture b' 'cf_case_end' 'fi # b' >"${W}/nest.sh"
equals 'a case opened inside another is named' "$(cf_unwrapped_cases "${W}/nest.sh")" 'line 3: case b opens inside case a'
printf '%s\n' 'if cf_case_wanted a; then' 'fixture a' >"${W}/open.sh"
equals 'a case never closed is named' "$(cf_unwrapped_cases "${W}/open.sh")" 'case a is never closed'
equals 'scripts/deploy-test.sh wraps every case it lays' "$(cf_unwrapped_cases "${SCRIPT_DIR}/deploy-test.sh")" ''
equals 'and it wraps as many cases as its list names' \
    "$(grep -c '^if cf_case_wanted ' "${SCRIPT_DIR}/deploy-test.sh")" "$(grep -cvE '^(#|-|$)' "${SCRIPT_DIR}/deploy-test-cases.txt")"

# --- only the mutant harness hands the suite a filter ---------------------------
for f in check.sh deploy.sh; do
    equals "scripts/${f} never passes the case filter's argv" "$(grep -cE -- '--(checks|map|write-map)( |$|")' "${SCRIPT_DIR}/${f}")" 0
done
equals 'scripts/deploy-mutants.sh passes it once per kind' \
    "$(grep -cF -- '--write-map "${CASE_MAP}"' "${SCRIPT_DIR}/deploy-mutants.sh"):$(grep -cF -- 'harness_args=(--checks "${dir}/expects" --map "${CASE_MAP}")' "${SCRIPT_DIR}/deploy-mutants.sh"):$(grep -cF -- '--checks "${expects}" --map "${CASE_MAP}"' "${SCRIPT_DIR}/deploy-mutants.sh")" 1:1:1
equals 'and that run, whole, is followed by the line that judges it and stops on a red' \
    "$(grep -A1 -xF -- '    TMPDIR="${WORK}/filtered/tmp" bash -- "${SCRIPT_DIR}/deploy-test.sh" --checks "${expects}" --map "${CASE_MAP}" >"${WORK}/filtered.out" 2>&1' \
        "${SCRIPT_DIR}/deploy-mutants.sh" | tail -n +2)" \
    '    cf_prove_case_set "$?" "${WORK}/filtered.out" "${expects}" || exit "${MUTANT_STOP}"'
equals 'and so does an unmutated suite that wrote no case map' "$(grep -cxF 'if [ ! -s "${CASE_MAP}" ]; then' "${SCRIPT_DIR}/deploy-mutants.sh"):$(
    grep -A2 -xF 'if [ ! -s "${CASE_MAP}" ]; then' "${SCRIPT_DIR}/deploy-mutants.sh" | grep -cx '    exit 1')" 1:1
equals 'and a worker refuses a case map that is missing or empty' \
    "$(grep -cE '^    if \[ "\$1" = .--worker. \] .* && \[ -s "\$3" \]; then$' "${SCRIPT_DIR}/deploy-mutants.sh")" 1

[ "${fails}" -eq 0 ] || { printf 'check-filter: %s check(s) failed\n' "${fails}" >&2; exit 1; }
printf 'check-filter: all checks passed\n'
