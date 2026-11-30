# ADR 002: Commit asynchronously, because the USB hard disk naps

- **Status:** accepted
- **Date:** 2026-12-01

## Context

The load test (step 6.1, [perf.md](../perf.md)) found that creating an application had a
long tail: p95 330–537 ms and up to about 1 second, while every other request stayed
under 50 ms. Looking into it (step 6.2):

- **Postgres's wait events**, sampled every 50 ms during a baseline run, showed only
  `IO/WalSync`: backends waiting for the write-ahead log to reach the disk. There were
  no lock waits, and the CPU was almost idle.
- **The gap before a write decides it.** Single writes after a pause of 2 seconds or
  less took at most 33 ms (16 tries). After 3 seconds or more, 13 of 24 took 100–760 ms.
  A create is the first write of its page view, after a quiet spell; the transition and
  note right after it find the disk awake.
- **It's the drive, not the USB link.** USB autosuspend is off for the enclosure and the
  link has never suspended. The drive (a Seagate Expansion HDD) has its own power-saving
  idle states. The enclosure's USB bridge rejects the ATA commands that read or change
  them (`smartctl` fails with every device type), so they can't be turned off from the Pi.

Every commit waits for its WAL to be flushed to that disk, so whoever writes first after
a few quiet seconds waits for it to wake up. With one person using jobtrack, that is
nearly every write they make.

## Options

1. **`synchronous_commit = off`.** A commit returns once its WAL is handed to the
   operating system; Postgres's WAL writer flushes it moments later. Waking the disk
   moves off the request path. The cost: if the Pi loses power or the OS crashes, the
   last commits not yet flushed (at most 3 × `wal_writer_delay`, about 0.6 seconds' worth)
   are lost. The database is never corrupted or inconsistent: it recovers to a slightly
   earlier point. If only Postgres crashes, nothing is lost, since the OS still has the
   WAL.
2. **Keep the disk awake:** a small container writes and fsyncs a file on the disk every
   second, so it never naps. Durable, and Nextcloud would benefit too, but it works
   around the drive's firmware from outside, keeps the disk busy forever, and is one more
   thing to run and monitor.
3. **The WAL on the SD card.** Faster to wake, but every write in the system would then
   wear the SD card, which this project keeps for the OS only.
4. **Change nothing.** Writes stay correct, just slow at times. Up to a second on a click
   is noticeable, and the latency SLO counts it.

## Decision

Option 1. `deploy/compose.yml` starts Postgres with `-c synchronous_commit=off`.

For this data, the trade is clearly worth it. What's at risk is the last fraction of a
second of edits before a power cut, and in a one-person job tracker that's at most the
last click, which the person will notice is missing and redo. In return, every write
stops waiting for a spinning disk at all.

## Consequences

- Writes return in about 2 ms instead of about 15 ms, and the wake-up stalls leave the
  request path (perf.md has before and after).
- A power cut or OS crash can lose up to about 0.6 seconds of saved changes. The UI will
  have said they were saved.
- Unaffected: consistency (the database always recovers to a valid point), the nightly
  backups and their restore tests, and replication (there is none).
- The setting is the server's default, so it covers migrations and the job queue too.
  A future write that must survive a power cut can still ask for it in its own
  transaction: `SET LOCAL synchronous_commit = on`.
- To undo: remove the flag from `deploy/compose.yml` and recreate the db container.
