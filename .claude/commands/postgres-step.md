# Moving Postgres to a new pin

**Never run; not for production before one trial** on a throwaway Postgres. That holds for the
five blocks on this page; the change that records the trial removes this line and the same
words above each block.

`scripts/deploy.sh` leaves Postgres in the container it runs. A full deploy's DONE says
`postgres-not-on-its-pin` while Postgres runs another image than `docker-compose.yml` names.
After a merge that moves the postgres `image:` within version 18, wait for DONE, then run the
move block. Another major version needs its own plan: the block refuses it.
(decision: databases-move-by-hand)

**Never revert #191, the change that brought the `--no-deps` flags, before the way back by hand,
below, is done.** The revert takes the flags away, so its own deploy replaces the database with no
copy. Even after the way back that deploy recreates the container, on the old version, because
the image is named differently. Reverting only a later pin keeps the flags and leaves the database
where it runs.

## Before you start

- **The site is down while the block runs.** It stops the app, horizon and the scheduler, because
  they write to the database.
- **Not between 03:00 and 09:30 Europe/Amsterdam.** The commands in `routes/console.php` start
  between 03:10 and 09:00, and one due while the scheduler is stopped is missed. A morning's prices
  cannot be fetched later.
- Merge nothing until you are done: a merge deploys by itself. Each block takes the deploy lock,
  so it stops if a deploy runs, and a deploy is refused while the block runs. Between two blocks
  nothing holds it.
- Run as root, inside tmux: a lost connection halfway leaves services stopped. Each block is its
  own shell (W8): save it to a file and run `bash <file>`.

## The move

Before anything moves, the block dumps the database to a new folder in `/var/backups` that only
root can open, reads that dump through to its end, and compares its number of tables and its
total number of rows with the live database. The folder keeps that pair in `counts`, and the block
asks the moved database for it again before the app starts. It says "postgres moved" once the
two agree. Postgres must be running. The comparison with `HEAD` catches a mistake, not an attacker.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  set -o pipefail
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one"; exit 1; }
  PINREF="$(sed -n 's/^ *image: \(postgres:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}\)$/\1/p' docker-compose.yml | sort -u)"
  [ "$(printf '%s\n' "$PINREF" | grep -c .)" = 1 ] || { echo "STOP: docker-compose.yml does not name one postgres pin"; exit 1; }
  PINNED="${PINREF#postgres:}"; PINNED="${PINNED%%-*}"
  docker image inspect "$PINREF" >/dev/null 2>&1 || docker pull -q "$PINREF" >/dev/null || { echo "STOP: cannot pull $PINREF"; exit 1; }
  WANT="$(docker image inspect -f '{{.Id}}' "$PINREF")"
  HAVE="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q postgres)")"
  OLD="$(docker image inspect -f '{{index .RepoDigests 0}}' "$HAVE")"
  RUNNING="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "show server_version"' </dev/null)"
  [ -n "$WANT" ] && [ -n "$HAVE" ] && [ -n "$RUNNING" ] && [[ "$OLD" =~ ^postgres@sha256:[0-9a-f]{64}$ ]] || { echo "STOP: cannot read the pinned image '$WANT', the running image '$HAVE' ('$OLD') or its version '$RUNNING'; is postgres running?"; exit 1; }
  [ "$HAVE" != "$WANT" ] || { echo "STOP: postgres already runs $PINREF"; exit 1; }
  [ "${PINNED%%.*} ${RUNNING%%.*}" = "18 18" ] || { echo "STOP: this page moves postgres within version 18; the pin is $PINNED and $RUNNING runs"; exit 1; }
  DIR="/var/backups/orbit-postgres-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -m 700 "${DIR:?}" || { echo "STOP: cannot make $DIR"; exit 1; }
  printf 'services:\n  postgres:\n    image: %s\n' "$OLD" >"${DIR:?}/old-image.yml" || { echo "STOP: cannot write $DIR/old-image.yml"; exit 1; }
  printf '%s\n' "select count(*), coalesce(sum((xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text::bigint), 0) from pg_tables where schemaname not in ('pg_catalog', 'information_schema');" >"${DIR:?}/count.sql" || { echo "STOP: cannot write $DIR/count.sql"; exit 1; }
  echo "old image: $OLD, version $RUNNING; for the way back: DIR=$DIR"
  docker compose -p orbit -f docker-compose.yml stop app horizon scheduler || { docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler; docker compose -p orbit -f docker-compose.yml restart web; echo "STOP: could not stop app, horizon and scheduler; they were asked to start again, see docker compose ps; postgres was not touched"; exit 1; }
  docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' </dev/null >"${DIR:?}/orbit.dump" || { docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler; docker compose -p orbit -f docker-compose.yml restart web; echo "STOP: the dump failed, what there is stands in $DIR; app, horizon and scheduler were asked to start again, see docker compose ps; postgres was not touched"; exit 1; }
  LIVE="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -F " " -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <"${DIR:?}/count.sql")"
  DUMPED="$(docker run --rm -i --entrypoint sh --network none "$OLD" -c 'pg_restore -f -' <"${DIR:?}/orbit.dump" | awk 'd && $0 == "\\." {d=0; next} d {n++; next} /^COPY .* FROM stdin;$/ {d=1; t++} END {print t+0, n+0}')" || DUMPED="unreadable"
  { [[ "$LIVE" =~ ^[1-9][0-9]*\ [0-9]+$ ]] && [ "$DUMPED" = "$LIVE" ] && printf '%s\n' "$LIVE" >"${DIR:?}/counts"; } || { docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler; docker compose -p orbit -f docker-compose.yml restart web; echo "STOP: the dump holds '$DUMPED' (tables, rows), the database '$LIVE', or the pair could not be saved in $DIR; app, horizon and scheduler were asked to start again, see docker compose ps; postgres was not touched"; exit 1; }
  echo "dump whole in $DIR: $LIVE (tables, rows); recreating postgres"
  docker compose -p orbit -f docker-compose.yml up -d --no-deps -t 120 --wait --wait-timeout 180 postgres || { echo "STOP: postgres did not come back healthy; app, horizon and scheduler stand still; go back with DIR=$DIR, route (a) first"; exit 1; }
  NOW="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q postgres)")"
  VERSION="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT version()"' </dev/null)"
  [ "$NOW" = "$WANT" ] && [[ "$VERSION" == "PostgreSQL $PINNED "* ]] || { echo "STOP: postgres runs image '$NOW', '$VERSION', expected $PINREF; app, horizon and scheduler stand still; go back with DIR=$DIR"; exit 1; }
  MOVED="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -F " " -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <"${DIR:?}/count.sql")"
  [ "$MOVED" = "$LIVE" ] || { echo "STOP: the moved database holds '$MOVED' (tables, rows), before it was '$LIVE'; app, horizon and scheduler stand still; go back with DIR=$DIR, route (b)"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler && docker compose -p orbit -f docker-compose.yml restart web || { echo "STOP: postgres moved and holds the same data, but app, horizon, scheduler or web did not start; see docker compose ps; dump kept in $DIR"; exit 1; }
  echo "postgres moved from $OLD to $PINREF; $VERSION; $MOVED (tables, rows) before and after; way back: DIR=$DIR"
  echo "once the site is verified: rm -- '$DIR/orbit.dump' '$DIR/old-image.yml' '$DIR/count.sql' '$DIR/counts' && rmdir -- '$DIR'"
)
```

`web` is restarted because its nginx looks up the app's address once, when it starts.

## If the move block broke off

This starts the app, horizon and the scheduler again, on the Postgres that is there. Leave `DIR`
empty if the block broke off before its line "recreating postgres"; after that line, set it, and
the saved pair is compared first. If Postgres is not healthy, go back instead. The block starts the
app if the table `migrations` holds at least one row, so not on an empty database.

**A route (b) that broke off is run again, never finished with this block**: until its restore is
done the database is empty, and the real data is in the folder it set aside.

If there is no Postgres container at all, a deploy stops with `STEPS 1-10 FAILED` at its migrate,
and rolling back does not bring the container back. This block makes one on the pinned image, on the
files as they are in the volume, with no dump. `RED postgres-pin-unknown` on DONE is the fallback
after a green battery: the check could not read the running image or the pin.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  DIR=   # empty, or the folder the move block printed, /var/backups/orbit-postgres-...
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy or another block holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ -z "$DIR" ] || { [ -s "$DIR/counts" ] && [ -s "$DIR/count.sql" ]; } || { echo "STOP: $DIR holds no saved pair; nothing was touched"; exit 1; }
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists; nothing was touched"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one; nothing was touched"; exit 1; }
  PINREF="$(sed -n 's/^ *image: \(postgres:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}\)$/\1/p' docker-compose.yml | sort -u)"
  [[ "$PINREF" =~ ^postgres:18\.[0-9.]+-alpine@sha256:[0-9a-f]{64}$ ]] || { echo "STOP: docker-compose.yml does not name one postgres pin within version 18, but '$PINREF'; nothing was touched"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --wait --wait-timeout 180 --no-deps --no-recreate postgres || { echo "STOP: postgres is not healthy; app, horizon and scheduler were left as they are"; exit 1; }
  if [ -n "$DIR" ]; then
    NOW="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -F " " -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <"$DIR/count.sql")"
    [ "$NOW" = "$(cat "$DIR/counts")" ] || { echo "STOP: the database holds '$NOW' (tables, rows), the saved pair is '$(cat "$DIR/counts")'; app, horizon and scheduler were left as they are; go back with DIR=$DIR"; exit 1; }
    echo "the database holds the saved pair: $NOW (tables, rows)"
  else
    echo "DIR is empty: the database was not compared with a saved pair"
  fi
  MIGRATED="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "select count(*) from migrations"' </dev/null)"
  [[ "$MIGRATED" =~ ^[1-9][0-9]*$ ]] || { echo "STOP: the table migrations holds no row, or cannot be read ('$MIGRATED'), so this is not Orbit's data; app, horizon and scheduler were left as they are; run a route (b) that broke off again, or put its set-aside folder back with the last block on this page"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler && docker compose -p orbit -f docker-compose.yml restart web || { echo "STOP: app, horizon, scheduler or web did not start; postgres runs; see docker compose ps"; exit 1; }
  echo "app, horizon, scheduler and web were started again"
)
```

## Two ways back

| route | what it does | what it loses |
|---|---|---|
| (a) | the old image on the same files | nothing, if it works: probably fine within version 18, **not tried** |
| (b) | the old image on an empty directory, filled from the dump | **everything written since the dump**: prices, watches, rules, settings, sign-ins |

Take (a) first when the files are sound and only the new release misbehaves; (b) is the certain
one. **The price history cannot be rebuilt**: what (b) loses of it is gone, except in the
directory it sets aside. After either route deploys leave this Postgres alone, DONE says
`postgres-not-on-its-pin`, and the move block takes it forward again with a new dump. Run them
before a rollback to a commit without this page, not after.

### (a) The old image on the same files

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  DIR=   # the folder the move block printed, /var/backups/orbit-postgres-...
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ -n "$DIR" ] && [ -s "$DIR/old-image.yml" ] || { echo "STOP: set DIR to the folder the move block printed"; exit 1; }
  OLD="$(sed -n 's/^ *image: \(postgres@sha256:[0-9a-f]\{64\}\)$/\1/p' "$DIR/old-image.yml")"
  [ -n "$OLD" ] || { echo "STOP: cannot read the old image from $DIR/old-image.yml"; exit 1; }
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one"; exit 1; }
  docker image inspect "$OLD" >/dev/null 2>&1 || docker pull -q "$OLD" >/dev/null || { echo "STOP: cannot pull $OLD"; exit 1; }
  docker compose -p orbit -f docker-compose.yml stop app horizon scheduler || { echo "STOP: could not stop app, horizon and scheduler; postgres was not touched; see docker compose ps, then run this block again"; exit 1; }
  docker compose -p orbit -f docker-compose.yml -f "$DIR/old-image.yml" up -d --no-deps -t 120 --wait --wait-timeout 180 postgres || { echo "STOP: postgres did not come back healthy on $OLD; app, horizon and scheduler stand still; take route (b)"; exit 1; }
  NOW="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q postgres)")"
  [ -n "$NOW" ] && [ "$NOW" = "$(docker image inspect -f '{{.Id}}' "$OLD")" ] || { echo "STOP: postgres runs image '$NOW', not $OLD; app, horizon and scheduler stand still"; exit 1; }
  VERSION="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT version()"' </dev/null)"
  [ -n "$VERSION" ] || { echo "STOP: postgres on $OLD does not answer a query; app, horizon and scheduler stand still; take route (b)"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler && docker compose -p orbit -f docker-compose.yml restart web || { echo "STOP: postgres is back on $OLD, but app, horizon, scheduler or web did not start; see docker compose ps"; exit 1; }
  echo "postgres is back on $OLD with the same files; $VERSION"
)
```

### (b) The old image, filled from the dump

It moves the data directory `18/docker` aside inside the volume, as `set-aside-<time>/data`, and
deletes nothing. That name does not end in `/docker` because the image may refuse to set up a new
database when it finds an old one under such a path; that is not proven. Each run sets aside what it
finds. So after a second run: **if the site ran since the run before, the newest data is in the
newest folder; if it did not, it is in the folder the first of those runs made.** If the site ran on
the restored dump in between, each of the two can hold data the other lacks. Delete each, by name,
once the site is verified and nothing in it is needed.

The block waits until Postgres answers on `127.0.0.1`: during first-time setup it answers on its
socket alone, so `--wait` may report healthy too early.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  set -o pipefail
  DIR=   # the folder the move block printed, /var/backups/orbit-postgres-...
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ -n "$DIR" ] && [ -s "$DIR/orbit.dump" ] && [ -s "$DIR/old-image.yml" ] && [ -s "$DIR/count.sql" ] && [ -s "$DIR/counts" ] || { echo "STOP: set DIR to the folder the move block printed"; exit 1; }
  OLD="$(sed -n 's/^ *image: \(postgres@sha256:[0-9a-f]\{64\}\)$/\1/p' "$DIR/old-image.yml")"
  SAVED="$(cat "$DIR/counts")"
  [ -n "$OLD" ] && [ -n "$SAVED" ] || { echo "STOP: cannot read the old image or the saved pair from $DIR"; exit 1; }
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one"; exit 1; }
  docker image inspect "$OLD" >/dev/null 2>&1 || docker pull -q "$OLD" >/dev/null || { echo "STOP: cannot pull $OLD"; exit 1; }
  DUMPED="$(docker run --rm -i --entrypoint sh --network none "$OLD" -c 'pg_restore -f -' <"$DIR/orbit.dump" | awk 'd && $0 == "\\." {d=0; next} d {n++; next} /^COPY .* FROM stdin;$/ {d=1; t++} END {print t+0, n+0}')" || DUMPED="unreadable"
  [ "$DUMPED" = "$SAVED" ] || { echo "STOP: the dump holds '$DUMPED' (tables, rows), the saved pair is '$SAVED'; nothing was touched"; exit 1; }
  VOLUME="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql"}}{{.Name}}{{end}}{{end}}' "$(docker compose -p orbit -f docker-compose.yml ps -aq postgres)")"
  [ -n "$VOLUME" ] || { echo "STOP: cannot read postgres's volume; nothing was touched"; exit 1; }
  EARLIER="$(docker run --rm -i --entrypoint sh --network none --user 0:0 -v "$VOLUME":/var/lib/postgresql:ro "$OLD" -euc 'for data in /var/lib/postgresql/set-aside-*/data; do [ ! -d "$data" ] || printf "%s " "${data%/data}"; done' </dev/null)" || { echo "STOP: cannot read which folders the volume $VOLUME already holds; nothing was touched"; exit 1; }
  docker compose -p orbit -f docker-compose.yml stop -t 120 app horizon scheduler postgres || { echo "STOP: could not stop app, horizon, scheduler and postgres; no file was moved; see docker compose ps, then run this block again"; exit 1; }
  ASIDE="$(docker run --rm -i --entrypoint sh --network none --user 0:0 -v "$VOLUME":/var/lib/postgresql "$OLD" -euc 'aside="/var/lib/postgresql/set-aside-$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -m 700 "${aside:?}"; [ ! -e /var/lib/postgresql/18/docker ] || mv /var/lib/postgresql/18/docker "${aside:?}/data"; echo "${aside:?}"' </dev/null)" || { echo "STOP: the data directory was not set aside; app, horizon, scheduler and postgres stand still; run this block again"; exit 1; }
  KEPT="the newer data is in $ASIDE; the last block on this page puts it back"
  [ -z "$EARLIER" ] || KEPT="$ASIDE holds what this run found, if anything; earlier folders with data: $EARLIER; if the site ran since the last run of this block, the newest data is in $ASIDE, if it did not, in the folder the first of those runs made; the last block on this page puts one back"
  echo "in the volume $VOLUME: $KEPT; starting $OLD on an empty directory"
  docker compose -p orbit -f docker-compose.yml -f "$DIR/old-image.yml" up -d --no-deps -t 120 --wait --wait-timeout 180 postgres || { echo "STOP: $OLD did not come up healthy on an empty directory; app, horizon and scheduler stand still; $KEPT"; exit 1; }
  for _ in $(seq 1 60); do docker compose -p orbit -f docker-compose.yml exec -T postgres pg_isready -q -h 127.0.0.1 </dev/null && break; sleep 2; done
  docker compose -p orbit -f docker-compose.yml exec -T postgres pg_isready -q -h 127.0.0.1 </dev/null || { echo "STOP: postgres does not answer on 127.0.0.1; app, horizon and scheduler stand still; $KEPT"; exit 1; }
  NOW="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q postgres)")"
  [ -n "$NOW" ] && [ "$NOW" = "$(docker image inspect -f '{{.Id}}' "$OLD")" ] || { echo "STOP: postgres runs image '$NOW', not $OLD; nothing was restored; app, horizon and scheduler stand still; $KEPT"; exit 1; }
  docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'pg_restore --single-transaction --exit-on-error -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <"$DIR/orbit.dump" || { echo "STOP: the restore failed and was rolled back, so the database is empty; app, horizon and scheduler stand still; $KEPT"; exit 1; }
  BACK="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -F " " -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <"$DIR/count.sql")"
  [ "$BACK" = "$SAVED" ] || { echo "STOP: the restored database holds '$BACK' (tables, rows), the saved pair is '$SAVED'; app, horizon and scheduler stand still; $KEPT"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler && docker compose -p orbit -f docker-compose.yml restart web || { echo "STOP: postgres is back on $OLD with the dump, but app, horizon, scheduler or web did not start; see docker compose ps; $KEPT"; exit 1; }
  echo "postgres is back on $OLD with the dump of $DIR: $BACK (tables, rows); $KEPT"
)
```

### Putting a set-aside folder back

For when route (b) stopped after it set the data aside, or that data is wanted after all. The block
sets the current `18/docker` aside under a new name, moves the folder's `data` back in its place and
starts Postgres on it. It deletes nothing: what was written since route (b) stays in the new folder.

`FROM` is the folder route (b) printed. `IMAGE` says which Postgres starts on it, and that must not
be older than the one that last ran on it:

- `pin`: the data comes from after the move, and route (a) was not taken since. The pin in
  `docker-compose.yml` must still be the one that move went to, or a newer one within version 18.
- `old`: route (a) was taken after the last move, so the old image wrote it last. Set `DIR` to the
  folder route (a) used.

If you do not know which, stop and find out first: `old` on files the pin wrote is route (a), which
is not tried, and here it would run with no fresh dump.

If this block breaks off, run it again with the same three values: it sees whether the data was
already moved back, and then goes on to the start. Do not use "If the move block broke off" here:
that one can start the image of route (b) on newer files.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  FROM=    # the folder route (b) printed, /var/lib/postgresql/set-aside-...
  IMAGE=   # pin or old, as above
  DIR=     # for IMAGE=old: the folder route (a) used, /var/backups/orbit-postgres-...
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [[ "$FROM" =~ ^/var/lib/postgresql/set-aside-[0-9]{8}T[0-9]{6}Z$ ]] || { echo "STOP: set FROM to the folder route (b) printed, /var/lib/postgresql/set-aside-<time>; nothing was touched"; exit 1; }
  [ "$IMAGE" = pin ] || [ "$IMAGE" = old ] || { echo "STOP: set IMAGE to pin or old; nothing was touched"; exit 1; }
  [ "$IMAGE" = pin ] || { [ -n "$DIR" ] && [ -s "$DIR/old-image.yml" ]; } || { echo "STOP: with IMAGE=old, set DIR to the folder route (a) used; nothing was touched"; exit 1; }
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists; nothing was touched"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one; nothing was touched"; exit 1; }
  if [ "$IMAGE" = pin ]; then
    STARTS="$(sed -n 's/^ *image: \(postgres:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}\)$/\1/p' docker-compose.yml | sort -u)"
    [[ "$STARTS" =~ ^postgres:18\.[0-9.]+-alpine@sha256:[0-9a-f]{64}$ ]] || { echo "STOP: docker-compose.yml does not name one postgres pin within version 18, but '$STARTS'; nothing was touched"; exit 1; }
  else
    STARTS="$(sed -n 's/^ *image: \(postgres@sha256:[0-9a-f]\{64\}\)$/\1/p' "$DIR/old-image.yml")"
    [[ "$STARTS" =~ ^postgres@sha256:[0-9a-f]{64}$ ]] || { echo "STOP: cannot read the old image from $DIR/old-image.yml; nothing was touched"; exit 1; }
  fi
  docker image inspect "$STARTS" >/dev/null 2>&1 || docker pull -q "$STARTS" >/dev/null || { echo "STOP: cannot pull $STARTS; nothing was touched"; exit 1; }
  VOLUME="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql"}}{{.Name}}{{end}}{{end}}' "$(docker compose -p orbit -f docker-compose.yml ps -aq postgres)")"
  [ -n "$VOLUME" ] || { echo "STOP: cannot read postgres's volume; nothing was touched"; exit 1; }
  # The move below notes the directory's inode, so a second run knows its own data in 18/docker.
  STATE="$(docker run --rm -i --entrypoint sh --network none --user 0:0 -v "$VOLUME":/var/lib/postgresql:ro "$STARTS" -euc 'here=/var/lib/postgresql/18/docker; if [ -e "${1:?}/data" ]; then [ "$(cat "$1/data/PG_VERSION")" = 18 ]; echo aside; elif [ -s "$1/inode" ] && [ "$(cat "$1/inode")" = "$(stat -c %i "$here")" ]; then [ "$(cat "$here/PG_VERSION")" = 18 ]; echo back; fi' sh "$FROM" </dev/null)" || STATE=unreadable
  [ "$STATE" = aside ] || [ "$STATE" = back ] || { echo "STOP: $FROM/data is not a version 18 data directory in the volume $VOLUME, and no earlier run moved it back; nothing was touched"; exit 1; }
  docker compose -p orbit -f docker-compose.yml stop -t 120 app horizon scheduler postgres || { echo "STOP: could not stop app, horizon, scheduler and postgres; no file was moved; see docker compose ps, then run this block again"; exit 1; }
  AGAIN="run this block again with the same values"
  if [ "$STATE" = aside ]; then
    ASIDE="$(docker run --rm -i --entrypoint sh --network none --user 0:0 -v "$VOLUME":/var/lib/postgresql "$STARTS" -euc 'aside="/var/lib/postgresql/set-aside-$(date -u +%Y%m%dT%H%M%SZ)"; stat -c %i "${1:?}/data" >"${1:?}/inode"; mkdir -m 700 "${aside:?}"; [ ! -e /var/lib/postgresql/18/docker ] || mv /var/lib/postgresql/18/docker "${aside:?}/data"; [ ! -e /var/lib/postgresql/18/docker ]; mv "${1:?}/data" /var/lib/postgresql/18/docker; echo "${aside:?}"' sh "$FROM" </dev/null)" || { echo "STOP: putting $FROM/data back did not finish; app, horizon, scheduler and postgres stand still; nothing was deleted; $AGAIN"; exit 1; }
  else
    ASIDE="a set-aside folder an earlier run of this block made"
  fi
  echo "$FROM/data is back as 18/docker; what stood there, if anything, is in $ASIDE; starting $STARTS"
  if [ "$IMAGE" = pin ]; then
    docker compose -p orbit -f docker-compose.yml up -d --no-deps -t 120 --wait --wait-timeout 180 postgres
  else
    docker compose -p orbit -f docker-compose.yml -f "$DIR/old-image.yml" up -d --no-deps -t 120 --wait --wait-timeout 180 postgres
  fi || { echo "STOP: postgres did not come up healthy on $STARTS; app, horizon and scheduler stand still; the data of $FROM is now 18/docker, what stood there is in $ASIDE; see docker compose logs postgres, then $AGAIN"; exit 1; }
  NOW="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q postgres)")"
  [ -n "$NOW" ] && [ "$NOW" = "$(docker image inspect -f '{{.Id}}' "$STARTS")" ] || { echo "STOP: postgres runs image '$NOW', not $STARTS; app, horizon and scheduler stand still; what stood in 18/docker is in $ASIDE; $AGAIN"; exit 1; }
  MIGRATED="$(docker compose -p orbit -f docker-compose.yml exec -T postgres sh -c 'psql -X -qAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "select count(*) from migrations"' </dev/null)"
  [[ "$MIGRATED" =~ ^[1-9][0-9]*$ ]] || { echo "STOP: the table migrations holds no row, or cannot be read ('$MIGRATED'), so $FROM did not hold Orbit's data; app, horizon and scheduler stand still; what stood in 18/docker is in $ASIDE"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate app horizon scheduler && docker compose -p orbit -f docker-compose.yml restart web || { echo "STOP: postgres runs on the data of $FROM, but app, horizon, scheduler or web did not start; see docker compose ps; what stood in 18/docker is in $ASIDE"; exit 1; }
  echo "postgres runs $STARTS on the data of $FROM, $MIGRATED migrations; what stood in 18/docker is in $ASIDE"
)
```
