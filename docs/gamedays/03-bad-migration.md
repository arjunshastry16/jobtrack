# Game day 3: a bad migration

- **Date:** 2026-12-24, 20:57–21:18 IST. Run A in production, planned; run B rehearsed
  beside it on a throwaway stack with a copy of production's data.
- **What was done:** two migrations that pass CI and the smoke test. **A** adds a unique
  constraint that production's rows break. **B** renames a column, and its release then
  fails the health gate.
- **Impact:** A cost production about 3 seconds of failed requests, and the revert's
  ordinary deploy about 2 more. No data changed. B never touched production.
- **Result:** A failed safely, by itself. B didn't: `deploy.sh` reported "rolled back,
  serving" with the postings page answering 500, and nothing would have said otherwise.
  Fixed in the same commit as this write-up. Getting ready for the drill also turned up
  something worse than either: Prometheus had been down for 9 days.

## Why

A rollback swaps the image, not the database. The rule that makes that safe (every
migration must work with the previous release too, in [deploy.md](../deploy.md#migrations-and-rollback))
was written down but not checked by anything. And CI and the smoke test only ever migrate
an empty database, so neither can see a migration that production's data breaks.

## What we expected

1. Both migrations pass CI and the smoke test.
2. A fails in production, its transaction rolls back, and `deploy.sh` puts the previous
   image back within seconds and notifies the phone.
3. B migrates, fails its gate, and is rolled back to code that can't read the new schema.
   `/readyz` only pings the database, so it stays green.

## How it was run

First, both on a throwaway stack: the real `deploy.sh` and `compose.yml`, a local
registry, and the night's backup restored into its own Postgres. Its watches were
disabled so the copy wouldn't fetch from the real job boards. A probe asked for `/readyz`
and `GET /api/v1/postings` four times a second.

Then A in production, through the real pipeline: a fresh backup, a push to main
(4683719), and nobody touching the Pi. A probe asked for `/readyz` every second and a
page of postings every 5. B's outcome was clear from the rehearsal, and in production it
would have broken a page for minutes to show the same thing.

## Timeline (IST)

**A, in production:** `UNIQUE (watch_id, title, location)` on `postings`. Boards list the
same opening under several ids, so 38 combinations were already there more than once.

| Time | What happened |
|---|---|
| 21:02:20 | The migration pushed to main. |
| 21:04:53 | CI passed, all 5 jobs. |
| 21:07:03 | Release passed: built, smoke-tested on arm64, tagged `:main`. |
| 21:08:02 | The Pi saw the new digest and pulled it. |
| 21:08:24 | Compose stopped the api, then the migration failed: `could not create unique index "postings_watch_title_location_key" (SQLSTATE 23505)`. First failed probe. |
| 21:08:28 | Previous image back and verified; `deploys.log` says so. **3 failed probes.** |
| 21:08:29 | **"jobtrack deploy failed"** on the phone, high priority. |
| 21:08:48 | The revert (e49f2ff) pushed. |
| 21:14:16 | The revert deployed; the failed marker cleared. 2 failed probes, as for any deploy. |

Afterwards: schema still at 14, no constraint left behind, every row in place.

**B, on the throwaway stack:** `postings.location` renamed to `place`, in an image that
listens on the wrong port.

| Step | `deploy.sh` said | `/readyz` | Postings |
|---|---|---|---|
| The bad release | "rolled back to sha-1111111, **which is serving**" | 200 | **500** |
| Next cron run | nothing | 200 | **500** |
| A good release after it | "Healthy and serving" | 200 | **500** |
| `migrate down`, by hand, with the bad image | | 200 | 200 |

The api's log had the reason: `column p.location does not exist`.

## What we found

**What worked:**

- **A migration that fails leaves nothing behind.** Goose runs each one in a transaction,
  and Postgres can roll back schema changes.
- **The rollback needed nobody**, took 4 seconds, and the phone knew a second later. The
  failed digest wasn't tried again.

**What didn't:**

1. **A rollback could leave the site broken and call it healthy.** The old code came back
   on the new schema; the gate looks at `/readyz`, which was fine. A good release later
   didn't help, since the rename stayed, and it cleared the failed marker, the last trace
   of the problem. **Fixed twice.** Before release, the smoke test now also runs the
   *previous* release on the schema the new one made, and asks it for every main page: B
   now stops there, on postings, and never becomes `:main`. On the Pi, after every deploy
   and rollback `deploy.sh` compares the database's schema version with the newest one
   the running image has, and if the database is ahead, sends an urgent notification
   saying pages may fail and where to read what to do.
2. **A failed migration took the api down for nothing.** Compose stops the old api before
   it runs the migration. **Fixed:** `deploy.sh` migrates first, with the old api still
   serving, which is safe because migrations have to suit the previous release anyway.
   The same rehearsal afterwards: A fails with no failed probe at all.
3. **Prometheus had been down since the Pi lost power on 15 December, and nothing said
   so.** Docker started every other container after the reboot and not this one, with no
   error in its log or Docker's; why isn't known. For 9 days no alert rule was evaluated.
   Kuma's heartbeat, deploys, backups and restore tests kept working and notifying, but
   disk, temperature, SLOs, dead jobs and stopped backups were unwatched. It was a listed
   gap in [SLOs.md](../SLOs.md#what-isnt-covered). Starting the container was enough; its data was
   intact. **Fixed:** `heartbeat.sh` now also checks that the Prometheus container is up,
   and reports to Kuma, which doesn't depend on Prometheus, if it isn't.
4. **The DeadJobs runbook was wrong.** It said a deleted board fetch waits for tomorrow's
   sync. Deleting the job also frees its once-a-day key, so the next hourly sync queues it
   again. Corrected.

## Changes

- `scripts/smoke-image.sh`: a previous image to run on the new schema;
  `.github/workflows/release.yml` passes it the current `:main`. Checked with B's image:
  the old smoke test passes it, the new one fails on postings.
- `deploy/deploy.sh`: migrates before replacing the api; `schema_ahead` and its
  notification; a failed migration is reported as one.
- `deploy/heartbeat.sh`: `JOBTRACK_MONITORING_CONTAINER`.
- `scripts/test-deploy.sh`: the api isn't replaced when a migration fails; the schema
  warning after a rollback and after a good deploy, and none otherwise; the heartbeat with
  monitoring down.
- `docs/deploy.md`: "Undoing a migration", with the command the rehearsal used.

## Follow-ups

- **The previous-release check reads pages; it doesn't run background jobs.** A migration
  that breaks only the old release's board sync or reminders would still pass. The urgent
  notification is the backstop.
- **Nothing tries a migration on production's data before production does.** A failure now
  costs no downtime, but one that is slow, or holds a lock, on real data would still be
  found there. The weekly restore test could apply the pending migrations to its copy.
