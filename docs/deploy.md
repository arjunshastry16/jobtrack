# Deploying and operating jobtrack

How a commit reaches the Pi, what stops a bad one, and what to do when something goes
wrong. The README's [Production on the Pi](../README.md#production-on-the-pi) section
has the overview; this is the runbook.

## From push to production

```
git push main
  └─ CI (ci.yml, ~1.5 min)            lint, unit + integration tests, web build, script lint
      └─ Release (release.yml, ~2 min) build arm64 image → smoke test it on arm64 → tag :main
          └─ Pi cron (every 2 min)     deploy.sh: new :main digest? → pull → migrate → compose up --wait
                                       → host gate (/readyz on 127.0.0.1:8090) → else roll back
```

A push to main is live 3–6 minutes later with nothing done by hand. Each stage only sees
what the previous one passed, so a bad commit has to get through three gates:

| Gate | Where | Catches | Doesn't catch |
|---|---|---|---|
| **1. CI** | GitHub, every push and PR | Broken code, failing tests, stale generated code, bad workflows | Anything about the built image |
| **2. Smoke test** | GitHub arm64 runner, before `:main` moves | An image that won't migrate, start, serve, log in or shut down cleanly; a migration the previous release can't live with | Differences between the test setup and production |
| **3. Health gate** | The Pi, in `deploy.sh` | Anything that stops *production* from becoming ready: its config, its data, its network | Bugs that leave `/readyz` green |

A build that fails gate 1 or 2 never becomes `:main`, so the Pi never sees it. Gate 3 is
the last line, and it rolls back automatically.

## On the Pi

Everything lives in `~/stacks/jobtrack`:

| File | What it is |
|---|---|
| `compose.yml`, `deploy.sh`, `heartbeat.sh`, `backup.sh`, `restore-test.sh` | Copies of the repo's [`deploy/`](../deploy) files. Re-copy them when they change. |
| `.env` (mode 600) | Image digest, database password, allowed logins, ntfy and Kuma URLs. Never committed. |
| `deploys.log` | One line per deploy or rollback. |
| `restore-tests.log` | One line per weekly restore test: what was restored, or why it failed. |
| `.deploy-failed` | The digest of the last build that failed its gate. It isn't retried until `:main` moves or you pass `--force`. |
| `.deploy.lock` | Held while a deploy runs, so cron runs never overlap. |

The metrics stack lives beside it in `~/stacks/observability`: a copy of
[`deploy/observability/`](../deploy/observability) plus a `.env` (mode 600) holding the
database monitoring login's password and Grafana's settings, and `secrets/ntfy_url`
(owned by the user Alertmanager runs as) with the ntfy topic alerts go to.

The user crontab runs:

```
*/2 * * * * /home/admin/stacks/jobtrack/deploy.sh 2>&1 | logger -t jobtrack-deploy
* * * * *   /home/admin/stacks/jobtrack/heartbeat.sh 2>&1 | logger -t jobtrack-heartbeat
30 3 * * *  /home/admin/stacks/jobtrack/backup.sh 2>&1 | logger -t jobtrack-backup
30 4 * * 0  /home/admin/stacks/jobtrack/restore-test.sh 2>&1 | logger -t jobtrack-restore-test
```

## Watching it

- **ntfy** (phone): every deploy, every rollback (high priority), a failed rollback
  (urgent), a database ahead of the running code (urgent), a failed backup (high priority), and the weekly restore test (low if it
  passed, high if not).
- **Uptime Kuma** (`:8443`): the *jobtrack* push monitor. `heartbeat.sh` checks `/readyz`
  from the host every minute and pushes up or down. If pushes stop, Kuma alerts anyway.
  With `JOBTRACK_MONITORING_CONTAINER` set in `.env`, it also pushes down when Prometheus
  isn't up; the message then says "jobtrack is fine, but monitoring is down".
  Kuma can't poll jobtrack itself: see the comment at the top of
  [`heartbeat.sh`](../deploy/heartbeat.sh).
- **Homepage** (`:10000`): a jobtrack tile that links to the app.
- **Grafana** (`:7443`): dashboards for the app, the Pi and Postgres.
- **Alerts** (ntfy): SLO burn rates, the api or database down, dead jobs, backups that
  stopped, a full disk, a hot Pi. What each means and what to do: [SLOs.md](SLOs.md).

## Metrics and Grafana

Prometheus scrapes the api (`api:9091`), the Pi (node_exporter) and Postgres
(postgres_exporter) every 15 seconds, all over jobtrack's internal `backend` network.
It isn't published anywhere. Grafana, on `https://<pi's tailnet name>:7443`, is how
to look at it: `tailscale serve --bg --https=7443 http://127.0.0.1:3002` (with sudo)
puts it on the tailnet. Grafana signs in whoever tailscale serve says is calling, if
that login has an account; the only account is the admin, whose login is the first of
jobtrack's `JOBTRACK_ALLOWED_LOGINS`. There's no password sign-in.

Prometheus can also be asked directly from the Pi:

```bash
cd ~/stacks/observability
docker compose ps
# Is every target being scraped?
docker compose exec prometheus wget -qO- localhost:9090/api/v1/targets | grep -o '"health":"[a-z]*"'
# Any query, e.g. the Pi's temperature:
docker compose exec prometheus wget -qO- 'localhost:9090/api/v1/query?query=node_thermal_zone_temp'
```

Setting it up from scratch (or repairing it): copy `deploy/observability/` with
`cp -r deploy/observability/. ~/stacks/observability/` and run `./setup.sh`. It's safe
to re-run. It keeps what's already in `.env` and adds what's missing: the monitoring
password, Grafana's admin login and its tailnet address. It writes `secrets/ntfy_url`
from jobtrack's `JOBTRACK_NTFY_URL`, creates or updates the `jobtrack_monitor` login
(`pg_monitor` only, at most 3 connections), gives the data directories under
`/mnt/cnimbus/jobtrack` to the users Prometheus, Alertmanager and Grafana run as, and
starts the stack.

Edited `prometheus.yml` or a rule? `make lint-ops` checks them with `promtool` and runs
the rules' unit tests; then reload with `docker compose kill --signal HUP prometheus`.
Edited `alertmanager.yml`? `make lint-ops` checks it with `amtool`; then
`docker compose restart alertmanager`. A test notification, to check the way to ntfy:

```bash
docker compose exec alertmanager amtool --alertmanager.url=http://localhost:9093 \
    alert add alertname=TestAlert severity=warning --annotation='summary="Just a test"'
```

It arrives about 30 seconds later and resolves by itself after 5 minutes.

Changing a dashboard: Grafana won't save provisioned dashboards, so edit it there,
use *Export > Export as JSON*, and replace the file in
`deploy/observability/grafana/dashboards/`. `make test` checks it; once it's copied to
the Pi, Grafana picks it up within 30 seconds.

Two things to know:

- The stack joins jobtrack's network, so it starts only while jobtrack's stack exists.
  `docker compose down` in `~/stacks/jobtrack` would have to remove the network: stop
  the observability stack first.
- node_exporter has no network-interface metrics. It runs on a Docker network, where
  `/proc/net` shows the container's network rather than the Pi's; host networking
  would fix that but also put the exporter on the Pi's interfaces.

## Common tasks

What's running, and what happened lately:

```bash
cd ~/stacks/jobtrack
docker compose ps
tail deploys.log
journalctl -t jobtrack-deploy --since today
curl -s 127.0.0.1:8090/healthz      # {"status":"ok","version":"<git sha>"}
```

Why a deploy failed: `deploy.sh` prints the last 20 lines of the migrate and api logs
into the journal before it rolls back.

```bash
journalctl -t jobtrack-deploy -n 80
```

Retry a build that was rolled back (after fixing whatever production was missing, say a
setting in `.env`):

```bash
~/stacks/jobtrack/deploy.sh --force
```

Roll back on purpose. The normal way is `git revert` on main: it goes through all three
gates and deploys like any change. To roll back *now*, pin the previous image and park
`:main` so cron doesn't redeploy it:

```bash
cd ~/stacks/jobtrack
grep -o 'sha256:[0-9a-f]*' .env      # what runs now; the previous is in deploys.log
docker buildx imagetools inspect ghcr.io/arjunshastry16/jobtrack:main --format '{{.Manifest.Digest}}' > .deploy-failed
sed -i 's|^JOBTRACK_IMAGE=.*|JOBTRACK_IMAGE=ghcr.io/arjunshastry16/jobtrack:sha-<previous>@sha256:<digest>|' .env
docker compose up -d --wait
```

The next push to main moves `:main` and deploys as normal.

Pause deploys (say, while debugging on the Pi): comment out the `deploy.sh` line with
`crontab -e`. Put it back when done.

## Backups

`backup.sh` runs at 03:30 every night. It dumps the database with `pg_dump
--format=custom` (run inside the db container, so it always matches the server),
checks that `pg_restore` can read all of it and that jobtrack's tables are in it, and saves it on the USB HDD:

```
/mnt/cnimbus/jobtrack/backups/      (mode 700: the dumps hold all of jobtrack's data)
  daily/jobtrack-<date>.dump        the 7 newest nights
  weekly/jobtrack-<date>.dump       the 4 newest weeks (hard links: no extra space
                                    while a week's dump is still a daily one too)
/mnt/cnimbus/jobtrack/textfile/jobtrack_backup.prom   metrics for node_exporter
```

Old dumps are deleted only after a new one has been checked. A failed run notifies ntfy
straight away. The metrics catch what the script can't report itself, such as cron not
running it: `BackupTooOld` fires when the last good backup is over 26 hours old, and
`BackupMissing` when there are no backup metrics at all ([SLOs.md](SLOs.md#backuptooold-backupmissing)).

```bash
~/stacks/jobtrack/backup.sh                       # a backup now (replaces today's)
ls -l /mnt/cnimbus/jobtrack/backups/*/            # what's kept
journalctl -t jobtrack-backup --since yesterday   # what the last runs said
```

The backups sit on the same disk as the database, so they cover a bad migration, a
mistaken delete or a corrupt database, but not losing the USB HDD itself. Copying them
off the Pi is the next thing to add.

**The weekly restore test.** A backup nobody has restored is a hope, so
`restore-test.sh` runs every Sunday at 04:30, an hour after that night's backup. It
restores the newest daily backup into a throwaway Postgres (production's image, no
network, data in memory, 512 MB cap), in one transaction that stops at the first error,
so foreign keys are checked as the data goes in. It then checks that jobtrack's core
tables are there and hold data, and, while production is up, that the schema version and
the list of tables match production's. The container is removed either way. The result
goes to ntfy, to `restore-tests.log` and to Prometheus; `RestoreTestFailing` fires when
no test has passed for 8 days ([SLOs.md](SLOs.md#restoretestfailing)).

```bash
~/stacks/jobtrack/restore-test.sh                          # test the newest backup now
~/stacks/jobtrack/restore-test.sh /mnt/cnimbus/jobtrack/backups/weekly/jobtrack-<date>.dump
tail ~/stacks/jobtrack/restore-tests.log
```

An empty database fails the test on purpose: an empty backup is the failure that
matters most.

First run and drill (2026-12-01): the newest backup restored in 3 seconds (966 rows in
9 tables, schema version 14, matching production; the container peaked at 77 MB) and a
low-priority "passed" arrived on ntfy. Then a copy of it cut in half: `pg_restore`
stopped at "end of file", the container was removed, and "jobtrack restore test
failed" arrived at high priority.

**Restoring.** Over the live database (stop the api so nothing writes during the
restore, and pause deploys with `crontab -e` so cron doesn't start it again):

```bash
cd ~/stacks/jobtrack
docker compose stop api
docker compose exec -T db pg_restore --username=jobtrack --dbname=jobtrack \
    --clean --if-exists --single-transaction --exit-on-error \
    < /mnt/cnimbus/jobtrack/backups/daily/jobtrack-<date>.dump
docker compose up -d --wait
```

`--single-transaction` makes it all or nothing: if anything fails, the database is left
as it was. The monitoring login (`jobtrack_monitor`) isn't in the dump, since it's a
server-wide role, and is unaffected. `make test-backup` runs this same command.

## Migrations and rollback

A rollback swaps the image, not the database: migrations that already ran stay. So every
migration has to work with the previous release too (expand, then contract):

The release's smoke test checks this: it runs the previous release on the schema the new
one made and asks it for every main page. `deploy.sh` runs a release's migrations before
it replaces the api, so for a few seconds in every deploy the old release really does
serve on the new schema.

- Add columns and tables freely; give new `NOT NULL` columns a default.
- Drop or rename in a *later* release, once nothing running uses the old shape.
- A migration that fails is rolled back by its transaction, so a release whose migration
  fails leaves the database as it was, and the api is never stopped. (With several
  migrations in one release, those before the failed one stay.)

### Undoing a migration

For the notification **"jobtrack: database is ahead of the code"**: the running release is
older than the database's schema, usually after a rollback. `/readyz` only checks that the
database answers, so look at the pages themselves, and at the api's log for
`column ... does not exist` or `relation ... does not exist`:

```bash
cd ~/stacks/jobtrack
docker compose logs --since 10m api | grep '"level":"ERROR"'
```

If everything works, the migration only added things. Leave it, and fix the release.

If pages fail, undo the migration with the image that brought it. An older image can't: it
doesn't have that migration's down step, and says `version not found`. `deploys.log` has
the failed release's tag:

```bash
cd ~/stacks/jobtrack
export JOBTRACK_IMAGE=ghcr.io/arjunshastry16/jobtrack:sha-<the failed release>
docker compose run --rm --no-deps migrate migrate status
docker compose run --rm --no-deps migrate migrate down      # undoes the newest one; repeat if it brought more
unset JOBTRACK_IMAGE
```

The down step deletes what the migration added, including anything written there since. If
the migration itself deleted data, no down step brings it back: restore last night's
[backup](#backups).

## Testing the deploy machinery

`make test-deploy` runs `deploy.sh` and `heartbeat.sh` against a throwaway stack
(project `jobtrack-deploytest`, port 8092) and a local registry, next to production
without touching it. It covers a deploy, a no-op, two kinds of rollback (and that a failed
migration never stops the api), the failed-build skip, `--force`, the lock, a revert, the
warning about a database ahead of the code, and the Kuma heartbeat.

`make test-backup` runs `backup.sh` against a throwaway database (project
`jobtrack-backuptest`) on 40 pretend nights in a row and checks what's kept, that a
backup restores over a changed database, and that a failure (database down, wrong
database, a second run at once) keeps the older backups and notifies. It then runs
`restore-test.sh`: it must pass the newest backup (and with production down), and fail,
notify and clean up for a schema or table list that no longer matches production, a
truncated backup, an empty database, another database's backup, and no backups at all.
CI runs it too.

## Bad-build drill (2026-11-18)

A rehearsal of the failure gate 3 exists for: a build that passes CI and the smoke test
but can't run in production. The first plan was a `/readyz` that always fails, but that
never reaches the Pi: the unit tests and the smoke test both require `/readyz` to answer
200. So the drill was **config drift**, the usual way a "green" build breaks production.
[#3](https://github.com/arjunshastry16/jobtrack/pull/3) made the service refuse to start
without a new setting, `JOBTRACK_DRILL_SETTING`. The tests and the smoke test set it; the
Pi's `.env` didn't.

Timeline (IST), from `journalctl -t jobtrack-deploy` and a probe of `/readyz` every second:

| Time | What happened |
|---|---|
| 23:23:52 | #3 merged; CI had passed on the PR (gate 1 can't see production's config) |
| 23:27:03 | Release: the smoke test passed (gate 2 sets the setting too), `:main` moved |
| 23:28:02 | Pi cron saw the new digest and pulled it; the old build kept serving |
| 23:28:09 | Compose replaced the api container; it exited with `JOBTRACK_DRILL_SETTING is required` |
| 23:28:11 | `compose up --wait` reported it unhealthy: gate 3 failed, `deploy.sh` rolled back |
| 23:28:15 | The previous build answered `/readyz` again |
| 23:28:17 | Rollback verified; `deploys.log` and a high-priority ntfy alert said so |
| 23:28:39 | The revert pushed to main |
| 23:32:13 | The revert deployed through all three gates; the failed marker cleared |

**Impact:** 6 seconds of failed requests. The deploy of the revert, a normal deploy, cost
1 second.

What it showed:

- **The gates work in layers.** Gates 1 and 2 passed the bad build, as designed, and gate
  3 caught it and rolled back with no one touching the Pi. The alert arrived 15 seconds
  after the deploy started.
- **Short outages slip past Uptime Kuma.** Its once-a-minute heartbeat saw nothing (the
  outage fell between 23:28:01 and 23:29:01). The deploy alert covers deploys; request
  metrics and SLOs (Phase 5) will count failed requests whatever their cause.
- **Downtime comes from replacing the container in place.** Compose stops the running
  api before the new one has to prove itself, so even a rollback costs seconds.

Follow-ups:

- Check the new image's config against production's `.env` *before* replacing the running
  container (a `jobtrack` subcommand that loads the config and exits), so config drift
  costs no downtime at all.
- At larger scale: run old and new side by side behind a proxy and switch traffic only
  once the new one is ready (blue-green). Not worth a proxy for one user on one Pi.
