# Game day 1: the database goes down

- **Date:** 2026-12-09, 00:06–00:13 IST, in production, planned
- **What was done:** `docker compose stop db` in `~/stacks/jobtrack`, a clean shutdown of
  Postgres, for 6 minutes; then `docker compose start db`.
- **Impact:** jobtrack was unusable for 6 minutes (every page failed). No data was lost
  and nothing needed fixing by hand afterwards. Nextcloud, Uptime Kuma and Homepage were
  untouched.
- **Result:** the service failed and recovered the way it should. Two things around it
  didn't: the job worker flooded its log, and a dead-jobs alert sent a false all-clear.
  Both are fixed in the same commit as this write-up.

## Why

Postgres is jobtrack's only dependency that can stop on its own: the container can
crash or be OOM-killed, or the USB disk its data lives on can drop off. This drill checks
what that looks like from outside (do the right alerts come, how fast?) and inside (does
the api fail fast, does it recover without a restart, is anything lost?).

## What we expected

Written down before the drill:

1. `/healthz` keeps answering 200, since the process is fine (and so nothing restarts
   it); `/readyz` and every real request fail at once, without hanging.
2. Kuma's heartbeat monitor and the critical PostgresDown alert reach the phone within
   about 3 minutes. JobtrackDown doesn't fire: the api is still up.
3. Once Postgres is back, the api recovers within seconds, with no restart, and no
   background job is lost.

## How it was measured

From 30 seconds before the stop until 2.5 minutes after the start, a script on the Pi
called `/healthz` and `/readyz` every second and a real page (`GET
/api/v1/applications?limit=1`, with the allowlisted login) every 2 seconds, recording
status and time. Every 30 seconds another recorded the containers' state and health and
the alerts in Prometheus and Alertmanager. Afterwards: the api's logs, the ntfy topics
the alerts went to, Kuma's heartbeat history, and the jobs table.

## Timeline (IST)

| Time | +  | What happened |
|---|---|---|
| 00:06:55.4 | 0 | `docker compose stop db`; Postgres shut down cleanly in 0.8 s. |
| 00:06:55.8 | 0.4 s | The job worker's claims fail (`57P01 terminating connection due to administrator command`), then keep failing: the hostname `db` no longer resolves. |
| 00:06:56.4 | 1 s | First failed page: **500** in 13 ms. `/readyz` answers 503 in 25 ms; `/healthz` stays 200. |
| 00:07:02 | **6 s** | **Kuma: "jobtrack Down"** on the phone (its heartbeat pushes `/readyz` every minute). |
| 00:08:02 | 67 s | Docker marks the api unhealthy (3 failed checks, 30 s apart). Nothing restarts it, correctly. |
| 00:09:32 | 2 m 37 s | **"Resolved: DeadJobs"** on the phone. False: the 6 dead jobs were still there (see below). |
| 00:09:38 | **2 m 43 s** | **PostgresDown** (critical) on the phone. |
| 00:09:42 | 2 m 47 s | **ErrorBudgetBurningFast** (critical) on the phone. |
| 00:12:56.5 | 6 m 1 s | `docker compose start db`. |
| 00:12:58.1 | +1.5 s | `/readyz` answers 200; the next page works. The api wasn't restarted. |
| 00:13:01 | +5 s | Kuma: "jobtrack Up". |
| 00:13:42 | +46 s | **DeadJobs fires again** and is sent again, as if new. |
| 00:14:38 | +2 m 2 s | PostgresDown resolved. |
| 00:43:13 | +30 m | **ErrorBudgetBurningSlowly** (warning) on the phone; see below. |
| 00:43:19 | +30 m | ErrorBudgetBurningFast resolved. |

## What we found

**What worked, as expected:**

- **It failed fast.** All 174 failed pages and 347 failed `/readyz` calls answered within
  27 ms; none hung. `/healthz` answered 200 all 520 times, so nothing restarted a process
  that a restart couldn't have helped.
- **It recovered by itself, in 1.5 seconds.** pgx's pool reconnected on the first
  request after Postgres was back. No restart, no manual step.
- **Nothing was lost.** Before and after: 814 jobs done, 6 dead, none pending or running.
  Postgres shut down cleanly, so asynchronous commit ([ADR 002](../adr/002-asynchronous-commit.md))
  lost nothing either; it only risks the last moments before a crash or power cut.
- **The alerts came.** Kuma was first by far (6 seconds), PostgresDown in under 3 minutes
  (its `for: 2m` plus the scrape and evaluation intervals), and JobtrackDown rightly
  stayed quiet.

**What didn't:**

1. **The job worker flooded its log.** Each of its 4 slots retried every second and
   logged every failure: 1,436 warnings in 6 minutes, 4 a second. The api's logs are
   capped at 3 files of 10 MB; at that rate an outage of a few hours would rotate away
   the start of the incident, the part you most want to read. **Fixed:** while claiming
   fails, each slot now backs off (doubling from 1 s up to 30 s, with jitter) and logs
   once when the failures start and once when they end.
2. **DeadJobs said it had resolved when it hadn't.** The queue's metrics are counted by
   a query at each scrape. With the database down the query failed, those series
   vanished, and Alertmanager took that as the alert clearing; when Postgres returned,
   the alert fired again and was sent again as if new. A false all-clear in the middle
   of an outage is worse than silence. JobsStuck and ReminderLate would have done the same.
   **Fixed:** if the query fails, the api reports the last counts it read; due jobs that
   were waiting count as waiting that much longer. While the database is down, nothing
   can change those counts anyway, and PostgresDown already says it's down.

**Worth knowing:**

- **The SLO alerts outlast the outage by hours.** ErrorBudgetBurningFast stayed up for 30
  minutes after recovery (its 6 h / 30 min windows still held the outage), and just as it
  cleared, ErrorBudgetBurningSlowly fired: in the last 2 hours, 32% of requests had
  failed, and in the last day 9.6%. That warning stays until the outage leaves its 6-hour
  window, around 06:15. Multi-window burn-rate alerts work this way on purpose (the long
  window confirms the budget really went), but with so little traffic a 6-minute outage
  is a large share of every window. The runbooks now say what to expect.
- **The drill spent most of this month's error budget.** jobtrack's traffic is tiny (one
  person, plus health checks), so the probes made most of the failed requests: 541 of
  them, 0.31% of the 30 days' 172,000 requests (most of those from the load tests in
  step 6.1), against a budget of 0.5%. A real 6-minute outage, without the drill's
  probes, fails only the health checks and whatever the person tries. With so little
  traffic, the availability SLO really measures how long jobtrack is down.
- **The api answers 500 "internal server error" while the database is down.** 503
  "unavailable" would be more accurate and would let the web UI say "try again in a
  moment". The SLO counts both the same, so this is a follow-up, not a fix here: every
  endpoint's documented responses would change.

## Changes

- `internal/jobs/worker.go`: claim backoff (`ClaimRetryMax`, default 30 s), logging
  only when claiming starts and stops failing. Test: `TestWorkerBacksOffWhileTheDatabaseIsDown`
  cuts the worker's connections, counts its log lines, then lets the database back.
- `internal/metrics/metrics.go`: the queue collector falls back to its last counts. Test:
  `TestQueueQueryFailureReportsTheLastCounts`.
- `docs/SLOs.md`: the PostgresDown runbook, from what this drill showed.

## Follow-ups

- Answer 503 `unavailable` when the database can't be reached (`pgconn.ConnectError`,
  SQLSTATE class 08 or 57P01–57P03), and document it in the OpenAPI spec.
- In later drills, probe less often: the probes, not the outage, decided how much error
  budget this one spent.
- Consider how the availability alerts should treat a service this quiet. The SRE
  workbook's options for low traffic are synthetic requests (to make the ratios steadier)
  or alerting on minutes of downtime rather than a share of requests.
