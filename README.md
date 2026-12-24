# jobtrack

[![CI](https://github.com/arjunshastry16/jobtrack/actions/workflows/ci.yml/badge.svg)](https://github.com/arjunshastry16/jobtrack/actions/workflows/ci.yml)

A self-hosted job-search tracker, written in Go and run like a production service on a
Raspberry Pi 5: automatic deploys that roll themselves back, SLOs with burn-rate alerts,
backups that are restored every week to prove they work, load tests, and planned failures
with a postmortem for each.

![The board: applications in columns by stage](docs/images/board.png)

*(Screenshots show invented companies.)*

## What it does

- Tracks companies, applications and every stage change (applied → screening →
  interviewing → offer) on a drag-and-drop board
- Sends follow-up reminders to your phone when an application goes quiet
- Watches company job boards (Greenhouse, Lever, Ashby, SmartRecruiters, Workday) every
  night and collects new postings that match
- Shows funnel stats: response rate, how many reach each stage, time spent in each

| Postings inbox | Stats |
|---|---|
| ![New postings that matched, with a Save to wishlist button](docs/images/postings.png) | ![Funnel and time in each stage](docs/images/stats.png) |

## How it runs

```mermaid
flowchart LR
    you["Phone / laptop"] -->|"HTTPS, tailnet only"| serve["tailscale serve<br/>adds the caller's login"]
    dev["git push"] --> ci["GitHub Actions<br/>CI, arm64 image, smoke test"]
    ci --> ghcr[("GHCR :main")]

    subgraph pi["Raspberry Pi 5"]
        serve --> api["jobtrack api, one Go binary<br/>REST API + React app<br/>job workers, scheduler"]
        api <--> db[("Postgres<br/>data + job queue")]
        cron["cron: deploy.sh<br/>every 2 min"] -->|"migrate, replace,<br/>check, or roll back"| api
        prom["Prometheus"] -->|scrapes| api
        prom --> graf["Grafana"]
        prom --> am["Alertmanager"]
        kuma["Uptime Kuma"]
        hb["cron: heartbeat.sh<br/>every minute"] --> kuma
    end

    ghcr -->|"pulled, never pushed"| cron
    api -->|"nightly, politely"| boards["Company job boards"]
    am --> ntfy["ntfy → phone"]
    api -->|reminders| ntfy
    cron -->|"every deploy"| ntfy
    kuma --> ntfy
```

- **Backend:** Go (`net/http`, `pgx`, `sqlc`, `goose`), Postgres, and a job queue in
  Postgres (`FOR UPDATE SKIP LOCKED`) with leases, retries and a dead-letter state
- **Frontend:** React + TypeScript, typed from the OpenAPI spec, embedded in the Go binary
- **Delivery:** GitHub Actions → arm64 image on GHCR → the Pi pulls it, checks it, and
  rolls back by itself if it isn't healthy
- **Operations:** Prometheus, Grafana and Alertmanager; SLOs with burn-rate alerts;
  nightly backups and a weekly automated restore test

It shares the Pi with Nextcloud and other services, so every container has memory, CPU and
process limits.

### In numbers

All measured on the Pi, in production unless it says otherwise:

| | |
|---|---|
| Latency, page views from the UI | p95 4 ms at 13 requests a second; was 15 ms before [tuning](docs/perf.md) |
| Highest load tested | 210 requests a second for a minute, none failed |
| Memory in use | api about 15 MB, Postgres about 50 MB |
| Push to live | about 6 minutes, by itself |
| Failed deploy | detected and rolled back in [4 seconds](docs/gamedays/03-bad-migration.md) |
| Database outage | alert on the phone in [6 seconds](docs/gamedays/01-database-down.md); recovered 1.5 s after the database |

## Job boards

Postings come from the public JSON APIs that companies' applicant tracking systems publish:
Greenhouse, Lever, Ashby and SmartRecruiters. A watch names the company's id on the board,
e.g. `stripe`.

**Workday is unofficial.** It has no public jobs API, so jobtrack reads the JSON that a
company's public careers page loads in the browser. A Workday watch is set up by pasting the
careers-page URL, filtered first (e.g. to one country) because those filters are kept. The
client is deliberately slow and polite:

- one request at a time, 5 s apart
- it backs off when asked (HTTP 429 / `Retry-After`), and a fetch still refused, or
  answered with a bot check page, tries again an hour later
- it runs only in the nightly sync
- it refuses unfiltered sites with more than 800 postings
- nothing tries to get past bot protection

It may stop working whenever Workday changes its site.

Not supported: LinkedIn and Naukri. Their terms forbid scraping, so those applications are
entered by hand.

## Production on the Pi

[`deploy/compose.yml`](deploy/compose.yml) runs in `~/stacks/jobtrack` next to a private
`.env` (template: [`deploy/.env.example`](deploy/.env.example)):

| Service | What it does | Cap |
|---|---|---|
| `db` | Postgres 18. Data on the USB HDD; on an internal network with no internet access. | 256 MB, 1 CPU |
| `migrate` | `jobtrack migrate up`, once the database is healthy | 64 MB |
| `api` | Starts only if migrate succeeded. Published on `127.0.0.1:8090` only. | 128 MB, 1 CPU |

All containers have read-only filesystems, drop all Linux capabilities, and keep at most
30 MB of logs. `tailscale serve --https=9443` puts the app on the tailnet and adds the
caller's login. The image is pinned by digest in `.env`.

### Deploys

The Pi pulls; nothing pushes to it, so CI never holds credentials for it.
[`deploy/deploy.sh`](deploy/deploy.sh) runs from cron every 2 minutes and asks GHCR
which digest `:main` points at. If that differs from `.env`, it:

1. pulls the image and pins it in `.env`;
2. runs the new migrations while the old API keeps serving, so one that fails costs no
   downtime;
3. runs `docker compose up -d --wait`, so the new API must turn healthy;
4. checks from the host, on the published port, that `/readyz` answers 200 from the new
   image.

If any of that fails, it puts the previous image back, brings it up, and checks it the
same way. Every deploy and rollback goes to ntfy and `deploys.log`. A rollback doesn't undo
migrations, so if the database ends up on a newer schema than the running image knows, it
says so, urgently.

A failed digest isn't retried every 2 minutes: the next push is tried as normal, and
`deploy.sh --force` retries the failed one. A lock stops runs from overlapping, and only
the current and previous images are kept.

[`scripts/test-deploy.sh`](scripts/test-deploy.sh) (`make test-deploy`) runs `deploy.sh`
against a throwaway stack and a local registry. It checks:

- a deploy, and a no-op when nothing changed;
- a rollback from a build whose migrations fail, without the running API stopping;
- a rollback from a build that is healthy inside its container but unreachable on the
  published port;
- the warning when the database is ahead of the code;
- that a failed build is skipped, `--force`, the lock, and a revert.

Uptime Kuma watches the app through [`deploy/heartbeat.sh`](deploy/heartbeat.sh), which
pushes the result of `/readyz`, and whether Prometheus is up, every minute. The runbook, covering the three gates a
commit passes, day-to-day commands, rolling back by hand, migration rules and the
bad-build drill, is [`docs/deploy.md`](docs/deploy.md).

## API

REST + JSON under `/api/v1`, described in [`docs/openapi.yaml`](docs/openapi.yaml) (also served at
`/api/v1/openapi.yaml`). Tests keep the spec honest: it must be valid OpenAPI, list exactly the
routes the server registers, and every response produced by the integration tests is validated
against it.

| Resource | Endpoints |
|---|---|
| Companies | `GET/POST /companies`, `GET/PUT/DELETE /companies/{id}` |
| Applications | `GET/POST /applications` (filters, cursor pagination), `GET/PUT/DELETE /applications/{id}` |
| Stage changes | `POST /applications/{id}/transitions`, `GET /applications/{id}/timeline` |
| Contacts | `GET/POST /contacts`, `GET/PUT/DELETE /contacts/{id}`, `PUT/DELETE /applications/{id}/contacts/{contact_id}` |
| Notes | `GET/POST /applications/{id}/notes`, `PUT/DELETE /notes/{id}` |
| Job-board watches | `GET/POST /watches`, `GET/PUT/DELETE /watches/{id}` |
| Postings inbox | `GET /postings` (by watch or company, cursor pagination; matches from the nightly board sync), `POST /postings/{id}/application` (save to the wishlist; idempotent) |
| Stats | `GET /stats` (counts by stage, funnel, response rate, median/p90 days in each stage, where applications end; all SQL over the stage history) |
| Health | `GET /healthz` (liveness), `GET /readyz` (database reachable) |

### Access

The app is only reachable over my tailnet. It listens on `127.0.0.1` behind
`tailscale serve`, which passes each caller's Tailscale login in a header. A
middleware lets in only logins on an allowlist (`JOBTRACK_ALLOWED_LOGINS`):

- **No login:** 401. The request didn't come through serve, or came from a tagged
  device.
- **Any other login:** 403.
- **Health probes:** stay open.

It fails closed: the server won't start without an allowlist. Why this rather than
passwords or OIDC, and what it trusts, is in
[ADR 001](docs/adr/001-tailscale-identity-auth.md).

## Metrics

With `JOBTRACK_METRICS_ADDR` set, the service serves Prometheus metrics at `GET /metrics`
on that address. It's a separate listener: tailscale serve never exposes it, and it needs
no login. Defined in [`internal/metrics`](internal/metrics/metrics.go):

| Metric | What it measures |
|---|---|
| `jobtrack_http_requests_total{route,code}` | Requests answered, by route pattern (e.g. `GET /api/v1/companies/{id}`) and status |
| `jobtrack_http_request_duration_seconds{route}` | Response time; has a bucket edge at the 300 ms latency target |
| `jobtrack_jobs{kind,state}` | The job queue's size, read from Postgres at each scrape |
| `jobtrack_jobs_oldest_due_seconds{kind}` | How long the longest-waiting due job has waited |
| `jobtrack_jobs_processed_total{kind,outcome}`, `jobtrack_job_duration_seconds{kind}` | Background job runs: done, retry, dead, lease lost |
| `jobtrack_job_leases_expired_total{kind}` | Jobs recovered from a worker that died mid-job |
| `jobtrack_board_fetches_total{board,outcome}`, `jobtrack_board_fetch_duration_seconds{board}` | Job board fetches: ok, not found, rate limited, blocked, error |
| `jobtrack_postings_new_total{board}` | Postings stored for the first time |
| `jobtrack_build_info{version,goversion}` | Which build is running |

Plus the Go runtime's and the process's standard metrics (`go_*`, `process_*`). Labels
are kept low-cardinality: routes are patterns, never raw paths, and no label holds a
company or anything personal.

### Collecting them

On the Pi, [`deploy/observability`](deploy/observability) runs in `~/stacks/observability`,
with no internet access:

| Service | What it does | Cap |
|---|---|---|
| `prometheus` | Prometheus 3.13 LTS. Scrapes everything every 15 s and evaluates the alert rules; keeps 31 days or 2 GB, on the USB HDD. | 300 MB, 1 CPU |
| `node-exporter` | The Pi: CPU, memory, disks, temperature. Reads `/proc`, `/sys` and `/` read-only. | 64 MB |
| `postgres-exporter` | The database, through `jobtrack_monitor`: a login with `pg_monitor` only, so it reads statistics but no data. | 64 MB |
| `grafana` | Grafana 13, with the data source and dashboards provisioned from git. On the tailnet at `:7443`. | 384 MB, 1 CPU |
| `alertmanager` | Sends Prometheus's alerts to ntfy. Its own network reaches only Prometheus and the internet. | 64 MB |

Prometheus and the exporters sit on jobtrack's internal network, with no published ports;
the api's metrics listener is on `api:9091` there, never on the host. Grafana is the one
that takes outside input, so it can reach Prometheus and nothing else. It signs people in
the same way as the app: it trusts the Tailscale login from `tailscale serve`, and only
the allowlisted login has an account. [`setup.sh`](deploy/observability/setup.sh) does
the first-time setup; [docs/deploy.md](docs/deploy.md#metrics-and-grafana) has the details.

### Dashboards

Three, in [`deploy/observability/grafana/dashboards`](deploy/observability/grafana/dashboards):

- **jobtrack:** request rate, 5xx share and p95 against the 300 ms target, response
  time by route; the job queue, job runs and run time; job board fetches and new
  postings; the process's memory against its limit.
- **Pi (vertex):** CPU, load, memory, temperature, disk space, disk activity.
- **Postgres:** connections, transactions, rows, cache hit ratio, table sizes, dead rows.

They're read-only in Grafana: git is their source. A test
([`dashboards_test.go`](internal/metrics/dashboards_test.go)) checks each one's layout
and data source, and fails if a panel uses a jobtrack metric the code doesn't export.

## Backups

[`deploy/backup.sh`](deploy/backup.sh) runs nightly from cron: `pg_dump` from inside the
db container to the USB HDD, read back in full by `pg_restore` before anything older is
deleted. It keeps 7 daily and 4 weekly dumps, notifies ntfy when a run fails, and leaves
metrics for node_exporter so Prometheus alerts when backups stop, even if the script
never runs. Every Sunday [`deploy/restore-test.sh`](deploy/restore-test.sh) restores the
newest backup into a throwaway Postgres with no network and checks it against
production: the tables, the schema version, and that there's data. `make test-backup`
runs both against a throwaway database (40 pretend nights, a restore, and every failure
case it should catch). Details: [docs/deploy.md](docs/deploy.md#backups).

## SLOs and alerts

[docs/SLOs.md](docs/SLOs.md) sets three objectives and says what to do for every alert:

- **Availability:** 99.5% of requests don't fail with a 5xx, over 30 days.
- **Latency:** 95% of requests are answered within 300 ms.
- **Reminders:** each one starts within 10 minutes of being due.

The SLO alerts are multiwindow, multi-burn-rate alerts (from Google's SRE workbook): they
fire on how fast the month's error budget is being spent, not on single errors. Alongside
them, alerts cover the api being down, dead and stuck jobs, backups that stopped or don't
restore, Postgres, and the Pi (disk, temperature, memory). Every rule has unit tests
([`rules/*.test.yml`](deploy/observability/rules)) run by `promtool` in CI: the outage
they should page for, the blip they shouldn't, when they clear. Alertmanager sends what
fires to ntfy on my phone.

## Performance

[`loadtest/`](loadtest) is a k6 test of the page views the web UI makes, run against
production through the tailnet (`make loadtest PROFILE=smoke|baseline|stress`). Its
fixtures go under one test company that's deleted afterwards. The first runs found
writes waiting on the USB hard disk, which naps after a few idle seconds and took up to
a second to wake. With asynchronous commit ([ADR 002](docs/adr/002-asynchronous-commit.md))
p95 dropped from 15 ms to 4 ms, creating an application from 537 ms to 4 ms, and up to
80 page views a second (210 requests a second) nothing failed and p95 stayed near 4 ms.
Results, method and before/after: [docs/perf.md](docs/perf.md).

## Game days

Planned failures in production, each with a postmortem in [`docs/gamedays/`](docs/gamedays)
and what it changed:

1. [**The database goes down**](docs/gamedays/01-database-down.md): Postgres stopped for
   6 minutes. Pages failed within 30 ms, the phone had an alert in 6 seconds, and the
   api recovered by itself 1.5 seconds after Postgres was back, losing nothing. It found
   a job worker flooding its log and an alert sending a false all-clear mid-outage; both
   fixed.
2. [**The api is killed mid-job**](docs/gamedays/02-worker-killed.md): SIGKILL while a
   board fetch was inside its database transaction. The transaction rolled back whole,
   and the job ran again once its lease ran out, storing nothing twice. It found a
   bot-check page using up a fetch's retries in 25 seconds, and a killed client's query
   holding its locks in Postgres; both fixed.
3. [**A bad migration**](docs/gamedays/03-bad-migration.md): one that passed CI but broke
   on production's data was rolled back in 4 seconds with nobody involved. A rehearsal of a
   nastier one, a renamed column, showed a rollback reporting success with a page broken;
   the release now tests the previous version on the new schema. It also turned up
   Prometheus, down unnoticed for 9 days since a power cut; Uptime Kuma now watches it.

## What I'd change at scale

This is sized for one person and one small machine. What would have to change, roughly in
the order it would hurt:

- **One Pi is one point of failure.** The database, its backups, the monitoring and the app
  share a board, a disk and a power supply. First, copy the backups off the Pi; then a
  managed Postgres with point-in-time recovery, and monitoring that lives somewhere else.
- **A deploy costs a second or two of downtime,** because Compose stops the old API before
  starting the new one. Two replicas behind a load balancer, replaced one at a time, would
  remove that. The schema rule it needs (each migration works with the previous release) is
  already kept and tested.
- **The API and the job workers share a process.** With more traffic I'd run them
  separately (same binary, another command), so a heavy board sync can't slow a page and
  each can be scaled alone. The queue is ready: `SKIP LOCKED` lets any number of workers
  share it. The per-board rate limits aren't, since they live in one process's memory.
- **The job queue is a Postgres table.** That's right here: a job is saved in the same
  transaction as the data it's about, with nothing else to run. At thousands of jobs a second
  the polling and dead rows would become the bottleneck, and a dedicated queue worth its cost.
- **Access is one allowlist of Tailscale logins,** and every row belongs to whoever is
  allowed in. More users means real accounts (OIDC) and an owner on every row.
- **Availability is measured on very little traffic,** so one failed request moves it a lot.
  With real users the same SLOs would mean more; at this size, counting minutes of downtime
  would be fairer.

## Development

Requires Go 1.27+, Docker, [golangci-lint](https://golangci-lint.run/) v2, and Node 22.12+
for the frontend.

```sh
cp .env.example .env
make dev          # start Postgres (Docker), apply migrations, run the API on 127.0.0.1:8091
make test         # unit + integration tests (integration tests use the dev Postgres)
make lint         # run linters
make web-install  # frontend dependencies (exact locked versions, no install scripts)
make web-dev      # frontend on 127.0.0.1:5173, proxying API calls to :8091
make web-test     # frontend unit tests (Vitest)
make build        # bin/jobtrack: one binary serving the API and the web app
make image        # the container image (jobtrack:local)
make lint-ops     # lint the GitHub workflows, shell scripts and production compose file
make test-deploy  # test the deploy script, rollbacks included, on a throwaway stack
make help         # list all tasks
```

The frontend (`web/`, React + TypeScript + Vite) calls the API through a client typed
from `docs/openapi.yaml` (`make web-generate`), so using an endpoint or field the API
doesn't have is a compile error. CI fails if the generated types are out of date.

`make build` embeds the built frontend in the Go binary (`go:embed`, behind the `webui`
build tag), so production is a single file: API calls go to `/api/v1/…`, and every other
path is the app, routed in the browser. Without the tag (plain `go build`/`go test`),
nothing needs Node.

### Container image

The [`Dockerfile`](Dockerfile) builds the same single binary into a `distroless/static`
image: about 26 MB, no shell, running as a non-root user. The build stages run on the
builder's own platform and Go cross-compiles, so an x86_64 CI runner builds the Pi's arm64
image without emulation. Base images are pinned by digest and kept current by Dependabot.

```sh
docker run IMAGE                  # serve on :8090 (JOBTRACK_ALLOWED_LOGINS is required)
docker run IMAGE migrate up       # apply migrations (needs only JOBTRACK_DATABASE_URL)
docker run IMAGE healthcheck      # exit 0 if the server is ready: the image's HEALTHCHECK
```

### Releases

Every commit on main that passes CI is released by
[`release.yml`](.github/workflows/release.yml):

1. **Build:** the arm64 image is built on an x86_64 runner and pushed to GHCR as
   `ghcr.io/arjunshastry16/jobtrack:sha-<commit>`, with build provenance and an SBOM
   attached.
2. **Smoke test:** on an arm64 runner, [`scripts/smoke-image.sh`](scripts/smoke-image.sh)
   starts that exact image (by digest) against a throwaway Postgres. It checks:
   - migrations apply and the server becomes ready;
   - the login check returns 401 and 403;
   - a company can be created and listed;
   - the web app is embedded;
   - SIGTERM shuts it down cleanly;
   - the previous release still serves every main page on the new schema, which is what a
     rollback would leave.
3. **Promote:** only then does `:main` move to it. The Pi deploys `:main`, so it only ever
   gets an image that passed CI and actually started.

The smoke test runs the same way locally: `make image && scripts/smoke-image.sh jobtrack:local`.

## License

[MIT](LICENSE)
