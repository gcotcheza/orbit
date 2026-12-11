# Orbit — how it is built

A Laravel back end and a Vue 3 single-page front end, served together. This
file describes the app as it is. What it does for the user is in
[functional.md](functional.md); the contract between back end and screens is
[API.md](API.md); the numbered domain rules with their config keys are
[BUSINESS-LOGIC.md](BUSINESS-LOGIC.md); why-decisions are in
[DECISIONS.md](DECISIONS.md); day-to-day commands are in
[DEVELOPMENT.md](DEVELOPMENT.md).

## Architecture

```mermaid
flowchart LR
    B["Visitor's browser"] -->|"HTTPS pages and API calls"| H["Host nginx"]
    H -->|"proxied requests"| W["Web container (nginx)"]
    W -->|"static files, or PHP requests"| R["PHP runtime (app container)"]
    R -->|"queries and writes"| D[("Postgres")]
    R -->|"cache, sessions, queued jobs"| X[("Redis")]
    Q["Queue worker (Horizon)"] -->|"takes jobs"| X
    Q -->|"fares, stats, alerts"| D
    S["Scheduler"] -->|"morning commands queue jobs"| X
    Q -->|"fare requests"| F["Travelpayouts (flight data)"]
    R -->|"live fare check"| G["Google Flights"]
    R -->|"rule text to read"| N["Anthropic API"]
    Q -->|"alert mail"| M["Mail service"]
```

The PHP code is split in three layers that only point inward.

- `app/Domain` is pure PHP with no framework import: the deal scorer, the
  alert policy, quiet hours, the discovery policy, great-circle distance and the
  rule vocabulary. It can be tested without booting anything.
- `app/Application` holds the use cases (route snapshots and freshness, live
  checks, alert evaluation and the digest, rule matching) and `Ports/`, the
  interfaces the use cases need: price, statistics and return-trip providers,
  the origin sweep, the rule-text parser, the live fare check and the deal
  notifier.
- `app/Infrastructure` implements a port and imports inward, never the
  reverse: the Travelpayouts and fake providers, the self-computed statistics,
  the Anthropic and regex rule readers, the Google Flights check and the mail
  notifier.

The rest is Laravel's own: `app/Http` (controllers, form requests, resources),
`app/Models` (Eloquent, used directly for plain CRUD), `app/Jobs`,
`app/Console/Commands`, `app/Notifications`. The boundary is checked by
Deptrac in the gate.

The front end is under `resources/js`: `Views` (one per screen), `Components`
grouped by screen, `stores` (Pinia), `router`, `lib` (HTTP, formatting, geo,
focus, PWA helpers) and the service worker. `design/README.md` is the authority
on tokens, copy and motion. The globe home is kept mounted while you move
between screens.

Providers are chosen by config: with the defaults every provider is a fake that
produces believable fares without any key, so the app runs end to end offline.

## Data model

Postgres holds the data, created by the migrations in `database/migrations`.
`php artisan migrate:status` lists them, and the models under `app/Models`
name their columns. In groups:

- **Account:** the single user and its settings (alert toggles, sensitivity,
  quiet hours).
- **Places:** airports (the full IATA list), the curated destinations shown
  first, and routes (one row per ordered airport pair).
- **Watching:** watchlist items (a user's active or paused link to a route, in
  their order) and deal rules.
- **Prices:** one-way price history and calendar fares per route, plus route
  statistics; return-trip fares, history and statistics for round trips.
- **Findings:** discoveries and their baselines, live price checks, and alerts
  (the ledger of what was sent, which also drives the cooldown).
- **Framework:** cache, jobs and sessions tables.

Money is stored as euro cents. A route is a fact about the world and a
watchlist item is one account's relationship to it, so unwatching deletes only
the item and keeps the price history (rule 1).

## Routes and API

Everything is in `routes/web.php`, not a separate API file, so the session and
CSRF protection apply to the JSON endpoints too (`routes/pwa.php` serves the
manifest and service worker). The groups are:

- auth: login, logout and password change, with their own rate limits;
- the read API: watchlist, route detail and calendar, rules, destinations,
  airports, alerts and discoveries;
- the write API: route lookup and live price check, watchlist add, pause and
  remove, settings, and rule parse, create, update and delete;
- a catch-all that serves the SPA shell for any other path.

Everything except login is behind authentication. `php artisan route:list`
prints the full list; [API.md](API.md) gives each response shape.

Rate limits are named limiters defined in the app service provider: login,
password change, rule parsing, airport search, route lookup and live check.
Their numbers are in that file.

## Integrations

- **Travelpayouts** supplies one-way and return fares. It is called with
  timeouts, a retry and an hourly request budget (`orbit.travelpayouts`).
- **Google Flights** confirms a single fare on demand (the live check), behind
  its own small budget.
- **Anthropic API** reads a deal rule from free text. If it is not configured
  or fails, a regex reader does the job.
- **Mail** carries alerts and the weekly digest. Push has a stored setting but no
  delivery adapter yet (API.md).

Each integration sits behind a port, and each has a fake for tests and for
running with no keys.

## Background jobs

A queue worker (Horizon, on Redis) runs jobs; a scheduler container runs the
schedule. The scheduled commands fan out jobs and never query routes
themselves. In groups: polling fares (daily near window, weekly far window),
polling return fares, refreshing route statistics and return statistics,
sweeping prices for rules, discovering deals, evaluating alerts, sending the
weekly digest, and pruning old front-end builds. The order matters: polls run
before the sweep, the sweep before alerts, alerts before the mail window.
`php artisan schedule:list` prints each command and its time, and the job
classes are in `app/Jobs`. Times use the app's timezone setting.

Adding a route to the watchlist queues a first poll and statistics refresh.
Looking up a route runs the same two steps in the request instead.

## Configuration

Settings come from the environment through `config/`. Orbit's own keys are in
`config/orbit.php`, in these groups: `seed` (the first user), `timezone`,
`providers` (price, stats, returns and sweep, each chosen by name),
`travelpayouts` (base URL, token, marker, timeouts, retries, hourly limit),
`selfstats`, `origins`, `score` (weights, tiers, trend), `alerts`
(minimum tracking days, cooldown, further-drop percent, mail size, digest
period, sensitivities), `poll`, `returns`, `lookup`, `discovery`, `live_check`, `serpapi`, `history`, `calendar`,
`booking`, `nlp` (parser choice and API key name), `rules` and `pwa`. Other
files are the framework's: database, cache, queue, session, mail and Horizon.
Environment names are in `.env.example`. Values are never committed; real ones live in the
server's environment file.

The web container serves a Content-Security-Policy that allows only the app's
own origin for scripts, so any inline script is blocked.

## Browser tests

Unit and feature tests cannot see a screen, so a browser gate drives the real
app in Playwright against a throwaway stack with seeded data, never against
live data. Its runbook is [E2E.md](E2E.md).

The gate (`scripts/e2e.sh`) runs only on a tree owned by uid 115, the app's
own user, and it checks this first: `e2e_refuse_foreign_owner` compares the
tree's owner with the uid the gate makes its files as, and stops with a message
naming both when they differ, before docker is asked anything. The script must
be started as root, and the test runner writes its results into the tree as
that same uid, so nothing it leaves in the tree is root's. It builds its own image tags, never
the ones production boots.

## Quality gate

`scripts/check.sh` runs secrets scan, style, dependency audits, layer check,
static analysis (no baseline), front-end lint, front-end unit tests and the PHP
suite, inside the containers. The deploy runs no gate of its own; it refuses a
head without green rows from both gates.
