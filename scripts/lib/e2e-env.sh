# shellcheck shell=bash
# Sourced by scripts/e2e.sh, which runs as root inside an app-owned tree; root itself
# writes, chowns and chmods nothing there, and keeps the env in /run. decision: e2e-writes-refuse-links

e2e_refuse_links() { # PATH...
    local p
    for p in "$@"; do
        if [ -L "$p" ]; then
            printf '%s is a symbolic link; refusing to write through it\n' "$p" >&2
            return 1
        fi
    done
}

e2e_refuse_foreign_owner() { # DIR UID — every file here is made as UID, so the tree must be its
    local owner
    owner="$(stat -c %u -- "$1")" || return 1
    if [ "$owner" != "$2" ]; then
        printf '%s is owned by uid %s; the browser gate makes its files as uid %s, so it needs a tree uid %s owns\n' \
            "$1" "$owner" "$2" "$2" >&2
        return 1
    fi
}

# What root's compose, docker build and e2e.sh read in a lane, copied beside the clone at the same path.
E2E_LANE_FILES=(docker-compose.yml docker-compose.e2e.yml docker-compose.e2e-lane.yml)
E2E_LANE_CONTEXTS=(docker/app docker/web)

e2e_lane_copy() { # CLONE LANE — root's copies of scripts/, E2E_LANE_FILES and the build contexts, made while root owns the clone
    local f links
    links="$(find "$1/scripts" -type l -print -quit)" && [ -z "$links" ] || { printf '%s/scripts holds a link; refusing to copy it\n' "$1" >&2; return 1; }
    cp -R -P -- "$1/scripts" "$2/scripts" || return 1
    for f in "${E2E_LANE_FILES[@]}" "${E2E_LANE_CONTEXTS[@]}"; do
        if [ -L "$1/$f" ] || { [ ! -f "$1/$f" ] && [ ! -d "$1/$f" ]; }; then
            printf '%s/%s is not a plain file or folder; refusing to copy it\n' "$1" "$f" >&2
            return 1
        fi
        mkdir -p -- "$2/$(dirname -- "$f")" && cp -R -P -- "$1/$f" "$2/$f" || return 1
    done
}

e2e_lane_copy_matches() { # COPY TREE — the scripts and files root runs and reads equal the tree's own
    local p
    for p in scripts "${E2E_LANE_FILES[@]}" "${E2E_LANE_CONTEXTS[@]}"; do
        if ! diff -rq --no-dereference -- "$1/$p" "$2/$p" >/dev/null; then
            printf '%s/%s differs from %s/%s, the copy running here; refusing to judge that tree with other scripts or compose files\n' \
                "$2" "$p" "$1" "$p" >&2
            return 1
        fi
    done
}

# The one interpolated volume a lane's compose may carry: e2e.sh sets E2E_ENV_MOUNT from a constant.
E2E_ENV_MOUNT_LINE='${E2E_ENV_MOUNT:?docker-compose.e2e.yml needs E2E_ENV_MOUNT — run scripts/e2e.sh instead}:/var/www/html/.env:ro'
# The one `..` bind: docker-compose.e2e-lane.yml's nginx.conf from root's copy, replacing the clone's by target.
E2E_NGINX_MOUNT_LINE='../docker/web/nginx.conf:/etc/nginx/nginx.conf:ro'
# The only build contexts: root's copies in the lane file, which override the base file's in-tree two.
E2E_CONTEXT_LINES=' ../docker/app ../docker/web ./docker/app ./docker/web '

e2e_compose_policy() { # FILE... — prints each line of root's lane compose copies that asks for privilege, a host namespace, an include, an unpinned build context or an interpolated or out-of-tree mount or build
    awk -v q="'" -v envmount="$E2E_ENV_MOUNT_LINE" -v nginxmount="$E2E_NGINX_MOUNT_LINE" -v contexts="$E2E_CONTEXT_LINES" '
        function why(w) { printf "%s:%d: %s: %s\n", FILENAME, FNR, w, $0 }
        /^[ \t]*(#|$)/ { next }
        { ind = match($0, /[^ ]/) - 1 }
        blk != "" && ind <= bind { blk = "" }
        /^[ \t]*-?[ \t]*(privileged|cap_add|devices|include|extends|additional_contexts):/ { why("privilege or include") }
        $0 ~ "^[ \t]*(pid|network_mode|ipc|userns_mode):[ \t]*[" q "\"]?host" { why("host namespace") }
        /^[ \t]*image:.*\$/ { why("interpolated image") }
        blk == "build" && /\$/ { why("interpolated build") }
        blk == "build" && /^[ \t]*context:/ { s = $0; sub("^[ \t]*context:[ \t]*[" q "\"]?", "", s); sub("[" q "\"]?[ \t]*$", "", s); if (!index(contexts, " " s " ")) why("build context not pinned") }
        blk == "volumes" && (/^[ \t]*- / || /^[ \t]*(source|device):/) {
            s = $0
            sub("^[ \t]*(-[ \t]*)?((source|device):[ \t]*)?[" q "\"]?", "", s)
            sub("[" q "\"]?[ \t]*$", "", s)
            if (s == envmount) next
            if (s == nginxmount) next
            if (s ~ /\$/) why("interpolated volume")
            else if (s ~ /^[\/~]/ || s ~ /(^|\/)\.\.(\/|:|$)/) why("bind outside the tree")
        }
        /^[ \t]*(build|volumes):/ { blk = ($0 ~ /build:/ ? "build" : "volumes"); bind = ind; if ($0 ~ /\$/) why("interpolated " blk) }
        /^[ \t]*build:[ \t]*[^ \t#]/ { why("build context not pinned") }
    ' "$@"
}

e2e_lane_config_ok() { # COPY — root's compose copies pass e2e_compose_policy, and every build context is a root-only folder
    local c bad foreign links
    bad="$(e2e_compose_policy "$1/docker-compose.e2e.yml" "$1/docker-compose.e2e-lane.yml")" || return 1
    if [ -n "$bad" ]; then
        printf '%s\n%s: refusing to run that compose as root\n' "$bad" "$1" >&2
        return 1
    fi
    for c in "${E2E_LANE_CONTEXTS[@]}"; do
        foreign="$(find "$1/$c" ! -user 0 -print -quit 2>/dev/null)" || foreign=unreadable
        [ ! -L "$1/$c" ] && [ -d "$1/$c" ] && [ -z "$foreign" ] || { printf '%s/%s is a link, not a folder, or holds a file root does not own; refusing to build from it\n' "$1" "$c" >&2; return 1; }
        links="$(find "$1/$c" -type l -print -quit)" && [ -z "$links" ] || { printf '%s/%s holds a link; refusing to build from it\n' "$1" "$c" >&2; return 1; }
    done
}

e2e_lane_resolved_ok() { # COPY — compose's resolved config, JSON on stdin, builds only app and web, from COPY's contexts and a Dockerfile inside them, and mounts COPY's nginx.conf
    local bad
    bad="$(jq -n -r --arg c "$1" 'input
        | (.services // {} | to_entries[] | select(.value.build != null)
            | select((.key == "app" or .key == "web") | not) | "\(.key) builds from \(.value.build.context)"),
          (["app", "web"][] as $s | select(.services[$s].build.context != "\($c)/docker/\($s)") | "\($s) builds from \(.services[$s].build.context)"),
          (["app", "web"][] as $s | .services[$s].build.dockerfile // "" | select(startswith("/") or contains("..")) | "\($s) builds with dockerfile \(.)"),
          ([.services.web.volumes[]? | select(.target == "/etc/nginx/nginx.conf") | .source]
            | select(. != ["\($c)/docker/web/nginx.conf"]) | "web mounts nginx.conf from \(join(", "))")')" \
        || { printf 'jq could not read the resolved compose config for %s; refusing to build\n' "$1" >&2; return 1; }
    [ -z "$bad" ] || { printf '%s\n%s: refusing to build or mount from anything but root'\''s copies there\n' "$bad" "$1" >&2; return 1; }
}

# The deploy's own policy text, sourced from DEPLOY_LIB, never copied; its A list is the deploy's, not a lane's.
e2e_lane_fleet_policy_ok() { # COPY TREE PROJECT ENV_FILE JSON — the resolved config breaks no F rule, its P paths are under COPY/docker, and it binds only those, exactly TREE or exactly ENV_FILE
    local rules kind svc key path real tree docker envf
    [[ $5 == *[![:space:]]* ]] || { printf 'compose config printed nothing for %s; refusing to build\n' "$1" >&2; return 1; }
    [ -n "${FLEET_COMPOSE_POLICY:-}" ] || { printf 'the fleet compose policy is not loaded; refusing to build\n' >&2; return 1; }
    rules="$(printf '%s' "$5" | jq -r --arg app "$3" --arg shared "${FLEET_COMPOSE_SHARED_NETWORKS:-}" "$FLEET_COMPOSE_POLICY")" || { printf 'jq could not apply the fleet compose policy to the resolved config for %s; refusing to build\n' "$1" >&2; return 1; }
    tree="$(realpath -m -- "$2")" docker="$(realpath -m -- "$1/docker")" envf="$(realpath -m -- "$4")"
    while IFS=$'\t' read -r kind svc key path; do
        [ "$kind" != F ] || { printf 'compose %s sets %s, which root'\''s compose does not run (fleet compose policy); refusing to build\n' "$svc" "$key" >&2; return 1; }
        [ "$kind" = P ] || continue
        real=''
        [[ $path != /* ]] || real="$(realpath -m -- "$path")"
        [[ -n $real && ( "$real/" == "$docker"/* || ( $key == volumes && ( $real == "$tree" || $real == "$envf" ) ) ) ]] || { printf 'compose %s: %s reaches outside %s, and is not a bind of exactly %s or the e2e env file (fleet compose policy); refusing to build\n' "$svc" "$key" "$docker" "$2" >&2; return 1; }
    done <<<"$rules"
}

e2e_lane_resolved_checked() { # COPY TREE PROJECT ENV_FILE COMPOSE... — compose's resolved config, read once, passes e2e_lane_resolved_ok and the fleet policy
    local json
    json="$("${@:5}" --profile '*' config --no-env-resolution --format json)" && [[ $json == *[![:space:]]* ]] || { printf 'compose config failed or printed nothing for %s; refusing to build\n' "$1" >&2; return 1; }
    e2e_lane_resolved_ok "$1" <<<"$json" || return 1
    e2e_lane_fleet_policy_ok "${@:1:4}" "$json" || return 1
}

e2e_env_mount_ok() { # BASE FILE — FILE is BASE/<dir>/<file>, and it, its folder, BASE and BASE's parent are root's and no link
    local p ok=0
    case "$2" in
        */../*|*/..|*/./*|"$1"/*/*/*) ;;
        "$1"/*/*) ok=1 ;;
    esac
    [ -f "$2" ] || ok=0
    for p in "$2" "${2%/*}" "$1" "${1%/*}"; do
        if [ -L "$p" ] || [ "$(stat -c %u -- "$p" 2>/dev/null)" != 0 ]; then ok=0; fi
    done
    [ "$ok" -eq 0 ] || return 0
    printf '%s is not a root-owned file in %s, or a link is on its way; refusing to mount the e2e env from it\n' "$2" "$1" >&2
    return 1
}

e2e_lane_compose() { # PROJECT TREE COPY ENV_FILE — sets E2E_COMPOSE: root's compose files and env file, the tree only as project directory
    unset -v "${!COMPOSE_@}"
    # shellcheck disable=SC2034 # read by e2e.sh, which sources this lib
    E2E_COMPOSE=(docker compose -p "$1" --project-directory "$2" \
        -f "$3/docker-compose.e2e.yml" -f "$3/docker-compose.e2e-lane.yml" --env-file "$4")
}

e2e_lane_line() { # TREE SCRIPTS ARGS... — the command that runs root's copy of e2e.sh in SCRIPTS on a lane's clone TREE
    local tree=$1 scripts=$2
    shift 2
    printf 'E2E_LANE_TREE=%q bash %q' "$tree" "${scripts}/e2e.sh"
    [ "$#" -eq 0 ] || printf ' %q' "$@"
    printf '\n'
}

e2e_lane_not_direct() { # TREE LANE_ROOT ARGS... — refuses a lane's clone run by its own uid-owned scripts, and prints root's copy's line
    case "$1" in
        "$2"/*-e2e-*/repo)
            printf '%s is a lane clone uid 115 owns, so root does not run its scripts; run root'\''s copy:\n    %s\n' "$1" "$(e2e_lane_line "$1" "${1%/repo}/scripts" "${@:3}")" >&2
            return 1 ;;
    esac
}

e2e_lane_rerun() { # ROOT LANE_ROOT UID GID ARGS... — e2e.sh, from root's copy of scripts/, on a UID-owned clone of ROOT's HEAD
    local root=$1 base=$2 uid=$3 gid=$4 sha lane rc=0 keep=0 a
    shift 4
    for a in "$@"; do
        case "$a" in
            --keep) keep=1 ;;
            --update-snapshots*|-u)
                printf 'the baselines would be written into a throwaway clone; run %s from a uid %s clone instead\n' "$a" "$uid" >&2
                return 1 ;;
        esac
    done
    if [ -n "$(git -C "$root" status --porcelain)" ]; then
        printf '%s has uncommitted changes; the uid %s clone would not carry them, so commit first\n' "$root" "$uid" >&2
        return 1
    fi
    sha="$(git -C "$root" rev-parse HEAD)" || return 1
    lane="${base}/$(basename -- "$root")-e2e-${sha:0:8}"
    if [ -e "$lane" ]; then
        printf 'the lane %s is left over from an earlier run or in use by a running gate; once no gate uses it, remove it with: rm -rf -- %s\n' "$lane" "$lane" >&2
        return 1
    fi
    mkdir -m 0755 -- "$lane" || return 1
    trap '[ "$keep" -eq 1 ] || rm -rf -- "${lane:?}"; exit 143' TERM
    trap '[ "$keep" -eq 1 ] || rm -rf -- "${lane:?}"; exit 130' INT
    git clone -q --no-hardlinks -- "$root" "${lane}/repo" && git -C "${lane}/repo" checkout -q "$sha" \
        && [ "$(git -C "${lane}/repo" rev-parse 'HEAD^{tree}')" = "$(git -C "$root" rev-parse 'HEAD^{tree}')" ] \
        && e2e_lane_copy "${lane}/repo" "$lane" \
        && chown -R "${uid}:${gid}" -- "${lane}/repo" \
        && E2E_LANE_TREE="${lane}/repo" bash -- "${lane}/scripts/e2e.sh" "$@" || rc=$?
    trap - INT TERM
    if [ "$rc" -ne 0 ] || [ "$keep" -eq 1 ]; then
        printf 'the lane %s is kept (its stack, artifacts or baselines may be in use); remove it with: rm -rf -- %s\n' "$lane" "$lane" >&2
    else
        rm -rf -- "${lane:?}"
    fi
    return "$rc"
}

e2e_as_owner() { # UID GID COMMAND... — root drops to that uid; e2e.sh runs only as root
    local uid=$1 gid=$2
    shift 2
    setpriv --reuid="$uid" --regid="$gid" --clear-groups -- "$@"
}

e2e_env_copy_dir() { # PARENT DIR GID — DIR made 0750 root:GID under a root-only PARENT, and checked after
    e2e_refuse_links "$1" "$2" || return 1
    install -d -o 0 -g 0 -m 0755 -- "$1" && install -d -o 0 -g "$3" -m 0750 -- "$2" || return 1
    if [ -L "$1" ] || [ -L "$2" ] || [ "$(stat -c '%u' -- "$1")" != 0 ] || [ "$(stat -c '%u:%a' -- "$2")" != 0:750 ]; then
        printf '%s is not a folder only root writes; refusing to keep the e2e env there\n' "$2" >&2
        return 1
    fi
}

e2e_env_copy_write() { # FILE GID — the content arrives on stdin; FILE is 0640 root:GID
    rm -f -- "$1" && install -m 0640 -o 0 -g "$2" /dev/null "$1" && cat >"$1"
}

e2e_hand_over_dirs() { # UID GID — e2e/artifacts and e2e/baselines, made as the browser's user
    e2e_refuse_links e2e e2e/artifacts e2e/baselines || return 1
    e2e_as_owner "$1" "$2" mkdir -p e2e/artifacts e2e/baselines
}
