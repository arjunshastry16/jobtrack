#!/usr/bin/env bash
# run.sh PROFILE [BASE_URL]: run the k6 load test (loadtest/jobtrack.js) in Docker.
#
#   loadtest/run.sh smoke https://<pi's tailnet name>:9443
#   loadtest/run.sh baseline https://<pi's tailnet name>:9443
#   loadtest/run.sh stress https://<pi's tailnet name>:9443
#
# PROFILE is smoke, baseline or stress (see jobtrack.js). BASE_URL defaults to
# $BASE_URL. Through tailscale serve the caller's Tailscale login is added by serve, so
# nothing else is needed; calling the api directly needs LOGIN=<an allowed login>.
# The summary prints at the end and is saved to loadtest/results/PROFILE-summary.json.
#
# Host networking, so the tailnet name resolves as it does for this machine. k6 is
# capped at 1 CPU and 512 MB: on the Pi it shares the machine with what it's testing.
set -euo pipefail

k6_image=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276
here=$(cd "$(dirname "$0")" && pwd)
profile=${1:?usage: run.sh smoke|baseline|stress [BASE_URL]}
base=${2:-${BASE_URL:?give BASE_URL, e.g. https://<pi>:9443}}

mkdir -p "$here/results"
exec docker run --rm --network host --cpus 1 --memory 512m \
	--user "$(id -u):$(id -g)" \
	--volume "$here:/scripts:ro" --volume "$here/results:/results" \
	--env PROFILE="$profile" --env BASE_URL="$base" \
	--env LOGIN="${LOGIN:-}" --env FIXTURES="${FIXTURES:-150}" \
	"$k6_image" run --quiet /scripts/jobtrack.js
