# Deploy Orbit

`/var/www/orbit` · https://flights.ghiecode.io · compose project `orbit` · user `orbit` (115:119) · nginx on 127.0.0.1:3085 only

**Merging to `main` deploys by itself** (deploy-on-merge); this page is the deploy by hand.

## Before you run it

1. Ghie merged the pull request.
2. The ledger holds every green row `GATED` owes the commit `RESOLVED` names.
3. Run as root.

## The one command

```bash
fleet-deploy orbit <PR#>
```

**`scripts/deploy.sh` run any other way refuses**; never work around it. Orbit does not use `--gated-by-hand`. A docs-only merge is the same command.

## If it says NOT GATED

It prints this recipe, shas filled in. **Gate in a worktree of the root-owned clone, never in `/var/www/orbit`.**

```bash
git -C /srv/sessions/orbit/repo worktree add /srv/worker-scratch/orbit-gate-pr<N>/repo <the sha NOT GATED printed>
cd /srv/worker-scratch/orbit-gate-pr<N>/repo
export COMPOSE_PROJECT_NAME=orbit-gate-pr<N>
heavy-work orbit-gate-pr<N> -- bash scripts/check.sh overlay
heavy-work orbit-e2e-pr<N> -- bash scripts/e2e.sh
```

Gate only that sha, then re-run `fleet-deploy orbit <PR#>`. `docs/DEVELOPMENT.md` lists the paths `scripts/e2e.sh` needs.

## What it prints

Full log: `/root/personal-vps-deploys/orbit/<utc>-pr<N>.log`.

| line | means |
|---|---|
| `LOCK … held` | `another deploy holds …` refuses |
| `RESOLVED #N head … merge … trees identical` | the head is gated |
| `RESOLVED #N merge … is origin/main and its tree is not head …'s` | the merge is gated |
| `CLASSIFIED code` / `LANDED docs-only …` | a landing ends the run |
| `GATED … ci and e2e both green` | owed if no `.fleet/test-scope`, or a path outside its `docs`/`non-ui` lines; if not green, `NOT GATED` (recipe above) and it stops |
| `PRE-FLIGHT load … available …` | never refuses |
| `STEP 0 baseline recorded` | bundle hash, start times |
| `STEP 1 rollback target <sha>` | the sha to go back to |
| `STEPS 1-10 ok in one heavy-work job` | steps that ran |
| `HEALTH … healthy …` | `HEALTH TIMEOUT`: landed, battery **not** run, not a rollback |
| `VERIFY --backend-only` / `VERIFY full` | bundle not rebuilt / rebuilt and served |
| `HOST VHOST NEEDED, NOT RUN …` | by hand: `docs/GO-LIVE.md`, "The vhost, later". From deploy-on-merge: `RED: HOST VHOST NEEDED <sha>`, nothing moved; deploy by hand |
| `DONE #N live <full merge sha> was … gated … root-owned 0 verify …` | finished; `root-owned` must read `0` |
| `DONE … <db>-not-on-its-pin` / `RED <db>-pin-unknown` | no failure, move it by hand: [postgres](postgres-step.md), [redis](redis-step.md) / unreadable: see its page. A missing one fails earlier (Postgres at `migrate`, Redis by `VERIFY`); no rollback brings it back, its page does |
| `PAPERWORK PR #N deployed …` | backlog, handoff, fleet-docs page |
| `REFUSED: git did not answer in Ns: …` / `STOP: git did not answer in Ns while the classifier read …` | nothing moved; find why git hangs first |
| `STEP 1 FAILED: git did not answer in Ns …` / `NOT LANDED: git did not answer …` | read `git status` as `orbit`; roll back to the `STEP 1` sha |
| `head unknown (…)` | landed; read the head as `orbit`; `DONE` says `RED head unknown` |
| `HOST VHOST UNKNOWN: …` | `DONE` carries `vhost-unknown`; run the `git diff` it prints, then the `HOST VHOST NEEDED` steps if it lists a file |
| `REFUSED: …` | before `STEPS 1-10` nothing moved; inside the job, a `FAILED`. `FAILED rc=…`: read the log, never re-run a step (at `VERIFY`: below) |

**After a `FAILED` at `VERIFY`** the live-tripwire fires. Check in order:

1. The only `orbit` live-tripwire line is `HEAD is <sha>, and no deploy log … names it`; any other line: stop.
2. `git-as orbit -C /var/www/orbit rev-parse HEAD origin/main` prints one sha twice.
3. Re-run the battery: the first block, then, only if it printed nothing, the second. Green → accept once: `vps-health-check.sh --accept-tripwire orbit`; red → roll back.

```bash
(
  set -u
  umask 077
  case $(stat -c '%u %A' /var/lib/fleet/deploy-src) in 0\ d????-??-?) ;; *) echo 'REFUSED: /var/lib/fleet/deploy-src is not writable by root alone'; exit 1 ;; esac
  [ ! -e /var/lib/fleet/deploy-src/orbit-verify.sh ] && [ ! -L /var/lib/fleet/deploy-src/orbit-verify.sh ] || { echo 'REFUSED: orbit-verify.sh is already there; read it, remove it, start again'; exit 1; }
  set -C
  git --git-dir=/var/lib/fleet/deploy-src/orbit.git show main:scripts/verify.sh >/var/lib/fleet/deploy-src/orbit-verify.sh || { rm -f -- /var/lib/fleet/deploy-src/orbit-verify.sh; echo 'REFUSED: the mirror read failed'; exit 1; }
)
```

```bash
(
  set -u
  trap 'rm -f -- /var/lib/fleet/deploy-src/orbit-verify.sh' EXIT
  [ "$(stat -c '%u %a' /var/lib/fleet/deploy-src/orbit-verify.sh)" = '0 600' ] || { echo 'REFUSED: orbit-verify.sh is not root 600'; exit 1; }
  bash -- /var/lib/fleet/deploy-src/orbit-verify.sh
)
```

**⚠ The containers boot the code once**: a deploy stopped before the restarts serves the old app.

## What stays human

Which PR; a phone look for UI changes; the vhost notice; the paperwork; log surprises.

## Authenticated writes — not part of the battery

**⚠ EVERYTHING IN THIS SECTION CHANGES PRODUCTION DATA.** Prefer the `scripts/e2e.sh` sandbox. A
write lifts the CSRF token **again, from the login response**.

```bash
(
H='Host: flights.ghiecode.io'
B='http://127.0.0.1:3085'
HDR=$(mktemp) || exit 1; OUT=$(mktemp) || { rm -f "${HDR:?}"; exit 1; }
curl -s -D "$HDR" -o /dev/null -w '%{http_code}\n' --connect-timeout 5 --max-time 15 -H "$H" "$B/sanctum/csrf-cookie"
COOKIE=$(awk 'tolower($1)=="set-cookie:"{split($2,a,";"); printf "%s%s", (n++?"; ":""), a[1]}' "$HDR")
XSRF=$(printf '%s' "$COOKIE" | sed -n 's/.*XSRF-TOKEN=\([^;]*\).*/\1/p' | python3 -c 'import sys,urllib.parse;print(urllib.parse.unquote(sys.stdin.read().strip()))')
EMAIL=$(docker compose -f /var/www/orbit/docker-compose.yml exec -T app sh -c 'sed -n "s/^SEED_USER_EMAIL=//p" .env | head -1' | tr -d '\r')
LOGIN=$(docker compose -f /var/www/orbit/docker-compose.yml exec -T app sh -c 'sed -n "s/^SEED_USER_PASSWORD=//p" .env | head -1' | tr -d '\r' | python3 -c 'import json,sys;print(json.dumps({"email":sys.argv[1],"password":sys.stdin.read().strip()}))' "$EMAIL" | curl -s -D "$OUT" -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 -H "$H" -H "Cookie: $COOKIE" -H "X-XSRF-TOKEN: $XSRF" -H 'Accept: application/json' -H 'Content-Type: application/json' --data-binary @- "$B/login")
printf '%s\n' "$LOGIN"
AUTHED=$(awk 'tolower($1)=="set-cookie:"{split($2,a,";"); printf "%s%s", (n++?"; ":""), a[1]}' "$OUT")
AUTH_XSRF=$(printf '%s' "$AUTHED" | sed -n 's/.*XSRF-TOKEN=\([^;]*\).*/\1/p' | python3 -c 'import sys,urllib.parse;print(urllib.parse.unquote(sys.stdin.read().strip()))')
rm -f "${HDR:?}" "${OUT:?}"
[ "$LOGIN" = 200 ] || { printf 'login answered %s, not 200: stopping\n' "$LOGIN"; exit 1; }
)
```

**Good:** `204`, then `200`.

**Pausing a route and restoring it**, one block. Never pause without the restore.

```bash
(
H='Host: flights.ghiecode.io'
B='http://127.0.0.1:3085'
HDR=$(mktemp) || exit 1; OUT=$(mktemp) || { rm -f "${HDR:?}"; exit 1; }
curl -s -D "$HDR" -o /dev/null -w '%{http_code}\n' --connect-timeout 5 --max-time 15 -H "$H" "$B/sanctum/csrf-cookie"
COOKIE=$(awk 'tolower($1)=="set-cookie:"{split($2,a,";"); printf "%s%s", (n++?"; ":""), a[1]}' "$HDR")
XSRF=$(printf '%s' "$COOKIE" | sed -n 's/.*XSRF-TOKEN=\([^;]*\).*/\1/p' | python3 -c 'import sys,urllib.parse;print(urllib.parse.unquote(sys.stdin.read().strip()))')
EMAIL=$(docker compose -f /var/www/orbit/docker-compose.yml exec -T app sh -c 'sed -n "s/^SEED_USER_EMAIL=//p" .env | head -1' | tr -d '\r')
LOGIN=$(docker compose -f /var/www/orbit/docker-compose.yml exec -T app sh -c 'sed -n "s/^SEED_USER_PASSWORD=//p" .env | head -1' | tr -d '\r' | python3 -c 'import json,sys;print(json.dumps({"email":sys.argv[1],"password":sys.stdin.read().strip()}))' "$EMAIL" | curl -s -D "$OUT" -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 -H "$H" -H "Cookie: $COOKIE" -H "X-XSRF-TOKEN: $XSRF" -H 'Accept: application/json' -H 'Content-Type: application/json' --data-binary @- "$B/login")
printf '%s\n' "$LOGIN"
AUTHED=$(awk 'tolower($1)=="set-cookie:"{split($2,a,";"); printf "%s%s", (n++?"; ":""), a[1]}' "$OUT")
AUTH_XSRF=$(printf '%s' "$AUTHED" | sed -n 's/.*XSRF-TOKEN=\([^;]*\).*/\1/p' | python3 -c 'import sys,urllib.parse;print(urllib.parse.unquote(sys.stdin.read().strip()))')
rm -f "${HDR:?}" "${OUT:?}"
[ "$LOGIN" = 200 ] || { printf 'login answered %s, not 200: stopping\n' "$LOGIN"; exit 1; }

# PAUSE
curl -s -o /dev/null -w '%{http_code}\n' --connect-timeout 5 --max-time 15 -X PATCH -H "$H" -H "Cookie: $AUTHED" -H "X-XSRF-TOKEN: $AUTH_XSRF" -H 'Accept: application/json' -H 'Content-Type: application/json' -d '{"active":false}' "$B/api/watchlist/AMS-LIS"

# RESTORE
curl -s -o /dev/null -w '%{http_code}\n' --connect-timeout 5 --max-time 15 -X PATCH -H "$H" -H "Cookie: $AUTHED" -H "X-XSRF-TOKEN: $AUTH_XSRF" -H 'Accept: application/json' -H 'Content-Type: application/json' -d '{"active":true}' "$B/api/watchlist/AMS-LIS"

curl -s --connect-timeout 5 --max-time 15 -H "$H" -H "Cookie: $AUTHED" -H 'Accept: application/json' "$B/api/watchlist" | python3 -c 'import sys,json;print([r["active"] for r in json.load(sys.stdin)["data"] if r["code"]=="AMS-LIS"])'
)
```

**Good:** `204`, `200`, `200`, `200`, `[True]`. Not `[True]`: still paused — put it back.

## Rollback

**⚠ NOTHING ON THIS BOX CAN PUSH**: roll back on disk and revert the merge for `main`.

**On disk:**

```bash
WAS=   # DONE's `was` sha
git-as orbit -C /var/www/orbit --no-optional-locks log --oneline -5
git-as orbit -C /var/www/orbit reset --hard "${WAS:?set WAS to the sha DONE printed as was}" && find /var/www/orbit -user root -not -path '/var/www/orbit/.claude/*' | wc -l
```

The count must print `0`. Record the rollback: the first block, then, only if it printed nothing, the second:

```bash
(
  set -u
  umask 077
  case $(stat -c '%u %A' /var/lib/fleet/deploy-src) in 0\ d????-??-?) ;; *) echo 'REFUSED: /var/lib/fleet/deploy-src is not writable by root alone'; exit 1 ;; esac
  [ ! -e /var/lib/fleet/deploy-src/orbit-rollback-summary.sh ] && [ ! -L /var/lib/fleet/deploy-src/orbit-rollback-summary.sh ] || { echo 'REFUSED: orbit-rollback-summary.sh is already there; read it, remove it, start again'; exit 1; }
  set -C
  git -C / --git-dir=/srv/engineering-standards/.git show refs/remotes/origin/main:scripts/lib/deploy/summary.sh >/var/lib/fleet/deploy-src/orbit-rollback-summary.sh || { rm -f -- /var/lib/fleet/deploy-src/orbit-rollback-summary.sh; echo 'REFUSED: the summary.sh read failed'; exit 1; }
)
```

```bash
(
  set -u
  trap 'rm -f -- /var/lib/fleet/deploy-src/orbit-rollback-summary.sh' EXIT
  [ "$(stat -c '%u %a' /var/lib/fleet/deploy-src/orbit-rollback-summary.sh)" = '0 600' ] || { echo 'REFUSED: orbit-rollback-summary.sh is not root 600'; exit 1; }
  SHA=$(git-as orbit -C /var/www/orbit rev-parse --verify HEAD) || exit
  export ROOT=/var/www/orbit SHA
  bash -c '. /var/lib/fleet/deploy-src/orbit-rollback-summary.sh && deploy_record_rollback "${SHA:?}" runbook'
)
```

It prints `ROLLBACK <sha> recorded` or `REFUSED: …`. Then, if `docker/` or `docker-compose.yml` moved, rebuild:

```bash
( cd /var/www/orbit || exit 1
export COMPOSE_ENV_FILES=/etc/fleet/app-env/orbit.env
docker compose -f docker-compose.yml build --pull=false app horizon scheduler web || exit 1
docker compose -f docker-compose.yml up -d --no-deps app horizon scheduler || exit 1
docker compose -f docker-compose.yml up -d --no-deps --force-recreate web
)
```

Then assets, `build:retain`, `view:clear`, the drain, the four restarts, the `verify.sh` blocks. Before reverting #191: the way back on both database pages.

**The revert PR, from a root-owned private clone, never this tree:**

```bash
git clone git@github.com:gcotcheza/orbit.git /srv/worker-scratch/orbit-revert
cd /srv/worker-scratch/orbit-revert
git switch -c revert/<sha>
git revert -m 1 --no-edit <sha>
git push -u origin revert/<sha>
gh pr create --draft --fill --base main --head revert/<sha>
```

**Migrations are not reverted**: check each is additive; a destructive one needs its own rollback.
