#!/usr/bin/env bash
# Disposable PostgreSQL startup-guard integration test; never uses existing data.
set -euo pipefail
repo=rimbun
cd "$(dirname "$0")/.."
root=$(mktemp -d)
suffix="$(date +%s)-$RANDOM"
(
 export COMPOSE_DISABLE_ENV_FILE=1
 project="pg18-guard-$repo-$suffix"
 export COMPOSE_PROJECT_NAME="$project"
 export RIMBUN_DB_PORT="${PG18_TEST_DB_PORT:-55436}"
 export API_PORT=18090 WEB_PORT=18091 POSTGRES_USER=traystack POSTGRES_PASSWORD=traystack_local POSTGRES_DB=traystack
 unset PG18_PREFLIGHT_OK PG18_LEGACY_MIGRATION_CONFIRMED COMPOSE_FILE
 if [ "$repo" = rimbun ]; then file=docker-compose.yml; legacy="$project"_postgres-data; target="$project"_postgres18-data; legacyblob=; targetblob=; else file=compose.yaml; legacy="$project"_postgres_data; target="$project"_postgres18_data; legacyblob="$project"_blob_storage; targetblob="$project"_blob_storage_pg18; fi
 C=(docker compose --env-file /dev/null -p "$project" -f "$file")
 test -z "$(docker ps -aq --filter label=com.docker.compose.project="$project")"
 test -z "$(docker volume ls -q --filter name="^$project")"
 cleanup(){ "${C[@]}" down -v >/dev/null 2>&1 || true; docker volume rm "$legacy" >/dev/null 2>&1 || true; [ -z "$legacyblob" ] || docker volume rm "$legacyblob" >/dev/null 2>&1 || true; }
 trap cleanup EXIT
 # Clean default must refuse unguarded direct invocation.
 if "${C[@]}" up -d --wait postgres >"$root/$project.direct.log" 2>&1; then echo 'FAIL direct startup bypassed preflight'; exit 1; fi
 if [ "$("${C[@]}" ps -q --status running postgres)" ]; then echo 'FAIL postgres started despite denied preflight'; exit 1; fi
 # Guarded fresh startup, real TCP readiness and persistence.
 ./scripts/compose-up-pg18.sh -d --wait postgres
 if [ "$repo" = rimbun ]; then user=postgres; pw=postgres; db=rimbun; else user=traystack; pw=traystack_local; db=traystack; fi
 sql(){ "${C[@]}" exec -T -e PGPASSWORD="$pw" postgres psql -h 127.0.0.1 -U "$user" -d "$db" -v ON_ERROR_STOP=1 "$@"; }
 test "$(sql -Atc 'SHOW data_directory')" = /var/lib/postgresql/18/docker
 sql -c 'CREATE TABLE synthetic(v int); INSERT INTO synthetic VALUES (18);'
 ./scripts/compose-up-pg18.sh -d --wait --force-recreate postgres
 test "$(sql -Atc 'TABLE synthetic')" = 18
 "${C[@]}" down -v >/dev/null
 # Legacy exists, must refuse before creating target.
 docker volume create "$legacy" >/dev/null
 docker run --rm --network none --mount "type=volume,source=$legacy,target=/fixture" --entrypoint sh postgres:18 -ec 'printf 17 >/fixture/PG_VERSION; printf synthetic >/fixture/marker'
 if [ -n "$legacyblob" ]; then docker volume create "$legacyblob" >/dev/null; docker run --rm --network none --mount "type=volume,source=$legacyblob,target=/fixture" --entrypoint sh postgres:18 -ec 'printf blob-synthetic >/fixture/original'; fi
 if ./scripts/compose-up-pg18.sh -d --wait postgres >"$root/$project.legacy.log" 2>&1; then echo 'FAIL legacy startup was not refused'; exit 1; fi
 grep -q 'Legacy data detected' "$root/$project.legacy.log"
 test -z "$(docker volume ls -q --filter name="^$target$")"
 if PG18_LEGACY_MIGRATION_CONFIRMED=1 ./scripts/compose-up-pg18.sh -d --wait postgres >"$root/$project.confirm.log" 2>&1; then echo 'FAIL confirmation without target accepted'; exit 1; fi
 grep -q 'already initialized PG18 target' "$root/$project.confirm.log"
 # Explicit synthetic restored target preparation only, no ordinary guarded startup.
 "${C[@]}" up -d --wait --no-deps postgres
 sql -c 'CREATE TABLE migrated(v int); INSERT INTO migrated VALUES (42);'
 if [ -n "$legacyblob" ]; then
  if PG18_LEGACY_MIGRATION_CONFIRMED=1 ./scripts/compose-up-pg18.sh -d --wait postgres >"$root/$project.blob.log" 2>&1; then echo 'FAIL missing migrated blob accepted'; exit 1; fi
  grep -q 'requires a restored blob volume' "$root/$project.blob.log"
  docker volume create --label com.docker.compose.project="$project" --label com.docker.compose.volume=blob_storage_pg18 "$targetblob" >/dev/null
  docker run --rm --network none --mount "type=volume,source=$targetblob,target=/fixture" --entrypoint sh postgres:18 -ec 'printf blob-synthetic >/fixture/original'
 fi
 PG18_LEGACY_MIGRATION_CONFIRMED=1 ./scripts/compose-up-pg18.sh -d --wait postgres
 test "$(sql -Atc 'TABLE migrated')" = 42
 "${C[@]}" down -v >/dev/null
 # Old volumes MUST survive normal current project down -v and content remains identical.
 test "$(docker run --rm --network none --mount "type=volume,source=$legacy,target=/fixture,readonly" --entrypoint sh postgres:18 -ec 'cat /fixture/PG_VERSION; cat /fixture/marker')" = 17synthetic
 if [ -n "$legacyblob" ]; then test "$(docker run --rm --network none --mount "type=volume,source=$legacyblob,target=/fixture,readonly" --entrypoint sh postgres:18 -ec 'cat /fixture/original')" = blob-synthetic; fi
 cleanup; trap - EXIT
 test -z "$(docker volume ls -q --filter name="^$project")"
 echo "PASS $repo: direct gate, fresh, persistence, legacy refusal, confirmation target validation, protected legacy after down -v"
)
rm -rf -- "$root"