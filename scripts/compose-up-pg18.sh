#!/bin/sh
# Default PostgreSQL 18 startup gate. Never manages or writes legacy volumes.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
die() { printf '%s\n' "$*" >&2; exit 1; }
# Use an explicit base file unless the operator supplied Compose files.
# Custom files must resolve to the same protected, project-scoped volume layout.
: "${COMPOSE_FILE:=$root/docker-compose.yml}"
export COMPOSE_FILE
# Resolve the exact project and mounts that Compose itself will use, without
# printing the environment (which may contain credentials).
config=$(PG18_PREFLIGHT_OK=0 docker compose --project-directory "$root" config --format json) ||
  die 'Could not resolve Compose configuration.'
project=$(printf '%s' "$config" | python3 -c '
import json, sys, re
c = json.load(sys.stdin)
p = c["name"]
if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", p):
    raise SystemExit("Unexpected Compose project name")
v = c["volumes"]
s = c["services"]
def check_mount(service, key, dest):
    mounts = s[service].get("volumes", [])
    matches = [m for m in mounts if m.get("target") == dest]
    if len(matches) != 1 or matches[0].get("type") != "volume" or matches[0].get("source") != key:
        raise SystemExit("Unexpected Compose mount: " + service)
    if v[key].get("name") != p + "_" + key or v[key].get("external"):
        raise SystemExit("Unexpected external or renamed volume: " + key)
if s["postgres"].get("image") != "postgres:18":
    raise SystemExit("Unexpected PostgreSQL image")
check_mount("postgres", "postgres18-data", "/var/lib/postgresql")
if len(s["postgres"].get("volumes", [])) != 1:
    raise SystemExit("Unexpected additional PostgreSQL mount")
legacy_names = {p + "_postgres-data"}
if "postgres-data" in v or any(x.get("name") in legacy_names for x in v.values()):
    raise SystemExit("Legacy volumes must not be managed by the PG18 project")
if s["postgres"].get("depends_on", {}).get("pg18-preflight", {}).get("condition") != "service_completed_successfully":
    raise SystemExit("Missing PG18 startup gate")

print(p)
') || die 'Unsupported Compose layout; review custom deployment before startup.'
unset config
# A failed Docker query is not the same as an absent volume.
volumes=$(docker volume ls --format '{{.Name}}') || die 'Cannot inspect Docker volumes safely.'
exists() { printf '%s\n' "$volumes" | grep -Fxq -- "$1"; }
probe() {
  volume=$1; mode=$2
  if ! exists "$volume"; then printf '%s\n' absent; return; fi
  driver=$(docker volume inspect --format '{{.Driver}}' "$volume") || return 1
  [ "$driver" = local ] || return 1
  # The legacy is mounted read-only into a networkless utility, never into
  # PostgreSQL itself or the application. No source file contents are logged.
  docker run --rm --network none --read-only --security-opt no-new-privileges \
    --cap-drop ALL --cap-add DAC_OVERRIDE \
    --mount "type=volume,source=$volume,target=/probe,readonly,volume-nocopy" \
    --entrypoint /bin/sh postgres:18 -ec '
      if [ "$1" = version18 ]; then
        if [ -r /probe/18/docker/PG_VERSION ] &&
           [ "$(cat /probe/18/docker/PG_VERSION)" = 18 ]; then
          printf "%s\n" ready
        else
          printf "%s\n" not-ready
        fi
      elif [ "$1" = nonempty ]; then
        entry=$(find /probe -mindepth 1 -maxdepth 1 -print -quit)
        if [ -n "$entry" ]; then printf "%s\n" populated; else printf "%s\n" empty; fi
      else
        exit 2
      fi
    ' sh "$mode"
}
legacy_db=$(probe "${project}_postgres-data" nonempty) || die 'Could not safely inspect legacy database volume.'

if [ "$legacy_db" = populated ]; then
  [ "${PG18_LEGACY_MIGRATION_CONFIRMED:-0}" = 1 ] ||
    die 'Legacy data detected. PostgreSQL 18 start refused. See docs/postgres18-upgrade.md; preserve the old volumes and restore/verify the new target first.'
  target=$(probe "${project}_postgres18-data" version18) || die 'Could not verify PG18 target volume.'
  [ "$target" = ready ] || die 'Migration confirmation requires an already initialized PG18 target. See the migration runbook.'

fi
# Internal startup marker, intentionally not a persistent setting or security
# boundary. The explicit migration confirmation must be supplied by the operator.
exec env PG18_PREFLIGHT_OK=1 docker compose --project-directory "$root" up "$@"
