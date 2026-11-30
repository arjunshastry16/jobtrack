#!/usr/bin/env bash
# test-backup.sh
#
# Tests deploy/backup.sh against a throwaway database: the db service of the production
# deploy/compose.yml, as project jobtrack-backuptest with its data in a temporary
# directory, beside production and without touching it. It pretends to run the backup
# on 40 days in a row (JOBTRACK_BACKUP_DATE), then checks what was kept, that a backup
# restores, and that failures leave the older backups alone and notify a stand-in for
# ntfy.
#
# Needs Docker, curl, flock and python3. Everything it creates is removed on exit.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
project=jobtrack-backuptest
ntfy_port=5557
postgres_image=postgres:18.7-alpine3.24
work=$(mktemp -d)
stack=$work/stack
data=$work/data
backups=$data/backups
mkdir -p "$stack" "$data"
ntfy_pid=

cleanup() {
	[ -z "$ntfy_pid" ] || kill "$ntfy_pid" 2>/dev/null || true
	(cd "$stack" && docker compose down --volumes --remove-orphans >/dev/null 2>&1) || true
	# Postgres made its files as its own user; remove them as root, inside a container.
	docker run --rm -v "$data:/data" "$postgres_image" rm -rf /data/postgres >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap cleanup EXIT

failures=0
pass() { echo "  ok: $*"; }
fail() {
	echo "  FAIL: $*"
	failures=$((failures + 1))
}
check() { # check DESCRIPTION COMMAND...
	local what=$1
	shift
	if "$@"; then pass "$what"; else fail "$what"; fi
}

cp "$repo_root/deploy/compose.yml" "$repo_root/deploy/backup.sh" "$stack/"
cat >"$stack/.env" <<EOF
JOBTRACK_PROJECT=$project
JOBTRACK_DATA_DIR=$data
JOBTRACK_DB_PASSWORD=backuptest
JOBTRACK_ALLOWED_LOGINS=test@example
JOBTRACK_IMAGE=unused
JOBTRACK_NTFY_URL=http://127.0.0.1:$ntfy_port/backups
EOF
chmod 600 "$stack/.env"
cd "$stack"

# A stand-in for ntfy: answers 200 and writes down each message's title and priority.
ntfy_log=$work/ntfy.log
: >"$ntfy_log"
python3 - "$ntfy_port" "$ntfy_log" <<'PY' &
import http.server, sys
port, log = int(sys.argv[1]), sys.argv[2]
class Ntfy(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(log, "a") as f:
            f.write(f"{self.headers.get('Title')} | {self.headers.get('Priority')}\n")
        self.send_response(200)
        self.end_headers()
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", port), Ntfy).serve_forever()
PY
ntfy_pid=$!
for _ in $(seq 30); do
	curl -fsS -o /dev/null "http://127.0.0.1:$ntfy_port/" 2>/dev/null && break
	sleep 0.2
done

echo "starting a throwaway database"
docker compose up -d --wait db >/dev/null 2>&1
psql() { docker compose exec -T db psql -q -U jobtrack -d "${db:-jobtrack}" -v ON_ERROR_STOP=1 "$@"; }
# Stand-ins for the tables backup.sh looks for, with one row to find after a restore.
psql <<'SQL'
CREATE TABLE goose_db_version (id serial PRIMARY KEY, version_id bigint NOT NULL);
CREATE TABLE jobs (id bigserial PRIMARY KEY, kind text NOT NULL);
CREATE TABLE applications (id bigserial PRIMARY KEY, role text NOT NULL);
INSERT INTO applications (role) VALUES ('Site Reliability Engineer');
SQL

backup() { # backup DATE: run backup.sh as if today were DATE
	set +e
	out=$(JOBTRACK_BACKUP_DATE=$1 ./backup.sh 2>&1)
	rc=$?
	set -e
}
names() { # the backups in DIR, oldest first, each followed by a space
	local f out=
	for f in "$1"/jobtrack-*.dump; do [ -e "$f" ] && out+="${f##*/} "; done
	echo "$out"
}
count() { set -- "$1"/jobtrack-*.dump && if [ -e "$1" ]; then echo $#; else echo 0; fi; }
oldest() { set -- "$1"/jobtrack-*.dump && echo "$1"; }
metric() { sed -n "s/^$1 //p" "$data/textfile/jobtrack_backup.prom"; }

echo "1. first backup"
backup 2026-01-01
check "exit 0" [ "$rc" = 0 ]
check "daily backup saved" [ -s "$backups/daily/jobtrack-2026-01-01.dump" ]
check "and kept as the first weekly one" [ "$(names "$backups/weekly")" = "jobtrack-2026-01-01.dump " ]
check "weekly is a hard link, not a copy" [ "$(stat -c %i "$backups/weekly/jobtrack-2026-01-01.dump")" = "$(stat -c %i "$backups/daily/jobtrack-2026-01-01.dump")" ]
check "backups readable by their owner only" [ "$(stat -c %a "$backups" "$backups/daily" "$backups/daily/jobtrack-2026-01-01.dump" | tr '\n' ' ')" = "700 700 600 " ]
check "metrics readable by node_exporter" [ "$(stat -c %a "$data/textfile/jobtrack_backup.prom")" = 644 ]
check "metrics: size matches the file" [ "$(metric jobtrack_backup_last_size_bytes)" = "$(stat -c %s "$backups/daily/jobtrack-2026-01-01.dump")" ]
check "metrics: success time is now" [ $(($(date +%s) - $(metric jobtrack_backup_last_success_timestamp_seconds))) -lt 60 ]
check "nothing sent to ntfy" [ ! -s "$ntfy_log" ]

echo "2. forty nights in a row"
for i in $(seq 1 39); do
	backup "$(date -ud "2026-01-01 + $i days" +%F)"
	[ "$rc" = 0 ] || break
done
check "every run exit 0" [ "$rc" = 0 ]
check "7 newest daily kept" [ "$(names "$backups/daily")" = "jobtrack-2026-02-03.dump jobtrack-2026-02-04.dump jobtrack-2026-02-05.dump jobtrack-2026-02-06.dump jobtrack-2026-02-07.dump jobtrack-2026-02-08.dump jobtrack-2026-02-09.dump " ]
check "4 newest weekly kept, 7 days apart" [ "$(names "$backups/weekly")" = "jobtrack-2026-01-15.dump jobtrack-2026-01-22.dump jobtrack-2026-01-29.dump jobtrack-2026-02-05.dump " ]
check "metrics: file counts" [ "$(metric 'jobtrack_backup_files{kind="daily"}') $(metric 'jobtrack_backup_files{kind="weekly"}')" = "7 4" ]
check "no temporary files left" [ -z "$(find "$backups" "$data/textfile" -name '.*' -type f ! -name .lock)" ]

echo "3. a missed week: the next run is weekly"
backup 2026-02-20
check "exit 0" [ "$rc" = 0 ]
check "2026-02-20 kept as weekly" [ -e "$backups/weekly/jobtrack-2026-02-20.dump" ]
check "still 7 daily, 4 weekly" [ "$(count "$backups/daily") $(count "$backups/weekly")" = "7 4" ]

echo "4. the same day again replaces that day's backup"
before=$(stat -c %i "$backups/daily/jobtrack-2026-02-20.dump")
backup 2026-02-20
check "exit 0" [ "$rc" = 0 ]
check "a new file" [ "$(stat -c %i "$backups/daily/jobtrack-2026-02-20.dump")" != "$before" ]
check "still 7 daily, 4 weekly" [ "$(count "$backups/daily") $(count "$backups/weekly")" = "7 4" ]

echo "5. the oldest weekly backup restores over a changed database (as docs/deploy.md says)"
psql -c "INSERT INTO applications (role) VALUES ('added after the backup')"
psql -c 'CREATE TABLE jobs_extra (id int)'
docker compose exec -T db pg_restore --username=jobtrack --dbname=jobtrack \
	--clean --if-exists --single-transaction --exit-on-error \
	<"$(oldest "$backups/weekly")"
check "back to the backup's one row" [ "$(psql -Atc "SELECT count(*) || ' ' || min(role) FROM applications")" = "1 Site Reliability Engineer" ]
psql -c 'DROP TABLE jobs_extra'

snapshot() { (cd "$backups" && find . -name 'jobtrack-*' -printf '%p %i %s\n' | sort; cat "$data/textfile/jobtrack_backup.prom"); }

echo "6. the database is down"
saved=$(snapshot)
docker compose stop db >/dev/null 2>&1
backup 2026-02-21
check "exit non-zero" [ "$rc" != 0 ]
check "no backup for that day" [ ! -e "$backups/daily/jobtrack-2026-02-21.dump" ]
check "older backups and metrics untouched" [ "$(snapshot)" = "$saved" ]
check "no temporary files left" [ -z "$(find "$backups" "$data/textfile" -name '.*' -type f ! -name .lock)" ]
check "ntfy told, high priority" [ "$(tail -n 1 "$ntfy_log")" = "jobtrack backup failed | high" ]
docker compose start db >/dev/null 2>&1
docker compose up -d --wait db >/dev/null 2>&1

echo "7. the wrong database (no jobtrack tables)"
psql -c 'DROP TABLE applications'
: >"$ntfy_log"
backup 2026-02-21
check "exit non-zero" [ "$rc" != 0 ]
check "says why" grep -q "no table applications" <<<"$out"
check "older backups and metrics untouched" [ "$(snapshot)" = "$saved" ]
check "ntfy told" [ "$(cat "$ntfy_log")" = "jobtrack backup failed | high" ]

echo "8. one backup at a time"
: >"$ntfy_log"
exec 8>"$backups/.lock"
flock 8
backup 2026-02-22
exec 8>&-
check "exit 0" [ "$rc" = 0 ]
check "says it skipped" grep -q "another backup is still running" <<<"$out"
check "nothing saved, nothing sent" [ ! -e "$backups/daily/jobtrack-2026-02-22.dump" ] && [ ! -s "$ntfy_log" ]

echo "9. a bad date"
backup 22-02-2026
check "exit 64" [ "$rc" = 64 ]
check "nothing sent to ntfy" [ ! -s "$ntfy_log" ]

if [ "$failures" -gt 0 ]; then
	echo "FAIL: $failures check(s) failed; last backup output:"
	echo "$out"
	exit 1
fi
echo "PASS: all backup scenarios"
