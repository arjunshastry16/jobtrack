#!/usr/bin/env bash
# restore-test.sh [DUMP]: prove the newest backup can be restored, every week.
#
# Installed beside backup.sh in ~/stacks/jobtrack and run from cron, an hour after
# Sunday's backup:
#
#   30 4 * * 0 $HOME/stacks/jobtrack/restore-test.sh 2>&1 | logger -t jobtrack-restore-test
#
# A backup nobody has restored is a hope, not a backup. Each run:
#   1. starts a throwaway Postgres (the same image as production) with no network, its
#      data in memory, and capped memory, CPU and processes;
#   2. restores the newest daily backup into it (or DUMP, if given) in one transaction,
#      stopping at the first error; foreign keys are checked as they're restored;
#   3. checks what came back: jobtrack's core tables are there, they hold data, and,
#      while production is up, the schema version and the list of tables match it;
#   4. removes the container, appends a line to restore-tests.log, and writes
#      textfile/jobtrack_restore_test.prom for node_exporter (the RestoreTestFailing
#      alert fires when no test has passed for 8 days).
# A pass goes to ntfy at low priority with what was restored; a failure at high.
#
# An empty database fails on purpose: an empty backup is the failure that matters most.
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
project=$(env_get JOBTRACK_PROJECT)
container=${project:-jobtrack}-restore-test
# The tables every jobtrack database has; with production up, all of its tables are
# compared too.
core_tables="applications goose_db_version jobs"

if [ $# -gt 1 ]; then
	echo "usage: restore-test.sh [DUMP]" >&2
	exit 64
fi

notify() { # notify TITLE MESSAGE [PRIORITY]
	log "notify: $1: $2"
	[ -n "$ntfy" ] || return 0
	curl -fsS --max-time 10 -o /dev/null -H "Title: $1" -H "Priority: ${3:-default}" -H "Tags: test_tube" \
		-d "$2" "$ntfy" || log "ntfy failed"
}
record() { echo "$(date -Is) $*" >>restore-tests.log; }

step="starting"
dump=
why=
finish() {
	local rc=$?
	docker rm -f "$container" >/dev/null 2>&1 || true
	if [ "$rc" -ne 0 ]; then
		log "restore test FAILED while $step${why:+: $why}"
		record "FAILED ${dump##*/} while $step${why:+: $why}"
		notify "jobtrack restore test failed" "${dump##*/}: failed while $step${why:+: $why}. Logs: journalctl -t jobtrack-restore-test" high
	fi
}
trap finish EXIT
fail() {
	why=$1
	exit 1
}

# One test at a time: they'd share the container's name.
exec 9>>"$stack_dir/.restore-test.lock"
if ! flock -n 9; then
	log "another restore test is still running; skipping"
	trap - EXIT
	exit 0
fi

step="finding the backup"
if [ $# -eq 1 ]; then
	dump=$1
else
	files=("$backups"/daily/jobtrack-????-??-??.dump)
	[ -e "${files[0]}" ] || fail "no backups in $backups/daily"
	dump=${files[-1]}
fi
[ -r "$dump" ] || fail "can't read $dump"
start=$(date +%s)
age=$((start - $(stat -c %Y "$dump")))
log "testing $dump ($(stat -c %s "$dump") bytes, $((age / 3600))h old)"

step="starting a throwaway database"
image=$(docker compose config --images | grep -m 1 '^postgres:') || fail "no postgres image in compose.yml"
docker rm -f "$container" >/dev/null 2>&1 || true
docker run --detach --name "$container" --network none \
	--memory 512m --cpus 1 --pids-limit 200 --tmpfs /var/lib/postgresql:size=1g \
	--log-opt max-size=10m --log-opt max-file=1 \
	--env POSTGRES_USER=jobtrack --env POSTGRES_DB=jobtrack \
	--env POSTGRES_PASSWORD="$(head -c 18 /dev/urandom | base64)" \
	"$image" postgres -c shared_buffers=64MB -c fsync=off >/dev/null
# Over TCP: during first-time setup a socket-only temporary server answers first.
for _ in $(seq 120); do
	docker exec "$container" pg_isready -q -h 127.0.0.1 -U jobtrack -d jobtrack 2>/dev/null && break
	sleep 0.5
done
docker exec "$container" pg_isready -q -h 127.0.0.1 -U jobtrack -d jobtrack || fail "it didn't start within a minute"

step="restoring"
docker exec -i "$container" pg_restore --username=jobtrack --dbname=jobtrack \
	--exit-on-error --single-transaction <"$dump"

step="checking what was restored"
q() { docker exec "$container" psql -X -A -t -q -v ON_ERROR_STOP=1 -U jobtrack -d jobtrack -c "$1"; }
tables_sql="SELECT string_agg(tablename, ' ' ORDER BY tablename) FROM pg_tables WHERE schemaname = 'public'"
version_sql="SELECT max(version_id) FROM goose_db_version WHERE is_applied"
tables=$(q "$tables_sql")
for t in $core_tables; do
	[[ " $tables " == *" $t "* ]] || fail "no table $t (restored tables: ${tables:-none})"
done
version=$(q "$version_sql")
# Rows in every table but goose's own, each counted with count(*).
counts=$(q "SELECT string_agg(format('%s=%s', tablename, (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM public.%I', tablename), false, true, '')))[1]::text), ' ' ORDER BY tablename) FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'goose_db_version'")
rows=0
for c in $counts; do rows=$((rows + ${c#*=})); done
[ "$rows" -gt 0 ] || fail "every table is empty ($counts)"

step="comparing with production"
prod() { docker compose exec -T db psql -X -A -t -q -U jobtrack -d jobtrack -c "$1" 2>/dev/null; }
if prod_version=$(prod "$version_sql") && prod_tables=$(prod "$tables_sql"); then
	[ "$version" = "$prod_version" ] || fail "schema version $version, production has $prod_version"
	[ "$tables" = "$prod_tables" ] || fail "tables differ from production's: restored [$tables], production [$prod_tables]"
	compared="matches production"
else
	log "production's database isn't answering; not compared with it"
	compared="production not compared (down)"
fi

step="writing the results"
docker rm -f "$container" >/dev/null
now=$(date +%s)
summary="${dump##*/}: $rows rows ($counts), schema version $version, $compared, $((now - start))s"
log "restore test passed: $summary"
record "ok $summary"
metrics=$textfile/.jobtrack_restore_test.prom.$$
cat >"$metrics" <<EOF
# HELP jobtrack_restore_test_last_success_timestamp_seconds When a backup last restored and passed its checks.
# TYPE jobtrack_restore_test_last_success_timestamp_seconds gauge
jobtrack_restore_test_last_success_timestamp_seconds $now
# HELP jobtrack_restore_test_last_duration_seconds How long the last passing restore test took.
# TYPE jobtrack_restore_test_last_duration_seconds gauge
jobtrack_restore_test_last_duration_seconds $((now - start))
# HELP jobtrack_restore_test_backup_age_seconds How old the backup was when it was tested.
# TYPE jobtrack_restore_test_backup_age_seconds gauge
jobtrack_restore_test_backup_age_seconds $age
# HELP jobtrack_restore_test_rows Rows restored, in all tables but goose_db_version.
# TYPE jobtrack_restore_test_rows gauge
jobtrack_restore_test_rows $rows
EOF
chmod 644 "$metrics"
mv -f "$metrics" "$textfile/jobtrack_restore_test.prom"
notify "jobtrack restore test passed" "$summary" low
