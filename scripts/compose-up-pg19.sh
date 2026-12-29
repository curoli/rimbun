#!/bin/sh
# Default PostgreSQL 19 startup gate. Never manages or writes legacy volumes.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
die() { printf '%s\n' "$*" >&2; exit 1; }
# Restrict forwarded arguments to ordinary up flags and known services.
# Project/file selectors belong in COMPOSE_PROJECT_NAME/COMPOSE_FILE, so
# exactly the same resolved configuration is validated and then started.
mode=full
selected=0
for arg in "$@"; do
  case "$arg" in
    -d|--detach|--wait|--build|--no-build|--force-recreate) ;;
    postgres)
      if [ "$selected" = 0 ] && [ "$arg" = postgres ]; then mode=db-only
      else mode=full
      fi
      selected=$((selected + 1))
      ;;
    *) die 'Unsupported startup argument; set Compose project/files via environment and use ordinary up flags.' ;;
  esac
done
# Use normal Compose file and .env discovery exactly as subsequent lifecycle
# commands do. Explicit COMPOSE_FILE overrides still undergo layout checks.
# Resolve the exact project and mounts that Compose itself will use, without
# printing the environment (which may contain credentials).
config=$(PG19_PREFLIGHT_OK=0 docker compose --project-directory "$root" config --format json) ||
  die 'Could not resolve Compose configuration.'
project=$(printf '%s' "$config" | python3 -c '
import json, sys, re
c = json.load(sys.stdin)
p = c["name"]
if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*-pg19", p):
    raise SystemExit("PG19 Compose project must end in -pg19 (use the old project name plus -pg19)")
legacy_project = p[:-len("-pg19")]
v = c["volumes"]
s = c["services"]
def check_no_shadow(service):
    if any(s[service].get(key) for key in ("tmpfs", "volumes_from", "configs", "secrets", "devices")):
        raise SystemExit("Unsupported additional storage override: " + service)
def check_mount(service, key, dest):
    check_no_shadow(service)
    mounts = s[service].get("volumes", [])
    matches = [m for m in mounts if m.get("target") == dest]
    if len(matches) != 1 or matches[0].get("type") != "volume" or matches[0].get("source") != key:
        raise SystemExit("Unexpected Compose mount: " + service)
    vol = v[key]
    if (vol.get("name") != p + "_" + key or vol.get("external") or
            vol.get("driver") not in (None, "local") or vol.get("driver_opts")):
        raise SystemExit("Unexpected external, aliased or renamed volume: " + key)
    if matches[0].get("read_only") or matches[0].get("volume", {}).get("subpath"):
        raise SystemExit("Unexpected read-only or subpath mount: " + service)
pg = s["postgres"]
if pg.get("image") != "postgres:19":
    raise SystemExit("Unexpected PostgreSQL image")
if pg.get("environment", {}).get("PGDATA") not in (None, "/var/lib/postgresql/19/docker"):
    raise SystemExit("Unexpected PGDATA override")
if any(pg.get("environment", {}).get(key) for key in ("POSTGRES_INITDB_ARGS", "POSTGRES_INITDB_WALDIR")):
    raise SystemExit("Unexpected PostgreSQL initialization/storage override")
if pg.get("entrypoint") is not None or pg.get("command") is not None:
    raise SystemExit("Unexpected PostgreSQL startup command override")
ports = pg.get("ports", [])
if (len(ports) != 1 or ports[0].get("host_ip") != "127.0.0.1" or
        ports[0].get("target") != 5432 or ports[0].get("protocol", "tcp") != "tcp" or
        not str(ports[0].get("published", "")).isdigit() or
        not 0 < int(ports[0]["published"]) <= 65535 or pg.get("network_mode")):
    raise SystemExit("Unexpected PostgreSQL endpoint: publish a single loopback TCP port")
check_mount("postgres", "postgres19-data", "/var/lib/postgresql")
if len(s["postgres"].get("volumes", [])) != 1:
    raise SystemExit("Unexpected additional PostgreSQL mount")
legacy_keys = {"postgres-data", "postgres18-data"}
legacy_names = {project + "_" + key for project in (legacy_project, p) for key in legacy_keys}
if legacy_keys.intersection(v) or any(x.get("name") in legacy_names for x in v.values()):
    raise SystemExit("Legacy volumes must not be managed by the PG19 project")
def require_dependency(service, name, condition):
    dependency = s[service].get("depends_on", {}).get(name, {})
    if dependency.get("condition") != condition or not dependency.get("required", True):
        raise SystemExit("Missing required startup dependency: " + service + " -> " + name)
require_dependency("postgres", "pg19-preflight", "service_completed_successfully")

print(p)
') || die 'Unsupported Compose layout; review custom deployment before startup.'
unset config
legacy_project=${project%-pg19}
# Compose implementations may remove all volumes labeled with the selected
# project on down -v, even if not listed in the current file. Never reuse the
# old project identity itself. Refuse unknown volumes in the new namespace.
# A failed Docker query is not the same as an absent volume.
volumes=$(docker volume ls --format '{{.Name}}') || die 'Cannot inspect Docker volumes safely.'
exists() { printf '%s\n' "$volumes" | grep -Fxq -- "$1"; }
target_db_volume="${project}_postgres19-data"
if exists "${project}_postgres-data" || exists "${project}_postgres18-data"; then
  die 'The PG19 project namespace already contains a legacy volume; choose the old project name plus a new -pg19 suffix.'
fi
owned=$(docker volume ls --filter "label=com.docker.compose.project=$project" --format '{{.Name}}') || die 'Cannot inspect Docker project volumes safely.'
# Docker volume names cannot contain whitespace.
for name in $owned; do
  [ "$name" = "$target_db_volume" ] || die 'The PG19 project namespace already owns unexpected storage; review the project identity before startup.'
done
if exists "$target_db_volume"; then
  identity=$(docker volume inspect --format '{{index .Labels "com.docker.compose.project"}} {{index .Labels "com.docker.compose.volume"}}' "$target_db_volume") || die 'Could not verify PG19 target ownership.'
  [ "$identity" = "$project postgres19-data" ] || die 'Unexpected PG19 target volume ownership; prepare it with the PG19 Compose project.'
fi
local_volume() {
  info=$(docker volume inspect --format '{{.Driver}} {{json .Options}}' "$1") || return 1
  case "$info" in
    'local null'|'local {}') ;;
    *) return 1 ;;
  esac
}
probe() {
  volume=$1; mode=$2
  if ! exists "$volume"; then printf '%s\n' absent; return; fi
  local_volume "$volume" || return 1
  # The legacy is mounted read-only into a networkless utility, never into
  # PostgreSQL itself or the application. No source file contents are logged.
  docker run --rm --network none --read-only --security-opt no-new-privileges \
    --cap-drop ALL --cap-add DAC_OVERRIDE \
    --mount "type=volume,source=$volume,target=/probe,readonly,volume-nocopy" \
    --entrypoint /bin/sh postgres:19 -ec '
      if [ "$1" = version19 ]; then
        if [ -r /probe/19/docker/PG_VERSION ] &&
           [ "$(cat /probe/19/docker/PG_VERSION)" = 19 ] &&
           [ -s /probe/19/docker/global/pg_control ]; then
          printf "%s\n" ready
        else
          entry=$(find /probe -mindepth 1 -maxdepth 1 -print -quit)
          if [ -n "$entry" ]; then printf "%s\n" invalid; else printf "%s\n" empty; fi
        fi
      elif [ "$1" = nonempty ]; then
        entry=$(find /probe -mindepth 1 -maxdepth 1 -print -quit)
        if [ -n "$entry" ]; then printf "%s\n" populated; else printf "%s\n" empty; fi
      else
        exit 2
      fi
    ' sh "$mode"
}
# Inspect both prior volume conventions in the distinct old project. Neither
# volume is owned by current Compose; fail closed if inspection is unavailable.
legacy17=$(probe "${legacy_project}_postgres-data" nonempty) || die 'Could not safely inspect legacy PG17 database volume.'
legacy18=$(probe "${legacy_project}_postgres18-data" nonempty) || die 'Could not safely inspect legacy PG18 database volume.'
for legacy in "$legacy17" "$legacy18"; do
  case "$legacy" in absent|empty|populated) ;; *) die 'Unexpected legacy volume inspection result.' ;; esac
done
target=$(probe "$target_db_volume" version19) || die 'Could not safely inspect PG19 target volume.'
case "$target" in
  absent|empty|ready) ;;
  *) die 'Existing PG19 target is nonempty but is not an initialized PostgreSQL 19 cluster.' ;;
esac

if [ "$legacy17" = populated ] || [ "$legacy18" = populated ]; then
  [ "${PG19_LEGACY_MIGRATION_CONFIRMED:-0}" = 1 ] ||
    die 'Legacy data detected. PostgreSQL 19 start refused. See docs/postgres19-upgrade.md; preserve the old volumes and restore/verify the new target first.'
  [ "$target" = ready ] || die 'Migration confirmation requires an already initialized PG19 target. See the migration runbook.'
fi
# Internal startup marker, intentionally not a persistent setting or security
# boundary. The explicit migration confirmation must be supplied by the operator.
exec env PG19_PREFLIGHT_OK=1 docker compose --project-directory "$root" up "$@"
