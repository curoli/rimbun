#!/usr/bin/env bash
# Disposable PostgreSQL startup-guard integration test; never uses existing data.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
suffix=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
(
 export COMPOSE_DISABLE_ENV_FILE=1
 legacy_project="pg19-guard-rimbun-$suffix"
 project="${legacy_project}-pg19"
 export COMPOSE_PROJECT_NAME="$project"
 unset PG18_PREFLIGHT_OK PG18_LEGACY_MIGRATION_CONFIRMED PG19_PREFLIGHT_OK PG19_LEGACY_MIGRATION_CONFIRMED COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES
 legacy17="${legacy_project}_postgres-data"
 legacy18="${legacy_project}_postgres18-data"
 collision="${project}_postgres18-data"
 target="${project}_postgres19-data"
 source="${project}-source18"
 file=docker-compose.yml
 # Use a test-only loopback port so no shared application endpoint is touched.
 cat > "$root/port.yaml" <<'YAML'
services:
  postgres:
    ports: !override
      - "127.0.0.1:55492:5432"
YAML
 export COMPOSE_FILE="$PWD/$file:$root/port.yaml"
 C=(docker compose --env-file /dev/null -p "$project")
 existing_containers=$(docker ps -aq --filter label=com.docker.compose.project="$project")
 existing_source=$(docker ps -aq --filter name="^/${source}$")
 existing_volumes=$(docker volume ls -q --filter name="^$legacy_project")
 existing_legacy_containers=$(docker ps -aq --filter label=com.docker.compose.project="$legacy_project")
 existing_networks=$(docker network ls -q --filter label=com.docker.compose.project="$project")
 existing_legacy_networks=$(docker network ls -q --filter label=com.docker.compose.project="$legacy_project")
 test -z "$existing_containers$existing_source$existing_legacy_containers$existing_volumes$existing_networks$existing_legacy_networks"
 owned_fixture() {
  [ "$(docker volume inspect --format '{{index .Labels "com.fiverays.pg19-fixture"}}' "$1")" = "$project" ]
 }
 remove_source() {
  local ids
  ids=$(docker ps -aq --filter name="^/${source}$") || return 1
  if [ -n "$ids" ]; then
   [ "$(docker inspect --format '{{index .Config.Labels "com.fiverays.pg19-fixture"}}' "$source")" = "$project" ] || return 1
   docker rm -f "$source" >/dev/null || return 1
  fi
 }
 down_current(){
  # Only remove the current target bearing its test project label. A failed
  # inventory is fatal. Neither source volume is part of the Compose file.
  local names
  names=$(docker volume ls -q --filter name="^$legacy_project") || return 1
  if printf '%s\n' "$names" | grep -Fxq "$collision"; then
   owned_fixture "$collision" || return 1
   docker volume rm "$collision" >/dev/null || return 1
  fi
  local owned
  owned=$(docker volume ls -q --filter "label=com.docker.compose.project=$project") || return 1
  for v in $owned; do [ "$v" = "$target" ] || return 1; done
  if printf '%s\n' "$names" | grep -Fxq "$target"; then
   [ "$(docker volume inspect --format '{{index .Labels "com.docker.compose.project"}}' "$target")" = "$project" ] || return 1
  fi
  "${C[@]}" down -v >/dev/null 2>&1 || return 1
 }
 cleanup(){
  remove_source || return 1
  down_current || return 1
  local names
  names=$(docker volume ls -q --filter name="^$legacy_project") || return 1
  for v in "$legacy17" "$legacy18"; do
   if printf '%s\n' "$names" | grep -Fxq "$v"; then
    owned_fixture "$v" || return 1
    docker volume rm "$v" >/dev/null || return 1
   fi
  done
 }
 trap cleanup EXIT
 guard=./scripts/compose-up-pg19.sh
 refused() {
  local logfile="$1" message="$2"
  shift 2
  if "$@" >"$root/$logfile.log" 2>&1; then echo "FAIL: $logfile unexpectedly accepted" >&2; exit 1; fi
  grep -q "$message" "$root/$logfile.log"
 }
 no_target() {
  test -z "$(docker volume ls -q --filter name="^$target$")"
  test -z "$("${C[@]}" ps -q --status running postgres)"
 }
 # Old explicitly PG18 profile references and project-changing args fail closed.
 refused retired-helper 'PG18 startup helper is retired' ./scripts/compose-up-pg18.sh -d postgres
 refused unsafe-args 'Unsupported startup argument' "$guard" -p "$project" -d postgres
 refused old-project 'PG19 Compose project must end in -pg19' env COMPOSE_PROJECT_NAME="$legacy_project" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
services:
  postgres:
    environment:
      PGDATA: /var/lib/postgresql/alternate
YAML
 refused unsafe-pgdata 'Unexpected PGDATA override' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
services:
  postgres:
    image: postgres:18
YAML
 refused unsafe-image 'Unexpected PostgreSQL image' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
services:
  postgres:
    ports: !override
      - "0.0.0.0:55492:5432"
YAML
 refused unsafe-endpoint 'Unexpected PostgreSQL endpoint' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
services:
  postgres:
    depends_on:
      pg19-preflight:
        condition: service_completed_successfully
        required: false
YAML
 refused unsafe-optional 'Missing required startup dependency' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
services:
  postgres:
    command: ["postgres", "-D", "/var/lib/postgresql/alternate"]
YAML
 refused unsafe-command 'Unexpected PostgreSQL startup command override' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
services:
  postgres:
    tmpfs:
      - /var/lib/postgresql/19/docker
YAML
 refused unsafe-shadow 'Unsupported additional storage override' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 cat > "$root/unsafe.yaml" <<'YAML'
volumes:
  postgres19-data:
    driver_opts:
      type: none
      o: bind
      device: /synthetic-forbidden
YAML
 refused unsafe-target 'Unexpected external, aliased or renamed volume' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 # An override may not alias either old volume back into the new project.
 for legacy in "$legacy17" "$legacy18"; do
  cat > "$root/unsafe.yaml" <<YAML
services:
  pg19-preflight:
    volumes:
      - legacy-alias:/legacy:ro
volumes:
  legacy-alias:
    name: $legacy
YAML
  refused unsafe-legacy 'Legacy volumes must not be managed' env COMPOSE_FILE="$COMPOSE_FILE:$root/unsafe.yaml" "$guard" -d postgres
 done
 no_target
 # A collision in the NEW project namespace must be refused even with an
 # otherwise fresh source. This test must never delete such a user volume.
 docker volume create --label com.fiverays.pg19-fixture="$project" --label com.docker.compose.project="$project" --label com.docker.compose.volume=postgres18-data "$collision" >/dev/null
 refused namespace-collision 'PG19 project namespace already contains a legacy volume' "$guard" -d postgres
 owned_fixture "$collision"
 docker volume rm "$collision" >/dev/null
 no_target
 # Clean default must refuse unguarded direct invocation.
 if "${C[@]}" up -d --wait postgres >"$root/direct.log" 2>&1; then echo 'FAIL direct startup bypassed preflight'; exit 1; fi
 test -z "$("${C[@]}" ps -q --status running postgres)"
 # Guarded fresh startup, real TCP readiness, exact version/path and persistence.
 "$guard" -d --wait postgres
 sql(){ "${C[@]}" exec -T -e PGPASSWORD=postgres postgres psql -X -h 127.0.0.1 -U postgres -d rimbun -v ON_ERROR_STOP=1 "$@"; }
 test "$(sql -Atc "SELECT current_setting('server_version_num')::int / 10000")" = 19
 test "$(sql -Atc 'SHOW data_directory')" = /var/lib/postgresql/19/docker
 sql -c 'CREATE TABLE synthetic(v int); INSERT INTO synthetic VALUES (19);'
 "$guard" -d --wait --force-recreate postgres
 test "$(sql -Atc 'TABLE synthetic')" = 19
 down_current
 # Even without legacy volumes, nonempty invalid target data must not start.
 docker volume create --label com.docker.compose.project="$project" --label com.docker.compose.volume=postgres19-data "$target" >/dev/null
 docker run --rm --network none --mount "type=volume,source=$target,target=/fixture" --entrypoint sh postgres:19 -ec 'mkdir -p /fixture/19/docker; printf 18 >/fixture/19/docker/PG_VERSION'
 refused invalid-target 'nonempty but is not an initialized PostgreSQL 19 cluster' "$guard" -d --wait postgres
 test -z "$("${C[@]}" ps -q --status running postgres)"
 down_current
 # Test PG17 legacy independently (same volume root as the PG17 image).
 create_legacy17(){
  docker volume create --label com.fiverays.pg19-fixture="$project" --label com.docker.compose.project="$legacy_project" --label com.docker.compose.volume=postgres-data "$legacy17" >/dev/null
  docker run --rm --network none --mount "type=volume,source=$legacy17,target=/fixture" --entrypoint sh postgres:19 -ec 'printf 17 >/fixture/PG_VERSION; printf synthetic >/fixture/marker'
 }
 create_legacy17
 refused pg17 'Legacy data detected' "$guard" -d --wait postgres
 refused pg17-confirm 'already initialized PG19 target' env PG19_LEGACY_MIGRATION_CONFIRMED=1 "$guard" -d --wait postgres
 no_target
 # Remove only this disposable PG17 fixture temporarily to prove independent
 # PG18 legacy detection. Recreate it before the dual-retention test below.
 owned_fixture "$legacy17"
 docker volume rm "$legacy17" >/dev/null
 # Start a genuine isolated PG18 source with synthetic rows and an identity
 # sequence. It has no exposed ports, and is never part of current Compose.
 docker volume create --label com.fiverays.pg19-fixture="$project" --label com.docker.compose.project="$legacy_project" --label com.docker.compose.volume=postgres18-data "$legacy18" >/dev/null
 start_source(){
  owned_fixture "$legacy18"
  docker run --detach --name "$source" --label com.fiverays.pg19-fixture="$project" --network none \
   --mount "type=volume,source=$legacy18,target=/var/lib/postgresql" \
   -e POSTGRES_DB=rimbun -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=postgres postgres:18 >/dev/null
  for attempt in {1..60}; do
   if docker exec "$source" pg_isready -h 127.0.0.1 -U postgres -d rimbun >/dev/null 2>&1; then return; fi
   sleep 1
  done
  echo 'PG18 synthetic source did not become ready' >&2; return 1
 }
 source_sql(){ docker exec -e PGPASSWORD=postgres "$source" psql -X -h 127.0.0.1 -U postgres -d rimbun -v ON_ERROR_STOP=1 "$@"; }
 start_source
 test "$(source_sql -Atc "SELECT current_setting('server_version_num')::int / 10000")" = 18
 source_sql -c "CREATE TABLE migrated(id int GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, v text NOT NULL); INSERT INTO migrated(v) VALUES ('source18');"
 # Use the new release client for the logical dump, sharing only the isolated
 # source loopback. No source filesystem mount is used by PG19.
 docker run --rm --network "container:$source" -e PGPASSWORD=postgres --entrypoint pg_dump postgres:19 \
  -h 127.0.0.1 -U postgres -Fc -d rimbun > "$root/source18.dump"
 test -s "$root/source18.dump"
 docker stop "$source" >/dev/null
 remove_source
 refused pg18 'Legacy data detected' "$guard" -d --wait postgres
 refused pg18-confirm 'already initialized PG19 target' env PG19_LEGACY_MIGRATION_CONFIRMED=1 "$guard" -d --wait postgres
 no_target
 create_legacy17
 # Normal Compose discovery must honor project name from a .env file, not
 # accidentally validate the checkout directory's fresh default project.
 mkdir -p "$root/discovery/scripts" "$root/discovery/bin"
 sed "s/^name: rimbun-pg19$/name: $legacy_project-fallback-pg19/" "$file" > "$root/discovery/$file"
 cp "$guard" "$root/discovery/scripts/"
 printf 'COMPOSE_PROJECT_NAME=%s\n' "$project" > "$root/discovery/.env"
 cat > "$root/discovery/bin/docker" <<'STUB'
#!/bin/sh
set -eu
for arg in "$@"; do
 case "$arg" in up) echo 'Discovery safety stub: startup forbidden' >&2; exit 92;; esac
 case "$arg" in type=volume,source=*)
  case "$arg" in "type=volume,source=${TEST_DISCOVERY_LEGACY_PROJECT}_"*|"type=volume,source=${TEST_DISCOVERY_PROJECT}_"*) ;; *) exit 93;; esac
 esac
done
exec "$TEST_REAL_DOCKER" "$@"
STUB
 chmod +x "$root/discovery/bin/docker"
 TEST_REAL_DOCKER=$(command -v docker)
 TEST_DISCOVERY_PROJECT=$project
 TEST_DISCOVERY_LEGACY_PROJECT=$legacy_project
 export TEST_REAL_DOCKER TEST_DISCOVERY_PROJECT TEST_DISCOVERY_LEGACY_PROJECT
 discovery_start(){
  cd "$root/discovery"
  unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_DISABLE_ENV_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES
  PATH="$root/discovery/bin:$PATH" ./scripts/compose-up-pg19.sh -d postgres
 }
 if (discovery_start) >"$root/discovery.log" 2>&1; then exit 1; fi
 grep -q 'Legacy data detected' "$root/discovery.log"
 cat > "$root/discovery/docker-compose.override.yml" <<'YAML'
services:
  postgres:
    environment:
      PGDATA: /var/lib/postgresql/alternate
YAML
 if (discovery_start) >"$root/discovery.override.log" 2>&1; then exit 1; fi
 grep -q 'Unexpected PGDATA override' "$root/discovery.override.log"
 no_target
 # Explicit synthetic target preparation; bypass dependencies only for this
 # controlled migration rehearsal. The normal helper remains blocked until
 # the operator confirms the independently restored target.
 "${C[@]}" up -d --wait --no-deps postgres
 "${C[@]}" exec -T -e PGPASSWORD=postgres postgres pg_restore --exit-on-error \
  -h 127.0.0.1 -U postgres -d rimbun < "$root/source18.dump"
 test "$(sql -Atc 'SELECT id, v FROM migrated')" = '1|source18'
 refused restored-no-confirm 'Legacy data detected' "$guard" -d --wait postgres
 PG19_LEGACY_MIGRATION_CONFIRMED=1 "$guard" -d --wait postgres
 test "$(sql -Atc "INSERT INTO migrated(v) VALUES ('target19') RETURNING id" -q)" = 2
 test "$(sql -Atc 'SELECT count(*) FROM migrated')" = 2
 down_current
 # Both historical volumes survive current down -v. PG18 can still be
 # restarted with its old engine and has exactly its original data.
 owned_fixture "$legacy17"
 owned_fixture "$legacy18"
 test "$(docker run --rm --network none --mount "type=volume,source=$legacy17,target=/fixture,readonly" --entrypoint sh postgres:19 -ec 'cat /fixture/PG_VERSION; cat /fixture/marker')" = 17synthetic
 start_source
 test "$(source_sql -Atc 'SELECT id, v FROM migrated')" = '1|source18'
 docker stop "$source" >/dev/null
 remove_source
 cleanup; trap - EXIT
 remaining_volumes=$(docker volume ls -q --filter name="^$legacy_project")
 remaining_containers=$(docker ps -aq --filter label=com.docker.compose.project="$project")
 remaining_source=$(docker ps -aq --filter name="^/${source}$")
 remaining_networks=$(docker network ls -q --filter label=com.docker.compose.project="$project")
 test -z "$remaining_volumes$remaining_containers$remaining_source$remaining_networks"
 echo 'PASS Rimbun: fresh PG19, exact version/path, persistence, invalid target, independent PG17/18 refusal, PG18 logical restore, migration confirmation, protected historical volumes and distinct project labels after down -v'
)
rm -rf -- "$root"
