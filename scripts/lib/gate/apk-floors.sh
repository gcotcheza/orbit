#!/bin/bash
# Judges `apk list -I` text on stdin against <package>=<floor>…; exits 1 on a package under its floor or none judged.
set -uo pipefail

# Orders two apk versions as '<', '=' or '>' by sort -V; scripts/apk-floors-test.sh holds the cases it must get right.
order() {
    if [ "$1" = "$2" ]; then echo '='
    elif [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; then echo '<'
    else echo '>'; fi
}

listing=$(cat)
present=0
failing=0
for pair in "$@"; do
    package=${pair%%=*}
    floor=${pair#*=}
    version=''
    while read -r name_version _; do
        rest=${name_version#"$package"-}
        if [ "$rest" != "$name_version" ] && [[ $rest =~ ^[0-9][^-]*-r[0-9]+$ ]]; then version=$rest; break; fi
    done <<<"$listing"
    if [ -z "$version" ]; then
        echo "absent: $package"
        continue
    fi
    present=$((present + 1))
    case $(order "$version" "$floor") in
        '<') echo "BELOW: $package $version is under its floor $floor"; failing=$((failing + 1)) ;;
        *) echo "ok: $package $version (floor $floor)" ;;
    esac
done
echo "floors: $present present, $failing failing"
[ "$present" -gt 0 ] && [ "$failing" -eq 0 ]
