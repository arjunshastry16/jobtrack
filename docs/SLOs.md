# Service level objectives and alerts

jobtrack has one user, so these targets aren't promises to anyone. They're here for the
reason any team writes them down: so "is it working?" has a measured answer, and so
alerts fire when users would notice, rather than whenever a number twitches.

The rules are in [`deploy/observability/rules/`](../deploy/observability/rules), with unit
tests beside them; Alertmanager sends what fires to ntfy
([`alertmanager.yml`](../deploy/observability/alertmanager.yml)).

## The objectives

| SLO | Target | Measured by | Budget |
|---|---|---|---|
| **Availability** | 99.5% of requests don't fail with a 5xx, over 30 days | `jobtrack_http_requests_total` by `code` | 0.5%: about 3.6 hours of total outage a month |
| **Latency** | 95% of requests are answered within 300 ms, over 30 days | `jobtrack_http_request_duration_seconds`, which has a bucket edge at 0.3 s | 5% of requests may be slower |
| **Reminders** | A follow-up reminder starts within 10 minutes of being due | `jobtrack_jobs_oldest_due_seconds{kind="reminder.follow_up"}` | none: every late reminder alerts |

**What counts as a request.** Everything the api answers, including the health probes.
With one user, the probes are most of the traffic: the heartbeat's `/readyz` every minute
and Docker's healthcheck every 30 seconds, about 180 requests an hour. That's deliberate.
`/readyz` checks the database, so the probes are a steady test of the path a real
request takes, day and night. Requests turned away by the login check (401, 403) aren't
failures; they're the check working.

**What it can't see.** When the api is down, it answers nothing, so there are no
requests to count. `JobtrackDown` covers that case.

Prometheus keeps 31 days, so a whole 30-day window is always there to look at.

## How the SLO alerts work

Alerting on "error rate > X%" either pages for every blip or misses a slow leak. These
alerts instead watch how fast the **error budget** is being spent: the *burn rate*. A
burn rate of 1 uses exactly the month's budget in 30 days; 14.4 uses 2% of it in an
hour. This is the multiwindow, multi-burn-rate method from
[Google's SRE workbook](https://sre.google/workbook/alerting-on-slos/):

| Alert | Fires when the burn rate is over… | …in both the long and short window | Budget spent by then | Severity |
|---|---|---|---|---|
| `ErrorBudgetBurningFast`, `LatencyBudgetBurningFast` | 14.4 | 1 hour and 5 minutes | 2% | critical |
| | 6 | 6 hours and 30 minutes | 5% | critical |
| `ErrorBudgetBurningSlowly`, `LatencyBudgetBurningSlowly` | 3 | 1 day and 2 hours | 10% | warning |
| | 1 | 3 days and 6 hours | 10% | warning |

The long window makes sure the budget really is going, not just a few unlucky requests;
the short window makes the alert clear soon after the problem does. Some examples, with
the probes' 3 requests a minute (all checked by the unit tests):

- **The database goes away.** `ErrorBudgetBurningFast` fires within about 8 minutes. Ten
  minutes after the fix it's still firing: half an hour of failures used 14% of the
  month's budget, which is worth knowing. It clears when the failures leave the 30-minute
  window.
- **Everything is slow.** `LatencyBudgetBurningFast` takes about 45 minutes, since 5% of
  requests are allowed to be slow and 72% of an hour's must be before it fires.
- **1% of requests fail, steadily.** Only the 3-day window catches it, as
  `ErrorBudgetBurningSlowly`.

The ratios are recorded once (`jobtrack:http_errors:ratio_rate5m` and so on) in the same
rule group as the alerts, so the alerts always read the current evaluation's numbers.

## Where alerts go

Alertmanager sends them to the same private ntfy topic as deploy notifications. ntfy
formats them with its built-in Alertmanager template.

- **critical:** high priority, repeated every 2 hours while firing.
- **warning:** default priority, repeated every 12 hours.
- Each sends a second notification when it resolves.
- Alerts with the same name are grouped into one notification.
- When a fast-burn alert fires, the slow one for the same SLO is held back. While
  `JobtrackDown` fires, the SLO and job queue alerts are held back too: with the api
  gone, they can't be measured.

**Silencing.** For planned work, or an alert already being dealt with:

```bash
cd ~/stacks/observability
docker compose exec alertmanager amtool --alertmanager.url=http://localhost:9093 \
    silence add alertname=DeadJobs --duration=24h --comment="looking at it"
docker compose exec alertmanager amtool --alertmanager.url=http://localhost:9093 alert query
```

## What to do when an alert fires

### ErrorBudgetBurningFast, ErrorBudgetBurningSlowly

Requests are failing with 5xx. The **jobtrack** dashboard's *Requests by status* shows
when it started. Check, in order:

1. Is the database up? (`PostgresDown` usually fires too.) `docker compose ps` in
   `~/stacks/jobtrack`.
2. Did a deploy just happen? `tail ~/stacks/jobtrack/deploys.log`. The deploy gate
   only checks `/readyz` for a minute; to roll back, see
   [deploy.md](deploy.md#migrations-and-rollback).
3. The api's logs: `docker compose logs --since 1h api | grep '"level":"ERROR"'`.

After a fix, the fast alert can stay up for about 30 minutes (its 6 h / 30 min windows
still contain the failures), and the slow one can then fire and stay for up to 6 hours:
with so little traffic, even a few minutes of failures are a large share of every
window. Check that *Requests by status* shows no new 5xx; if so, it's the past outage.

### LatencyBudgetBurningFast, LatencyBudgetBurningSlowly

Requests are slow. The **jobtrack** dashboard's *p95 response time by route* says
which. Then the **Pi** dashboard: is the CPU pegged, the Pi hot (throttling), or the
SD card busy? The **Postgres** dashboard: long transactions, or many connections?

### JobtrackDown

Prometheus can't reach the api. Uptime Kuma's heartbeat alerts for the same thing.
`docker compose ps` and `docker compose logs --tail 50 api` in `~/stacks/jobtrack`. If
a deploy was rolling back, it ends within a minute or two.

If the api crashed (`Exited (137)`: killed, or `OOMKilled` in `docker inspect`), Docker
restarts it by itself. But a `docker stop` or `docker kill` counts as stopped by hand, and
then nothing restarts it: `docker compose up -d api`. Either way, nothing is lost:

- A job the dead api was running stays `running` until its lease ends (5 minutes; 20 for
  board fetches), then the next api requeues it and runs it again. The log says
  `job lease expired; requeued`, and `jobtrack_job_leases_expired_total` counts these.
  The attempt the crash cut short counts towards the job's limit.
- Its half-done database work is rolled back. A query still running when it died stops
  within 10 s (`client_connection_check_interval`), releasing its locks
  ([game day 2](gamedays/02-worker-killed.md)).

### ReminderLate

A follow-up reminder is more than 10 minutes late, so the workers aren't keeping up or
aren't running. The **jobtrack** dashboard's *Queue* and *Longest wait* show what's
waiting. Are jobs failing and retrying (*Runs per minute*)? Is the nightly board sync
hogging the workers?

### JobsStuck

Board-fetch (or other) jobs have waited over an hour. The nightly sync is paced on
purpose, but even all of Workday takes minutes, not an hour. Check the api's logs for
the worker.

### DeadJobs

Jobs failed every attempt and were given up on. They stay in the table, so this keeps
firing (every 12 hours) until they're dealt with:

```bash
cd ~/stacks/jobtrack
docker compose exec db psql -U jobtrack -d jobtrack -c \
    "SELECT id, kind, attempts, finished_at, last_error FROM jobs WHERE state = 'dead'"
# Fixed the cause? Run it again:
docker compose exec db psql -U jobtrack -d jobtrack -c \
    "UPDATE jobs SET state = 'pending', attempts = 0, run_at = now(), last_error = NULL WHERE id = <id>"
# Not worth running again (e.g. a watch for a board that's gone):
docker compose exec db psql -U jobtrack -d jobtrack -c "DELETE FROM jobs WHERE id = <id>"
```

**A `watch.fetch` dead with `HTTP 429` or `a bot check`:** the board refused every
attempt, and the attempts were an hour apart, so it refused us for over two hours. A 429
is a rate limit; each attempt already waited and retried it for a few minutes. A bot check
is a web page instead of the JSON (`... with a bot check (cf-mitigated: challenge)` or
`... with a web page (text/html)`): Workday's Cloudflare front end serves its "Security
Check" page at times, and jobtrack doesn't try to pass it. Deleting the job is enough:
that also frees its once-a-day key, so the next hourly sync (or the api's next start) queues
it again the same day. If it happens day after day for the same watch, pause that watch: the board has stopped letting scripts read it. Grafana's *Job board
fetches per minute* shows `rate_limited` and `blocked` fetches by board.

### BackupTooOld, BackupMissing

The nightly backup stopped. `BackupTooOld`: the last good one is over 26 hours old (the
backup runs at 03:30). `BackupMissing`: Prometheus has no backup metrics at all, so the
HDD isn't mounted or `backup.sh` has never succeeded. A failed run also sent its own
ntfy message, saying which step failed.

1. `journalctl -t jobtrack-backup --since "2 days ago"`: did it run, and what failed?
2. `crontab -l | grep backup`: is it still scheduled?
3. `ls -l /mnt/cnimbus/jobtrack/backups/daily/`: is the HDD there (`DiskAlmostFull`)?
4. Run `~/stacks/jobtrack/backup.sh` by hand once fixed; the alert clears at the next
   scrape. More in [deploy.md](deploy.md#backups).

### RestoreTestFailing

No weekly restore test has passed for 8 days, so the backups may not restore. The
failed run sent a high-priority ntfy message saying which step failed.

1. `tail ~/stacks/jobtrack/restore-tests.log`: the last runs, and why the last one
   failed. `journalctl -t jobtrack-restore-test` has the details.
2. *schema version …, production has …*: a migration ran after the backup. Run
   `~/stacks/jobtrack/backup.sh`, then `restore-test.sh` again.
3. *while restoring*: the backup itself is bad. Is `BackupTooOld` firing too? Run
   `restore-test.sh` on an older backup to find the newest good one.
4. Re-run `~/stacks/jobtrack/restore-test.sh` once fixed; the alert clears at the next
   scrape. More in [deploy.md](deploy.md#backups).

### PostgresDown

postgres_exporter can't query the database, so jobtrack can't either: every page fails
with a 500, and Kuma's "jobtrack Down" will have arrived first. ErrorBudgetBurningFast
usually fires alongside. Game day 1 ([docs/gamedays/01-database-down.md](gamedays/01-database-down.md))
is what this looks like.

In `~/stacks/jobtrack`:

1. **Is it running?** `docker compose ps db`. If it exited, why:
   `docker inspect -f '{{.State.ExitCode}} OOMKilled={{.State.OOMKilled}}' jobtrack-db-1`
   and `docker compose logs --tail 50 db`.
2. **Is its disk there?** The data is on `/mnt/cnimbus`: `findmnt /mnt/cnimbus` and
   `df -h /mnt/cnimbus` (a full disk stops Postgres too; see DiskAlmostFull).
3. **Start it:** `docker compose up -d db`. It's ready within seconds (healthy in
   `docker compose ps`); it may first replay its write-ahead log, which takes longer
   after a crash than after a clean stop.
4. **Don't restart the api.** It reconnects by itself: within 1.5 s in the drill.
   Check `curl -s localhost:8090/readyz` answers `"status":"ready"` and that the
   worker logged `claiming jobs works again`.
5. **If Postgres won't start** (corrupt data, or the disk is gone for good), restore the
   newest backup: [deploy.md](deploy.md#backups).

Nothing in the queue is lost while the database is down: jobs that came due wait, and
run once it's back. DeadJobs, JobsStuck and ReminderLate keep their last values during
the outage rather than resolving.

### DiskAlmostFull

`/` (the SD card) or `/mnt/cnimbus` (the USB disk, all of jobtrack's data) is over 85%.
`sudo du -xh --max-depth=2 <mountpoint> | sort -h | tail` finds what's big. Docker's
images and logs live on the SD card: `docker system df`.

### PiHot

Over 75 °C for 5 minutes; the Pi throttles at 80 °C. Is something using all the CPU
(**Pi** dashboard)? Is the fan running, and the case's airflow clear?

### MemoryLow

Under 10% of memory available for 10 minutes. `docker stats --no-stream` shows which
container. Every jobtrack container has a memory cap, so it's more likely Nextcloud or
something outside Docker.

### TargetDown

Prometheus can't scrape node_exporter, postgres_exporter or Alertmanager, so the alerts
that depend on it can't fire. `docker compose ps` in `~/stacks/observability`.

### RulesFailing

Prometheus couldn't evaluate a rule group. `docker compose logs prometheus`. Usually a
rule edited on the Pi without `make lint-ops`.

### AlertsNotDelivered

Alertmanager couldn't send to ntfy. This one may not arrive either, but it's there to
see on the dashboards. `docker compose logs alertmanager`: is ntfy.sh reachable, and
is `secrets/ntfy_url` right? Re-running `./setup.sh` rewrites it.

## What isn't covered

- **Alertmanager itself down:** Prometheus sees it (TargetDown) but has no way to say so.
  Prometheus itself down is covered from outside: `heartbeat.sh` checks its container every
  minute and tells Uptime Kuma, whose alert reads `monitoring is down`. That was added after
  Prometheus stayed down unnoticed for 9 days ([game day 3](gamedays/03-bad-migration.md));
  `docker compose up -d prometheus` in `~/stacks/observability` starts it.
- **ntfy.sh down:** alerts are lost (Alertmanager retries for a while).
- **Low traffic:** with about 180 requests an hour, one failed request is 0.6% of an
  hour. The long windows and `for` durations keep single failures from paging.

## Alert drill (2026-11-20)

To check the whole path, from a rule firing to the phone, rather than just the rules:

1. **A test alert** sent straight to Alertmanager with `amtool alert add` (the command is
   in [deploy.md](deploy.md#metrics-and-grafana)): "🚨 Alert: TestAlert" arrived on ntfy
   within 30 seconds, and "✅ Resolved" five minutes later, when it expired.
2. **A real rule firing:** postgres_exporter stopped at 23:06:20. `TargetDown` fired
   after its 5 minutes; "Alert: TargetDown" arrived at 23:11:59, 5 m 39 s after the
   stop (5 minutes of `for`, the next scrape, and the 30-second `group_wait`). The
   exporter was started again once it had arrived; "Resolved: TargetDown" came at
   23:16:59, on Alertmanager's next 5-minute `group_interval`. jobtrack itself was
   never affected.

What the first attempt taught: it restarted the exporter as soon as Prometheus showed
the alert firing, which was inside the 30-second `group_wait`. The alert resolved
before Alertmanager's first send, so it never sent anything, which is correct (nothing
to tell anyone any more) but means a drill has to wait for the notification itself, not
just for Prometheus.
