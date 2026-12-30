# Orbit — what it does

Orbit is a private flight-price tracker for one household. It watches the
fares on routes you care about, learns what a normal price looks like, and tells
you when a fare is unusually cheap. It is a phone-first web app (installable as
a PWA) with one account. There is no sign-up: the account is created by the
operator.

This file says what each feature does and what the user sees. The domain rules
behind it, with their config keys, are in [BUSINESS-LOGIC.md](BUSINESS-LOGIC.md).
Response shapes are in [API.md](API.md). Screens, copy and motion are specified
in `design/README.md`. Prices are kept in euro cents inside the app and shown in
euros.

## Signing in

**What it is for.** The only way in. One person, one account.

**How it works.**

1. Any screen redirects to the login screen when nobody is signed in, and
   remembers where you were going.
2. You enter an email and a password and submit.
3. On success you go back to that screen, or to the globe home.
4. Signing out is at the bottom of the Alerts screen.

**Rules.**

- A wrong email and a wrong password get the same answer, so the screen never
  says which one was wrong. The sentence is the server's standard
  authentication-failed text.
- Five attempts a minute per email and address, and twenty a minute from one
  connection whatever the email. Past either: "Too many attempts.
  Wait a minute, then try again."
- If the page sat open until its session expired: "This page went stale. Reload
  it and sign in again."
- If the server cannot be reached: "Could not reach Orbit. Check the connection
  and try again."
- Any other failure: "Something went wrong signing in."

**Limits.** No registration, no password reset by email, no email
verification, by design (rule 36 in BUSINESS-LOGIC.md). The password is
changed from the Alerts screen (see Settings).

## The globe home

**What it is for.** A first look: your watched routes drawn on a globe, with
each route's current fare and verdict.

**How it works.** The screen loads the watchlist and draws one arc per route.
Tapping one opens its route screen.

**Edge cases.** If the watchlist cannot be loaded the screen says "Your
watchlist could not be reached. It is probably a moment's connection."

## Searching and looking up a route

**What it is for.** Ask what a trip costs without committing to watch it. The
origin can be any airport Orbit knows, not only the home airports.

**How it works.**

1. Type an airport; suggestions come from the airport search.
2. Pick the other airport.
3. Choose "look up" to price the pair and open its route screen, or "watch" to
   add it to the watchlist.

**Rules.**

- The route screen can be opened for a pair nobody watches. Fares are fetched
  from the provider during the request if none were fetched in the last day.
  That is the one tap that spends provider calls directly, so it is rate
  limited (6 a minute, 20 an hour).
- A pair that answered "no fares" is remembered for the same day, so it is not
  re-fetched on every view.
- Looking up never adds the route to the watchlist.
- Search needs two letters: "Say what to look for." when empty and "Two letters
  is the shortest thing worth searching for." when too short.
- "An airport code is three letters.", "Orbit does not know that airport yet."
  (origin) and "An airport code is three letters, like LIS.", "A route needs two
  different airports.", "Orbit does not know an airport with that code."
  (destination).

**Discoveries.** Below the form the Search screen lists up to six
"discoveries": deals Orbit found by itself on routes you do not watch. They are
computed once each morning, so the screen reads a ready list and never waits on
a provider. A discovery must be a long enough trip, cheap per kilometre, under
a price ceiling and recently found (`orbit.discovery`; BUSINESS-LOGIC.md). A
discovery never sends mail or a push.

**Limits.** The airport search is limited to 60 requests a minute because a
keystroke can trigger it.

## Route detail and live check

**What it is for.** The answer to "should I book this now?" for one route.

**How it works.** The screen shows the cheapest fare and its date, a deal
score and verdict, a price history chart, advice, return-trip prices and a
link to book. The score blends how the fare ranks against the route's own
history, its 30-day trend and its distance from the route's usual price.

**Rules.**

- Verdict labels: "Not enough data yet", "Cheap & still falling", "Good price —
  book", "Falling — worth watching", "Around normal", "Above usual — wait".
- There is no score at all until the route has seven mornings of its own
  prices; the screen says how many days it has been tracking instead.
  (`orbit.alerts.min_tracking_days`; rule 26.)
- A fare that may already be gone offers a live check against Google Flights.
  It is limited to 3 a minute and 10 an hour and draws on a small reserve.
- Failures: "Orbit has no fare for this route to check." (no fare yet),
  "Orbit is holding its remaining live checks in reserve." (budget used) and
  "Orbit could not reach Google just now. Nothing was spent — try again in a
  moment."
- A malformed route code or an unknown route answers "Unknown route."

```mermaid
sequenceDiagram
    actor U as "Person"
    participant S as "Orbit screen"
    participant A as "Orbit server"
    participant P as "Fare provider"
    U->>S: "Pick two airports"
    S->>A: "Look up the route"
    A->>A: "Fares fresh enough?"
    A->>P: "Ask for fares (only if stale)"
    P-->>A: "Prices"
    A-->>S: "Route, score, verdict"
    S-->>U: "Route detail"
    U->>S: "Tap live check"
    S->>A: "Check this fare"
    A-->>S: "Confirmed price, or a reason it could not"
```

## Watchlist

**What it is for.** The routes Orbit polls every morning and alerts on.

**How it works.**

1. Add a route from its route screen.
2. Orbit queues a first poll and a statistics refresh and answers at once, so a
   new row has no prices until they finish.
3. The Watch list screen lists the routes in your own order, with a count line
   ("Nothing on the list yet." when empty).
4. A route can be paused or removed.
5. After removing, an undo offer appears for six seconds. Undo puts the route
   back.

**Rules.**

- Adding a route already on the list: "You are already watching AMS-LIS." (with
  the pair's code).
- Pausing keeps the row, history and position.
- Removing deletes only your relationship to the route. The price history it
  collected stays, so adding the route back later gives the old history back.
- A failed undo says "Could not put <route> back. Search for it and add it
  again." Pause failures use "Say whether the route should be on or off."

## Price calendar

**What it is for.** "When is it cheap?" for one route: a month grid coloured by
fare.

**How it works.** Pick a route chip, move between months and tap a day to see
its fare and book link. Colour comes from a heat scale with a legend.

**Rules.** Fares cover about eleven months: the near six months are refreshed
daily and months seven to eleven weekly (`orbit.poll`; rule 27). A day with no
fare is empty, not zero.

## Deal rules

**What it is for.** Describe a trip in plain words and let Orbit watch for it
across many routes, instead of choosing one route yourself.

**How it works.**

1. On Create, type something like "a beach week in June under €150".
2. Orbit reads it as you type and shows "Here's what we understood" as chips:
   price, season, day of week, trip type.
3. A banner shows how many fares already match.
4. Save the rule. The done screen says "We'll tell you when a trip like this
   turns up", with the count of fares that already match and the cheapest, or
   that Orbit is off to price the routes the rule is about.
5. Rules are listed with their current matches; one tap promotes a match to the
   watchlist. Nothing is added automatically.

**Rules.**

- Empty box: "Name a price, a season, a day of the week or what the trip is for
  — “a beach week in June under €150”."
- Nothing readable: "Orbit could not read a trip out of that yet. Try naming a
  price, a season, a day or what the trip is for."
- Over 500 characters: "That is longer than a rule needs to be — 500
  characters is the limit." A missing text field: "Send the text to read, even
  if it is empty."
- Turning a rule on or off: "Say whether the rule should be on or off."
- Reading uses an AI parser when configured and falls back to a local pattern
  reader otherwise. Parsing is limited to 20 requests a minute.
- Matches are computed when listed, never cached.

```mermaid
sequenceDiagram
    actor U as "Person"
    participant S as "Create screen"
    participant A as "Orbit server"
    participant N as "Rule reader"
    U->>S: "Type the trip in words"
    S->>A: "Send the text"
    A->>N: "Read the text"
    N-->>A: "Price, season, days, trip kind"
    A-->>S: "Chips and match count"
    U->>S: "Save the rule"
    S->>A: "Create the rule"
    A-->>S: "Rule saved"
    Note over A: "The morning sweep prices the rule's routes and alerts on a match"
```

## Alerts and the weekly digest

**What it is for.** Telling you when something is worth a look, without noise.

**How it works.** Each morning, after prices are polled, Orbit scores every
watched route and every rule match. A fare that crosses your sensitivity tier
sends one mail. On Sunday a digest summarises the week, even if nothing crossed
a threshold.

**Rules.**

- Sensitivity: Relaxed (insane deals only), Balanced (great and up) or Eager
  (good and up). The tier scores are in `orbit.score.tiers`.
- A route gets no alert before it has seven mornings of history.
- After an alert for a route, it stays quiet for 24 hours unless the fare falls
  a further 5 percent.
- An alert is held back when the fare is stale and departure is near.
- Quiet hours are a daily window (it can cross midnight) in which Orbit does not interrupt you.
- A mail holds at most six deals.

**Limits.** Email is the only channel that sends; the push switch is stored
but nothing is delivered by push yet (API.md). The alert list endpoint exists so the
mail pipeline can be inspected, but no screen shows it yet.

## Settings

**What it is for.** How and when Orbit reaches you.

**How it works.** The Alerts screen holds toggles for email, push and the
weekly digest, the sensitivity control, quiet hours with a start and end time,
change password and sign out. Changes save as you make them.

**Rules.**

- "Quiet hours start at a time like 22:00." and "Quiet hours end at a time like
  08:00."
- "Pick one of the three sensitivity levels."
- Failure to load: "Could not load your alert settings." with "Try again".
- Changing the password is limited to five tries a minute. It says "Enter your
  current password.", "That is not your current password.", "Choose a new
  password.", "Use at least 12 characters.", "The new password and its
  confirmation do not match." and "That is already your password. Choose a
  different one." On success: "Password changed".

## Offline and install

**What it is for.** Opening Orbit from the home screen like an app.

**How it works.** A service worker keeps the app shell, so the screens open
without a connection. A toast offers the new version when one is ready. Fares
still need a connection.
