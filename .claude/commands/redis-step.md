# Moving Redis to a new pin

**Never run; not for production before one trial** on a throwaway Redis. That holds for the
four blocks on this page; the change that records the trial removes this line and the same
words above each block.

`scripts/deploy.sh` leaves Redis in the container it runs. A full deploy's DONE says
`redis-not-on-its-pin` while Redis runs another image than `docker-compose.yml` names. After a
merge that moves the redis `image:`, wait for DONE, then run the move block.
(decision: databases-move-by-hand)

**Never revert #191, the change that brought the `--no-deps` flags, before the way back by hand,
below, is done.** The revert takes the flags away, so its own deploy replaces Redis with no copy.
Even after the way back that deploy recreates the container, on the old version, because the
image is named differently. Reverting only a later pin keeps the flags and leaves Redis where it
runs.

## Before you start

- **Not between 03:00 and 09:30 Europe/Amsterdam.** The commands in `routes/console.php` start
  between 03:10 and 09:00, and the morning's polls wait in Redis as delayed jobs. A command due
  while the scheduler is stopped is missed.
- Merge nothing until you are done: a merge deploys by itself. Each block takes the deploy lock,
  so it stops if a deploy runs, and a deploy is refused while the block runs. Between two blocks
  nothing holds it.
- Run as root, inside tmux: a lost connection halfway leaves services stopped. Each block is its
  own shell (W8): save it to a file and run `bash <file>`.

**While Redis is down** the app stays up and people stay signed in, because sessions are in
Postgres. With `CACHE_STORE` and `QUEUE_CONNECTION` both redis, as `.env.example` has them:

- the six routes behind a `throttle:` limiter fail: signing in, changing the password, the
  airport search, looking up a route, the live price check and reading a rule's sentence;
- adding a watch, and adding or resuming a rule, answer with an error although the row is saved:
  the job that follows cannot be queued;
- the settings screen shows the search quota as unknown;
- no queued job and no scheduled command runs.

## The move

**8.10.2 is not proven to start on files 8.10.5 has rewritten** (redis #16110). So the block
stops Redis, copies its data to a folder of its own in `/var/backups`, and only then recreates
it. That copy is the way back. It holds `appendonlydir` and `dump.rdb`, not the `set-aside-<time>`
folders an earlier way back left in the volume. An `up` typed by hand without `--no-deps` and
`--no-recreate` can recreate Redis with no copy.

Redis must be running. The block stops if Redis already runs the pin as uid 2999, and says
"redis moved" once it does. Its own `up … redis` line carries no `--no-deps`, on purpose:
`redis-data-owner` hands the files to uid 2999 first. The comparison with `HEAD` catches a
mistake, not an attacker.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one"; exit 1; }
  PINREF="$(sed -n 's/^ *image: \(redis:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}\)$/\1/p' docker-compose.yml | sort -u)"
  [ "$(printf '%s\n' "$PINREF" | grep -c .)" = 1 ] || { echo "STOP: docker-compose.yml does not name one redis pin"; exit 1; }
  docker image inspect "$PINREF" >/dev/null 2>&1 || docker pull -q "$PINREF" >/dev/null || { echo "STOP: cannot pull $PINREF"; exit 1; }
  WANT="$(docker image inspect -f '{{.Id}}' "$PINREF")"
  HAVE="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q redis)")"
  OLD="$(docker image inspect -f '{{index .RepoDigests 0}}' "$HAVE")"
  VOLUME="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$(docker compose -p orbit -f docker-compose.yml ps -q redis)")"
  RUNS_AS="$(docker compose -p orbit -f docker-compose.yml exec -T redis stat -c %u /proc/1 </dev/null | tr -d '[:space:]')"
  [ -n "$WANT" ] && [ -n "$HAVE" ] && [ -n "$RUNS_AS" ] && [ -n "$VOLUME" ] && [[ "$OLD" =~ ^redis@sha256:[0-9a-f]{64}$ ]] || { echo "STOP: cannot read the pinned image '$WANT', the running image '$HAVE' ('$OLD'), its uid '$RUNS_AS' or its volume '$VOLUME'; is redis running?"; exit 1; }
  [ "$HAVE $RUNS_AS" != "$WANT 2999" ] || { echo "STOP: redis already runs $PINREF as uid 2999"; exit 1; }
  DIR="/var/backups/orbit-redis-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -m 700 "${DIR:?}" || { echo "STOP: cannot make $DIR"; exit 1; }
  printf 'services:\n  redis:\n    image: %s\n' "$OLD" >"${DIR:?}/old-image.yml" || { echo "STOP: cannot write $DIR/old-image.yml"; exit 1; }
  echo "old image: $OLD; for the way back: DIR=$DIR"
  docker compose -p orbit -f docker-compose.yml stop horizon scheduler redis || { docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate redis horizon scheduler; echo "STOP: could not stop horizon, scheduler and redis; the three were asked to start again, see docker compose ps"; exit 1; }
  { docker run --rm -i --entrypoint sh --network none --user 0:0 -v "$VOLUME":/data:ro "$OLD" -c 'cd /data || exit 1; set -- ./appendonlydir; [ ! -e ./dump.rdb ] || set -- "$@" ./dump.rdb; tar -cf - "$@"' </dev/null >"${DIR:?}/data.tar" && tar -tf "${DIR:?}/data.tar" ./appendonlydir/appendonly.aof.manifest >/dev/null; } || { docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate redis horizon scheduler; echo "STOP: the copy failed, what there is stands in $DIR; the old redis, horizon and scheduler were asked to start again, see docker compose ps"; exit 1; }
  echo "redis's data copied to $DIR; recreating redis"
  docker compose -p orbit -f docker-compose.yml up -d --wait --wait-timeout 120 redis
  RC=$?
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate horizon scheduler || { echo "STOP: horizon or scheduler did not start (redis: exit $RC); see docker compose ps; copy kept in $DIR"; exit 1; }
  [ "$RC" = 0 ] || { echo "STOP: redis did not come back healthy; horizon and scheduler were started; the way back is the last block with DIR=$DIR"; exit 1; }
  NOW="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q redis)")"
  RUNS_AS="$(docker compose -p orbit -f docker-compose.yml exec -T redis stat -c %u /proc/1 </dev/null | tr -d '[:space:]')"
  VERSION="$(docker compose -p orbit -f docker-compose.yml exec -T redis redis-server --version </dev/null | sed -n 's/.* v=\([0-9.]*\) .*/\1/p')"
  [ "$NOW" = "$WANT" ] && [ "$RUNS_AS" = 2999 ] && [[ "$PINREF" == "redis:$VERSION-alpine@"* ]] || { echo "STOP: redis runs image '$NOW' version '$VERSION' as uid '$RUNS_AS', expected $PINREF as 2999; horizon and scheduler run; copy kept in $DIR"; exit 1; }
  echo "redis moved from $OLD to $PINREF, version $VERSION, uid $RUNS_AS; way back: DIR=$DIR"
  echo "once the site is verified: rm -- '$DIR/data.tar' '$DIR/old-image.yml' && rmdir -- '$DIR'"
)
```

## If the move block broke off

Before its line "recreating redis", this starts the three again as they were. After that line it
starts horizon and the scheduler if Redis is healthy, and the move block run again must then stop
with "redis already runs"; if Redis is not healthy, use the way back.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy or another block holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists; redis, horizon and scheduler were left as they are"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one; redis, horizon and scheduler were left as they are"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --wait --wait-timeout 120 --no-deps --no-recreate redis || { echo "STOP: redis is not healthy; horizon and scheduler were left as they are"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate horizon scheduler || { echo "STOP: horizon or scheduler did not start; redis runs"; exit 1; }
  echo "redis, horizon and scheduler were started again"
)
```

## No Redis container at all

A deploy does not make one, and rolling back does not bring it back. The deploy fails where it
first needs Redis: as `STEPS 1-10 FAILED`, as a `HEALTH` line saying the battery was not run, or at
the latest as `VERIFY FAILED` with `redis is not (healthy)` in the log. `RED redis-pin-unknown` on
DONE is the fallback after a green battery: the check could not read the running image or the pin.

This block makes the container, on the pinned image, after `redis-data-owner` has handed the files
over. **It makes no copy, so there is no way back from it.** It refuses while a Redis container
exists, stopped or not: a stopped one is started by the block above.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy or another block holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists; nothing was touched"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one; nothing was touched"; exit 1; }
  FOUND="$(docker compose -p orbit -f docker-compose.yml ps -aq redis)" || { echo "STOP: cannot read which containers exist"; exit 1; }
  [ -z "$FOUND" ] || { echo "STOP: a redis container exists; this block would replace it with no copy"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --wait --wait-timeout 120 redis || { echo "STOP: redis did not come up healthy; horizon and scheduler were left as they are"; exit 1; }
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate horizon scheduler || { echo "STOP: horizon or scheduler did not start; redis runs"; exit 1; }
  echo "redis was made on the pinned image, uid $(docker compose -p orbit -f docker-compose.yml exec -T redis stat -c %u /proc/1 </dev/null); no copy was made"
)
```

## The way back

It puts the old image and the copied data back. **What was written to Redis since the copy is
lost**: jobs queued since, cached values, locks and the rate limiter's counts. Jobs that waited at
the copy and have run since run again, so a mail or a price check can repeat. The newer files are
set aside inside the volume as `set-aside-<time>`, one folder per run; delete each, by name, once
the site is verified.

Deploys then leave this Redis alone and DONE says `redis-not-on-its-pin`. The move block takes it
forward again. Run this before a rollback to a commit without this page, not after.

**Never run; not for production before one trial.**

```bash
( umask 077
  export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
  DIR=   # the folder the move block printed, /var/backups/orbit-redis-...
  exec 8>>/root/personal-vps-deploys/orbit.lock && flock -n 8 || { echo "STOP: a deploy holds the lock, or the lock cannot be opened; nothing was touched"; exit 1; }
  cd /var/www/orbit || exit 1
  [ -n "$DIR" ] && [ -s "$DIR/data.tar" ] && [ -s "$DIR/old-image.yml" ] || { echo "STOP: set DIR to the folder the move block printed"; exit 1; }
  OLD="$(sed -n 's/^ *image: \(redis@sha256:[0-9a-f]\{64\}\)$/\1/p' "$DIR/old-image.yml")"
  [ -n "$OLD" ] || { echo "STOP: cannot read the old image from $DIR/old-image.yml"; exit 1; }
  tar -tf "$DIR/data.tar" ./appendonlydir/appendonly.aof.manifest >/dev/null || { echo "STOP: $DIR/data.tar is not a whole copy"; exit 1; }
  [ ! -e docker-compose.override.yml ] && [ ! -e docker-compose.override.yaml ] || { echo "STOP: a compose override file exists"; exit 1; }
  git-as orbit -C /var/www/orbit -c core.useReplaceRefs=false diff --quiet HEAD -- docker-compose.yml || { echo "STOP: docker-compose.yml is not the committed one"; exit 1; }
  docker image inspect "$OLD" >/dev/null 2>&1 || docker pull -q "$OLD" >/dev/null || { echo "STOP: cannot pull $OLD"; exit 1; }
  VOLUME="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$(docker compose -p orbit -f docker-compose.yml ps -aq redis)")"
  [ -n "$VOLUME" ] || { echo "STOP: cannot read redis's volume"; exit 1; }
  docker compose -p orbit -f docker-compose.yml stop horizon scheduler redis || { echo "STOP: could not stop horizon, scheduler and redis; no file was moved; see docker compose ps, then run this block again"; exit 1; }
  docker run --rm -i --entrypoint sh --network none --user 0:0 -v "$VOLUME":/data "$OLD" -euc 'aside="/data/set-aside-$(date -u +%Y%m%dT%H%M%SZ)"; mkdir "${aside:?}"; for f in appendonlydir dump.rdb; do [ ! -e "/data/$f" ] || mv "/data/$f" "${aside:?}/"; done; tar -C /data -xpf -' <"$DIR/data.tar" || { echo "STOP: the copy was not put back; redis, horizon and scheduler stand still; run this block again"; exit 1; }
  docker compose -p orbit -f docker-compose.yml -f "$DIR/old-image.yml" up -d --wait --wait-timeout 120 redis
  RC=$?
  docker compose -p orbit -f docker-compose.yml up -d --no-deps --no-recreate horizon scheduler || { echo "STOP: horizon or scheduler did not start (redis: exit $RC); see docker compose ps"; exit 1; }
  [ "$RC" = 0 ] || { echo "STOP: redis did not come back healthy on $OLD; horizon and scheduler were started"; exit 1; }
  NOW="$(docker inspect -f '{{.Image}}' "$(docker compose -p orbit -f docker-compose.yml ps -q redis)")"
  [ -n "$NOW" ] && [ "$NOW" = "$(docker image inspect -f '{{.Id}}' "$OLD")" ] || { echo "STOP: redis runs image '$NOW', not $OLD"; exit 1; }
  echo "redis is back on $OLD with the data of $DIR, uid $(docker compose -p orbit -f docker-compose.yml exec -T redis stat -c %u /proc/1 </dev/null)"
)
```
