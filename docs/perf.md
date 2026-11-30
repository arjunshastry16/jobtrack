# Performance

How fast jobtrack is on the Pi, measured with [k6](https://k6.io) running the page views
the web UI makes. The test is [`loadtest/jobtrack.js`](../loadtest/jobtrack.js); this
page has how to run it and what it found.

## The test

Each k6 iteration is one page view, making the API calls that page makes when it
opens:

| Page view | Share | Requests |
|---|---|---|
| Board | 30% | `GET /applications?limit=200` |
| Postings inbox | 30% | `GET /watches`, `GET /companies`, `GET /postings?limit=50` (a third of the time for one company); a third of the time also "Load more" (the next page) |
| An application | 20% | `GET /applications/{id}`, its `/timeline`, `/notes` and `/contacts`, and `GET /contacts` |
| Stats | 10% | `GET /stats` |
| Add an application | 10% | `POST /applications` (to the wishlist), `POST …/transitions` (to applied), `POST …/notes` |

It runs against production, through `tailscale serve`: TLS, the tailnet, the login
header and the real data (41 companies, 41 watches, 392 postings). Production has no
applications yet, so setup first adds 150 to a company named `k6 load test <time>`,
spread across the stages as a busy job search would be, each with a note. Everything the
test writes goes under that company, and teardown deletes it with all its applications.
A run that crashes before teardown leaves it behind; the next run's setup deletes it.

Three profiles:

- **smoke:** 25 page views one at a time. Does every journey work?
- **baseline:** a steady 5 page views a second (about 13 requests a second) for 3
  minutes. One person uses jobtrack at well under one page view a second, so this is
  plenty of headroom, and the latencies to compare later changes against.
- **stress:** 5, 10, 20, 40 and then 80 page views a second, a minute each. It stops
  early once p95 is over 2 seconds or 5% of requests fail.

The thresholds are the SLO's (docs/SLOs.md): under 0.5% failed and p95 under 300 ms.
Setup and teardown don't count.

## Running it

From any machine on the tailnet with Docker:

```bash
make loadtest PROFILE=smoke BASE_URL=https://<pi's tailnet name>:9443
make loadtest PROFILE=baseline BASE_URL=https://<pi's tailnet name>:9443
```

It prints a table per route, and saves k6's full summary to
`loadtest/results/<profile>-summary.json`. `tailscale serve` adds your Tailscale login
to each request, so nothing else is needed.

The load counts toward the SLOs like any traffic, and an overloaded stress run can
spend enough of the latency budget to page. Before a stress run, silence the SLO alerts:

```bash
cd ~/stacks/observability
docker compose exec alertmanager amtool --alertmanager.url=http://localhost:9093 \
    silence add 'slo=~".+"' --duration=8h --comment="load test"
```

Afterwards, if `jobtrack:http_errors:ratio_rate1h` and `jobtrack:http_slow:ratio_rate1h`
are still near zero, end it early (`silence expire <id>`) so real alerts aren't held
back for the rest of the 8 hours.

## Baseline, before step 6.2 (2026-12-01)

**Setup.** Raspberry Pi 5 (4 GB). The api is capped at 1 CPU and 128 MB, Postgres at
1 CPU and 256 MB, with its data on the USB hard disk. k6 2.4.0 ran on the Pi itself,
capped at 1 CPU, through the tailnet address. On the Pi, k6 used about 1% CPU, so it
didn't get in the way. Running it from a laptop adds the network between them (Wi-Fi
and the tailnet) to every number.

**Result:** 900 page views in 3 minutes (4.7 a second), 2,395 requests, **0 failed**,
**p95 15 ms** overall (median 1.7 ms, p99 32 ms). Both SLO thresholds passed.

| Route | Requests | Median | p95 | p99 | Max |
|---|---:|---:|---:|---:|---:|
| `GET /applications` (board: 150 to 240 applications, 200 a page) | 257 | 2.9 ms | 4.6 ms | 7.3 ms | 9.8 ms |
| `GET /postings` | 281 | 2.5 ms | 3.8 ms | 4.9 ms | 6.2 ms |
| `GET /postings` (next page) | 77 | 2.6 ms | 3.6 ms | 4.9 ms | 5.1 ms |
| `GET /watches` | 281 | 1.8 ms | 3.2 ms | 5.0 ms | 7.6 ms |
| `GET /companies` | 281 | 1.3 ms | 2.2 ms | 3.5 ms | 4.0 ms |
| `GET /applications/{id}` | 168 | 1.3 ms | 1.9 ms | 2.8 ms | 4.0 ms |
| `GET /applications/{id}/timeline` | 168 | 1.4 ms | 2.3 ms | 3.4 ms | 4.3 ms |
| `GET /applications/{id}/notes` | 168 | 1.3 ms | 2.1 ms | 3.4 ms | 3.7 ms |
| `GET /applications/{id}/contacts` | 168 | 1.1 ms | 1.7 ms | 2.4 ms | 2.8 ms |
| `GET /contacts` | 168 | 0.9 ms | 1.3 ms | 2.1 ms | 2.4 ms |
| `GET /stats` | 102 | 3.4 ms | 5.0 ms | 6.0 ms | 13 ms |
| `POST /applications` | 92 | 20 ms | **537 ms** | **743 ms** | **1,046 ms** |
| `POST /applications/{id}/transitions` | 92 | 15 ms | 31 ms | 50 ms | 236 ms |
| `POST /applications/{id}/notes` | 92 | 15 ms | 30 ms | 49 ms | 234 ms |

**Resources** (`docker stats` every 4 seconds; 100% is one core): the api averaged 1.3%
CPU (peak 2.5%) and 14 MB, Postgres 1.8% (peak 4.7%) and 56 MB, and `tailscaled` (TLS
and the proxy) about 1% (peak 10%).

The server's own request histogram (`jobtrack_http_request_duration_seconds`, in
Prometheus) agrees with k6, within its coarse buckets: for most of a request's time,
the client was waiting on the api, not on the tailnet or `tailscale serve`.

### What it shows

- **Reads cost 1–5 ms.** Even the board with 200 applications, the postings inbox
  and the stats (window functions over the whole stage history) are under 5 ms at p95.
  The CPU is almost idle.
- **Every write costs about 15 ms**, ten times a read, with the CPU idle. Most likely
  that's the commit: Postgres waits for the write-ahead log to reach the USB hard disk
  before it answers, and a spinning disk takes milliseconds to get there. (Not yet
  measured on its own.)
- **Creating an application has a long tail**: 17 of 89 took over 50 ms on the server
  and 6 over half a second, while all 89 notes finished in under 50 ms. Sent one at a
  time, a second apart, 60 creates took at most 42 ms (median 17 ms). So it only happens
  when requests overlap. The CPU is idle, so creates are waiting: on a lock, or on the
  disk. In the same one-at-a-time run, one note took 904 ms. [Step 6.2](#step-62-the-disk-naps-2026-12-01)
  found the cause: not overlap, but the disk.

## Stress, before step 6.2 (2026-12-01)

Same setup, stepping up to 80 page views a second, with the SLO alerts silenced for the
run. **It didn't break:** 10,987 page views and 29,213 requests in 6.5 minutes, **0
failed**, p95 19 ms overall (median 1.5 ms, p99 39 ms). No page views were dropped
(k6 never had more than 6 in flight), and it never came near the automatic stop.

Per step, from Prometheus (the api's own request rate and p95, health probes left out,
and the whole Pi's CPU, k6 included):

| Page views a second | Requests a second | p95 on the server | Pi CPU (4 cores) |
|---:|---:|---:|---:|
| 5 | 14 | 16–20 ms | 6% |
| 10 | 27 | 18–20 ms | 8–10% |
| 20 | 52–54 | 19–20 ms | 12–13% |
| 40 | 112 | 19 ms | 18% |
| 80 | 210 | 23–25 ms | 33% |

The server's p95 comes from its histogram buckets (10 ms, 25 ms, 50 ms…), so it's
coarse: read it as "between 10 and 25 ms" throughout. Reads stayed under 5 ms at p95,
except stats, which grew from 5 ms to 11 ms as the test added over 1,100 applications.
The writes' tail grew: creating an application reached p99 380 ms and a worst case of
1.1 s; transitions and notes p99 95 and 187 ms.

At 80 page views a second, the busiest moments were the api at 19% of its one CPU,
Postgres at 31% of its one, `tailscaled` 20%, k6 15% and the Pi's load average 1.5;
Nextcloud carried on (at most 3% CPU). Its memory: api 15 MB, Postgres 71 MB.

**Capacity, estimated.** Nothing ran out at 80 page views a second (210 requests a
second), when one person busily using it makes well under one page view a second. If
CPU keeps growing in line with load, Postgres reaches its 1-CPU cap first, at around 250 page views a second. That's an
extrapolation, not a measurement: pushing that hard means taking most of the Pi from
Nextcloud for minutes, so it wasn't run.

The run spent none of the error budget (0 failures) and 0.08% of requests over 300 ms,
so the silence was ended as soon as it finished.

## Step 6.2: the disk naps (2026-12-01)

**Finding the cause.** A second baseline run reproduced the tail (creates p95 330 ms,
worst 697 ms; transitions and notes never over 31 ms). During it, `pg_stat_activity`
was sampled every 50 ms. Every wait was `IO/WalSync`, a backend waiting for its
write-ahead log to reach the disk; there were no lock waits at all, and the slowest
(400–600 ms) were the commits of creates.

What singles out creates is when they happen: a create is the first write of its page
view, usually after a few quiet seconds, and the transition and note follow within
milliseconds. So: single notes, written after a chosen pause (4 tries each):

| Pause before the write | 0.2 s | 0.5 s | 1 s | 2 s | 3 s | 5 s | 8 s | 13 s | 20 s | 30 s |
|---|---|---|---|---|---|---|---|---|---|---|
| Before (ms) | 11–15 | 13–21 | 18–20 | 11–33 | 16–**297** | 11–28 | 18–**233** | 11–**258** | 32–**764** | 14–**230** |
| After (ms) | 1–30 | 1 | 1–3 | 1–3 | 1–2 | 1–2 | 1–2 | 1–2 | 1–3 | 1 |

Before: after 2 seconds or less, never over 33 ms (16 writes); after 3 seconds or
more, 13 of 24 took 100–760 ms. The USB hard disk (a Seagate Expansion drive) naps
when idle and takes up to most of a second to wake, and the first commit pays for it.
USB autosuspend isn't the cause: it's off, and the link has never suspended. The drive's
own power settings can't be read or changed: its USB bridge rejects the commands.

**The fix:** Postgres runs with `synchronous_commit=off`. A commit returns once its WAL
is written to the operating system, and the WAL writer flushes it to the disk moments
later, so waking the disk is off the request path. The cost: a power cut or OS crash can
lose the last ~0.6 seconds of saved changes; the database is never left inconsistent.
Why that trade is right here, and the options not taken:
[ADR 002](adr/002-asynchronous-commit.md).

**Before and after**, the same baseline (5 page views a second for 3 minutes):

| | Before (two runs) | After |
|---|---|---|
| All requests: p95 / p99 | 15 / 30–32 ms | **4.1 / 5.0 ms** |
| `POST /applications`: median / p95 / max | 19–20 / 330–537 / 697–1,046 ms | **2.7 / 3.6 / 5.1 ms** |
| `POST …/transitions`: median / p95 | 15 / 30–31 ms | **2.4 / 2.8 ms** |
| `POST …/notes`: median / p95 | 15 / 17–30 ms | **1.4 / 1.8 ms** |
| Reads (e.g. the board): p95 | 4.6 ms | 4.5 ms |

And the same stress run (up to 80 page views a second; 0 failed both times):

| | Before | After |
|---|---|---|
| All requests: p95 / p99 | 19 / 39 ms | **4.2 / 9.1 ms** |
| `POST /applications`: p99 / max | 380 / 1,141 ms | **4.4 / 14 ms** |
| Server p95 at each step (5 to 80 page views a second) | 16–25 ms | **about 5 ms** at every step |
| Pi CPU at 80 page views a second | 33% | 23–25% |

Writes went from the slowest requests to as fast as reads, and the tail is gone. Reads
didn't change, as expected: they never waited on the disk. The stats page is now the
slowest route (p95 7–11 ms, growing with the number of applications); at these sizes
that's still far inside the SLO.
