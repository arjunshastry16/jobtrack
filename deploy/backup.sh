#!/usr/bin/env bash
# backup.sh: nightly backup of jobtrack's database to the USB HDD.
#
# Installed beside compose.yml and .env in ~/stacks/jobtrack and run from cron:
#
#   30 3 * * * $HOME/stacks/jobtrack/backup.sh 2>&1 | logger -t jobtrack-backup
#
# Each run:
#   1. dumps the database with pg_dump --format=custom, run inside the db container (so
#      pg_dump always matches the server's version), into a temporary file;
#   2. checks the dump: pg_restore can read all of it, and jobtrack's tables are in it;
#   3. renames it to backups/daily/jobtrack-<date>.dump (a second run on the same day
#      replaces that day's), and hard-links it into backups/weekly/ when the newest weekly
#      backup is 7 or more days old;
#   4. keeps the 7 newest daily and 4 newest weekly backups and deletes older ones;
#   5. writes textfile/jobtrack_backup.prom, which node_exporter serves to Prometheus:
#      the BackupTooOld and BackupMissing alerts fire when backups stop, even if this
#      script never runs at all.
# Old backups are only deleted after a new one has been checked. A failure goes to ntfy
# (JOBTRACK_NTFY_URL in .env) and leaves everything as it was.
#
# Backups hold all of jobtrack's data, so backups/ is readable by its owner only.
#
# JOBTRACK_BACKUP_DATE=YYYY-MM-DD pretends today is that date (for scripts/test-backup.sh).
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin
umask 077

stack_dir=${JOBTRACK_STACK_DIR:-$(cd "$(dirname "$0")" && pwd)}
cd "$stack_dir"

log() { echo "$(date -Is) $*"; }
env_get() { sed -n "s/^$1=//p" .env | tail -n 1; }

data_dir=$(env_get JOBTRACK_DATA_DIR)
data_dir=${data_dir:-/mnt/cnimbus/jobtrack}
backups=$data_dir/backups
textfile=$data_dir/textfile
ntfy=$(env_get JOBTRACK_NTFY_URL)
today=${JOBTRACK_BACKUP_DATE:-$(date +%F)}
keep_daily=7
keep_weekly=4

if [[ ! $today =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
	echo "JOBTRACK_BACKUP_DATE must be YYYY-MM-DD, got: $today" >&2
	exit 64
fi

notify() { # notify TITLE MESSAGE [PRIORITY]
	log "notify: $1: $2"
	[ -n "$ntfy" ] || return 0
	curl -fsS --max-time 10 -o /dev/null -H "Title: $1" -H "Priority: ${3:-default}" -H "Tags: floppy_disk" \
		-d "$2" "$ntfy" || log "ntfy failed"
}

step="starting"
partial=
finish() {
	local rc=$?
	[ -z "$partial" ] || rm -f "$partial"
	if [ "$rc" -ne 0 ]; then
		log "backup FAILED while $step"
		notify "jobtrack backup failed" "While $step. Older backups are untouched. Logs: journalctl -t jobtrack-backup" high
	fi
}
trap finish EXIT

# make_dir DIR MODE: create DIR, owned by whoever runs this. The data directory on the
# HDD belongs to root (Docker made it), so if a plain mkdir isn't allowed, a container
# from the db service makes it instead.
make_dir() {
	[ -d "$1" ] && return 0
	if ! mkdir -p "$1" 2>/dev/null; then
		docker compose run --rm --no-deps --user 0 --entrypoint sh --volume "$data_dir:/data" db \
			-c "mkdir -p '/data/${1#"$data_dir"/}' && chown $(id -u):$(id -g) '/data/${1#"$data_dir"/}'"
	fi
	chmod "$2" "$1"
}
step="creating the backup directories"
make_dir "$backups" 700
make_dir "$backups/daily" 700
make_dir "$backups/weekly" 700
make_dir "$textfile" 755

# One backup at a time.
exec 9>"$backups/.lock"
if ! flock -n 9; then
	log "another backup is still running; skipping"
	trap - EXIT
	exit 0
fi

start=$(date +%s)
name=jobtrack-$today.dump
partial=$backups/daily/.$name.partial

step="dumping the database"
docker compose exec -T db pg_dump --username=jobtrack --dbname=jobtrack --format=custom >"$partial"

step="checking the dump"
# Every block read and decompressed: --list alone reads only the table of contents,
# which pg_dump writes first, so it would pass a dump cut off part-way.
docker compose exec -T db pg_restore --file=/dev/null --exit-on-error <"$partial"
toc=$(docker compose exec -T db pg_restore --list <"$partial")
for table in applications jobs goose_db_version; do
	if ! grep -qE "TABLE public $table " <<<"$toc"; then
		log "the dump has no table $table; is this jobtrack's database?"
		exit 1
	fi
done
size=$(stat -c %s "$partial")

step="saving the dump"
sync "$partial"
mv -f "$partial" "$backups/daily/$name"
partial=
sync "$backups/daily"
log "saved $backups/daily/$name ($size bytes)"

# newest DIR: the newest backup's name in DIR (names sort by date), or nothing.
newest() {
	local files=("$1"/jobtrack-????-??-??.dump)
	[ -e "${files[0]}" ] && basename "${files[-1]}"
}
step="making the weekly backup"
last_weekly=$(newest "$backups/weekly" || true)
if [ -z "$last_weekly" ]; then
	days_since=7
else
	last_date=${last_weekly#jobtrack-}
	last_date=${last_date%.dump}
	days_since=$((($(date -ud "$today" +%s) - $(date -ud "$last_date" +%s)) / 86400))
fi
if [ "$days_since" -ge 7 ]; then
	ln -f "$backups/daily/$name" "$backups/weekly/$name"
	log "kept $name as a weekly backup too"
fi

# prune DIR KEEP: delete all but the KEEP newest backups in DIR.
prune() {
	local files=("$1"/jobtrack-????-??-??.dump) n
	[ -e "${files[0]}" ] || return 0
	n=$((${#files[@]} - $2))
	if [ "$n" -gt 0 ]; then
		log "deleting old backups: ${files[*]:0:n}"
		rm -f -- "${files[@]:0:n}"
	fi
}
step="deleting old backups"
prune "$backups/daily" "$keep_daily"
prune "$backups/weekly" "$keep_weekly"

step="writing the metrics"
count() { local files=("$1"/jobtrack-????-??-??.dump) && [ -e "${files[0]}" ] && echo "${#files[@]}" || echo 0; }
now=$(date +%s)
metrics=$textfile/.jobtrack_backup.prom.$$
cat >"$metrics" <<EOF
# HELP jobtrack_backup_last_success_timestamp_seconds When the last checked backup was saved.
# TYPE jobtrack_backup_last_success_timestamp_seconds gauge
jobtrack_backup_last_success_timestamp_seconds $now
# HELP jobtrack_backup_last_size_bytes Size of the last backup.
# TYPE jobtrack_backup_last_size_bytes gauge
jobtrack_backup_last_size_bytes $size
# HELP jobtrack_backup_last_duration_seconds How long the last backup took, checks included.
# TYPE jobtrack_backup_last_duration_seconds gauge
jobtrack_backup_last_duration_seconds $((now - start))
# HELP jobtrack_backup_files Backups kept, by kind.
# TYPE jobtrack_backup_files gauge
jobtrack_backup_files{kind="daily"} $(count "$backups/daily")
jobtrack_backup_files{kind="weekly"} $(count "$backups/weekly")
EOF
chmod 644 "$metrics"
# Renamed into place, so node_exporter never reads half a file.
mv -f "$metrics" "$textfile/jobtrack_backup.prom"
log "backup done in $((now - start))s"
