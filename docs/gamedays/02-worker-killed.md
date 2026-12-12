# Game day 2: the api is killed in the middle of a job

- **Date:** 2026-12-12, 14:08–14:32 IST, in production, planned
- **What was done:** `docker kill jobtrack-api-1` (SIGKILL: no shutdown, no drain) while
  a board-fetch job was running, then `docker start` 5 seconds later, as Docker's restart
  policy would after a crash. Done twice: the first run's job had already failed for
  good before the kill (finding 1), so the second one parked its job inside its database
  transaction first.
- **Impact:** jobtrack was unreachable for about 6 seconds each time. The killed job ran
  again 20 minutes later and finished; nothing was lost or stored twice. No alert fired.
  Nextcloud, Uptime Kuma and Homepage were untouched.
- **Result:** recovery from a crash worked as designed. The drill found two problems
  next to it, both fixed in the same commit as this write-up: a bot-check page from a
  board used up a fetch's three attempts in 25 seconds, and a query from the killed api
  kept its transaction, and its locks, open after the api was gone.

## Why

jobtrack's background jobs are at-least-once: a job is leased to a worker, and if that
worker dies before finishing, the lease runs out and the job is run again. The design
(`internal/jobs`, step 2.2) has tests for this with a fake crash, but a real one is
different: the process gets SIGKILL with no chance to clean up, its database connections
drop mid-query, and the job's handler may be halfway through a transaction. Crashes
happen: an out-of-memory kill under the api's 128 MB cap, a panic outside a handler, the
Pi losing power.

## What we expected

Written down before the drill:

1. The api is back within seconds of `docker start`, with no manual step.
2. The killed job stays `running` until its lease ends (20 minutes for board fetches),
   then the reaper puts it back in the queue and the second attempt finishes it.
3. Whatever the killed job had half-written is rolled back: no duplicate or half-updated
   postings.
4. A few seconds of downtime might or might not show up in Kuma's once-a-minute heartbeat.

## How it was measured

A script on the Pi called `/readyz` every 2 seconds (less often than game day 1's,
which spent most of that month's error budget on its own probes). Every 15 seconds
another recorded the drill job's row, the watch's postings, the lease-expired counter,
the active alerts and the api container's state. Afterwards: the api's and Postgres's
logs and the jobs table.

**Run 1** enqueued one fetch for the NVIDIA watch (Workday, about 2 minutes of paced
requests) and killed the api 45 seconds after the job was claimed. **Run 2** chose a
Greenhouse watch (one request) and, from a second database session, held a lock on the
watch's row (`SELECT ... FOR NO KEY UPDATE`, given up after at most 150 seconds). The
fetch stores postings in one transaction that ends by updating that row, so the job
stopped there, mid-transaction, which is the moment the drill was meant to hit. The
api was killed 5 seconds later.

## Timeline (IST)

| Time | + | What happened |
|---|---|---|
| **Run 1** | | |
| 14:08:58.6 | 0 | Fetch job 16791 for the NVIDIA watch enqueued; claimed within a second. |
| 14:09:00.6 | 2 s | Attempt 1 fails: `workday: decode: invalid character '<'`. NVIDIA's Workday had answered with an HTML page. Retry in 8 s. |
| 14:09:09.6 | 11 s | Attempt 2 fails the same way. Retry in 15 s. |
| 14:09:25.6 | **27 s** | Attempt 3 fails; **the job is dead**. All three attempts in 25 seconds. |
| 14:09:45.1 | 47 s | `docker kill`: exit 137. No job was running any more. |
| 14:09:50.2 | 52 s | Still stopped: Docker doesn't restart a container killed by hand. `docker start`. |
| 14:09:51.0 | 52 s | `/readyz` 200. |
| **Run 2** | | |
| 14:11:53.9 | 0 | Lock taken on watch 19's row. Its 34 postings were last seen at 06:08:36. |
| 14:11:54.1 | 0 | Fetch job 16833 enqueued; claimed at once, lease until 14:31:54. |
| 14:11:55.4 | 1.5 s | The handler has fetched and upserted the postings and is waiting for the lock (`RecordWatchCheck`), inside its transaction. |
| 14:12:00.9 | 7 s | **`docker kill`**: exit 137. |
| 14:12:02.2 | 8 s | The killed api's database session is **still there**, still waiting for the lock. |
| 14:12:06.4 | 12.5 s | `docker start`; `/readyz` 200 within 25 ms. The new worker doesn't touch job 16833: it's leased. |
| 14:12:06.5 | 12.6 s | The drill's lock released. Only now does Postgres notice: `unexpected EOF on client connection with an open transaction`. The transaction is rolled back. |
| 14:12:07.7 | 14 s | Postings unchanged: 34, last seen 06:08:36. The job: `running`, attempt 1. |
| 14:31:54 | 20 m | The lease ends. |
| 14:32:06.4 | 20 m 12 s | The reaper (every 30 s) requeues it: `job lease expired; requeued`, `jobtrack_job_leases_expired_total` 1. |
| 14:32:07.0 | 20 m 13 s | **Attempt 2 done** in 0.36 s: 345 postings found, 26 matched, 0 new, 0 removed. Still 34 postings, 34 distinct, now last seen 14:32:07. |

## What we found

**What worked, as expected:**

- **The kill lost nothing.** The half-done transaction was rolled back whole: the
  postings it had upserted kept their old `last_seen_at`, and none were duplicated. The
  job wasn't lost either: the next api's reaper put it back when its lease ran out, and
  the second attempt finished it (0 new postings, still 34, each once).
- **The api was back within a second of starting.** Each run cost about 6 seconds
  unreachable (3 failed `/readyz` probes each), most of it the drill's own 5-second pause.
- **Docker restarts a crashed container by itself.** Checked separately with a throwaway
  container that exits with 137 on its own: restarted 3 times in 9 seconds. A `docker
  kill` or `docker stop` counts as stopped by hand, and then nothing restarts it (run 1:
  still stopped 5 seconds later). The runbook now says so.

**What didn't:**

1. **A bot-check page burned a fetch's three attempts in 25 seconds.** NVIDIA's Workday,
   behind Cloudflare, answered with its "Security Check" page: HTML instead of the JSON
   API. jobtrack took that as an ordinary error and retried after the usual backoff of
   seconds, which met the same page twice more; the job went dead and DeadJobs fired. A
   manual request moments later got the same page as a 429 with `cf-mitigated:
   challenge`. It's the same lesson as the 429 fix a few days before (an hour, not
   seconds), arriving by a different door. **Fixed:** a board answering with an HTML page
   (status 200), or with a Cloudflare challenge (any status), is now a `PageError`: the
   fetch is recorded as `blocked`, and tried again an hour later, like a rate limit. A
   challenge sent as a 429 is no longer retried within the fetch either, so jobtrack asks
   less often while it's being refused. The watch's error now says what happened (`answered
   HTTP 200 with a web page (text/html) instead of JSON: a bot check or maintenance page`)
   instead of `invalid character '<'`.
2. **A query from the killed api kept its transaction open.** Postgres only notices a
   client is gone when it next reads from or writes to its connection. A query that's
   still running (here, waiting for a lock) carries on, holding every lock its
   transaction took (here, the upserted postings' rows), until it ends. In this drill
   that took 5 seconds; for a query stuck behind a long lock, it would last as long as
   that lock. **Fixed:** Postgres now runs with `client_connection_check_interval=10s`,
   so it checks every 10 seconds that a running query's client is still there. Tested
   first on the development database with the same situation: with the setting at 0 (the
   default) the orphaned session outlived the lock wait; at 2 s it was gone within a second.

**Worth knowing:**

- **A crashed job waits out its whole lease.** The new api can't tell that the job's
  worker is dead rather than slow, so job 16833 sat `running` for 20 minutes before it
  was retried. For a once-a-day board fetch that's fine. Doing better needs the worker
  to say it's alive (a heartbeat that renews short leases), which is more machinery than
  a single-instance service needs today.
- **The crash cost an attempt.** The run the kill cut short counted, so a job on its last
  attempt when the api crashes goes straight to dead and DeadJobs fires. That's the
  at-least-once trade-off working as intended.
- **Nothing alerted, and that's right for a 6-second blip.** Kuma's heartbeat runs once
  a minute and Prometheus scrapes every 15 seconds; neither landed in a gap. But it also
  means a crash that restarts quickly is invisible, apart from the logs and
  `jobtrack_job_leases_expired_total`; a crash loop that keeps coming back fast enough
  would be too.

## Changes

- `internal/boards/boards.go`: `PageError` and `IsBlocked`; `doJSON` turns an HTML 200 or
  a Cloudflare challenge into one. Tests: the shared board conformance tests (every board
  client) check an HTML 200, a challenge as 403 and as 429, an HTML 503 (still an
  `HTTPError`), and bad JSON (still an ordinary error).
- `internal/ingest/ingest.go`: a blocked fetch is reported as `blocked` and retried an
  hour later. Tests: `TestFetchErrorsAreRecordedOnTheWatch`, `TestFetchesAreReported`.
- `deploy/compose.yml`: Postgres gets `client_connection_check_interval=10s`.
- `docs/SLOs.md`: the JobtrackDown runbook covers a crash (what restarts it, what happens
  to the job it was running); DeadJobs covers a bot check.

## Follow-ups

- Alert on a crash loop: the api restarting several times in a short while (for example,
  `changes(process_start_time_seconds{job="jobtrack"}[30m])`, allowing for deploys).
- If jobs ever need to recover faster than their lease, renew leases from a heartbeat
  and give long jobs short, renewed leases instead of one long one.
