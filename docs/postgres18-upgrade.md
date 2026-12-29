# PostgreSQL 17 → 18 upgrade runbook (historical)

> The current repository defaults to PostgreSQL 19. This document describes the prior
> PG18 repository revision and must not be used to start a database from the current
> checkout. For current instructions, see [PostgreSQL 19 upgrade](postgres19-upgrade.md).

Do **not** merge the tag-only Dependabot PR #21 as a migration. This runbook is a
planning and rehearsal aid, not authorization to upgrade any deployed database.
PostgreSQL 17 remains supported. Upgrade only during an independently approved
maintenance window; do not combine this procedure with application or schema
changes.

## Select the actual deployment

The previous development Compose service persisted PG17 at
`postgres-data:/var/lib/postgresql/data`. PG18's official image expects a new
volume mounted at `/var/lib/postgresql` (data at `18/docker`). A tag replacement alone is insufficient. The default development Compose
configuration now uses PostgreSQL 18 and a separate named volume
`postgres18-data:/var/lib/postgresql`. The legacy project volume
`<project>_postgres-data` is never managed by the new Compose file and is never
mounted by PG18. Retain the old project/volume untouched. Do not copy PG17's
physical files into PG18, and never run `compose down -v` on a data-bearing
project (it removes that project's currently managed data).

For normal development start through `./scripts/compose-up-pg18.sh -d postgres`.
The helper resolves the Compose project and exact target mounts. It checks legacy
volumes using a networkless utility with read-only mounts and refuses to start
if legacy files are present. The default Compose dependency rejects accidental
direct `docker compose up` without the helper. `rimbunctl` local-docker
bootstrap calls this helper. The helper requires Python 3 and Docker Compose.
Do not set its internal startup marker by hand. The helper uses ordinary
Compose project/file/`.env` discovery; choose `COMPOSE_PROJECT_NAME` and
`COMPOSE_FILE` in the environment rather than passing project/file flags to the
helper. For an existing installation, the project name **must match** its
original Compose project (inspect the old container's
`com.docker.compose.project` label and mount names). A renamed checkout may
otherwise resolve a different, fresh project. The helper rejects unsupported
storage, PGDATA and PostgreSQL command overrides; review custom deployment
settings explicitly. Alternate test ports belong only to disposable override
configurations, not the normal rimbunctl profile.

After an explicitly authorized backup/restore and verification, start
with `PG18_LEGACY_MIGRATION_CONFIRMED=1 ./scripts/compose-up-pg18.sh -d postgres`
using the exact project containing the restored target volume. This flag is an
operator confirmation, not evidence that the dump or contents were checked;
the helper additionally requires a PG18 target data directory initialized in
the new volume. Do not use the flag to initialize a blank replacement database.
Before preparing a real target, stop all source services, protect the old
volumes, and confirm their resolved names. Use an isolated restore project
first; if preparing the intended default target volume explicitly, an operator
may start **only** the target `postgres` service with dependency startup disabled
(`docker compose up -d --wait --no-deps postgres`), after checking the exact
project and volume names. This is a migration-preparation step, not normal
startup; it must never be used on an unverified project. Restore/verify the
database before enabling the normal startup helper or any app service. Preserve
the prior PG17 Compose config and matching original volumes for rollback.

The [single-host production design](production-single-host.md) uses native
PostgreSQL on Linux, not this Compose service. Its one instance can serve
`quran_translations_prod`, `rimbun_feature_requests_prod`, and
`benaristan_prod`. Confirm actual topology, PostgreSQL version, package source,
cluster and port, database inventory (including non-Rimbun databases), roles,
tablespaces, extensions, encoding/collations, replication, backup policy, and
available disk space before choosing an upgrade method. For native installations,
prepare a separate PG18 cluster on a separate port, with reviewed equivalent
configuration and binaries/extensions. Never change the current cluster in place.
For Compose, use a separate project while restoring and confirm the mount by
container inspection and SQL `SHOW data_directory`. Bind temporary database
ports to loopback only.

## Dry run and cutover sequence

1. Rehearse on synthetic data and then on an approved protected backup in an
   isolated staging environment. Record exact application revision, PG17/PG18
   versions/image digests, duration, storage and health. Verify a PostgreSQL 17
   backup can be restored independently before attempting cutover.
2. Block ingress to all affected project APIs and stop **all** writers, including
   admin jobs, importers, and background projection processors. For the documented
   native installation, stop all three `rimbun-api@<profile>` units and any
   embedding services/jobs that can write; inspect database sessions and confirm
   no other writers remain. Keep old PostgreSQL available only to the backup
   operator. Record the maintenance start and exact source version.
3. Create a restricted backup directory on protected independent storage
   (directories mode 0700, files 0600; no application content or passwords in
   CI logs). Use PostgreSQL 18 client tools connected to PG17. Capture roles and
   tablespaces with `pg_dumpall --globals-only`, each database with
   `pg_dump --format=custom --create`, and cluster configuration and service
   settings separately. Capture the full database inventory; never omit
   unrelated databases on a shared cluster. Use local trusted authentication or
   a protected password file, not passwords on the command line.
   Verify each command succeeds, inspect `pg_restore --list`, and generate
   a SHA256 manifest for all files; verify that manifest after transfer.
   Record the source row counts and a deterministic per-table digest, schema,
   sequence state, key extensions, database roles/grants, and collation metadata.
   Retain a protected independent copy of the complete backup; keep PG17's
   original storage intact and stop the old cluster once the backup is complete.
4. Initialize PG18 in its independent storage with a temporary maintenance role
   distinct from source roles. Review and restore source globals before the
   databases (including owner roles and memberships; arrange tablespace paths
   separately). Handle built-in roles and existing databases explicitly; don't
   ignore restore errors, strip owners/grants, or run `--clean` against unknown
   targets. Use `psql -X --set=ON_ERROR_STOP=1` for reviewed globals and
   `pg_restore --exit-on-error --create` to restore each database through a
   maintenance database. Keep PG18 private. Check target configurations,
   authentication, ownership, extension versions and collations. Refresh
   planner statistics on every restored database using `vacuumdb --all
   --analyze-in-stages` against the explicitly selected PG18 cluster (or run
   `vacuumdb --analyze-in-stages` separately per database); investigate any
   collation-version warnings and rebuild affected indexes as required.
5. Before admitting writes verify all schema/data digests and row counts,
   sequence states, grants, application migration state, and indexes/constraints.
   Keep the actual target limited to read-only database verification until
   cutover approval. Perform **all application acceptance** on a disposable
   restored clone, using the same application revision and database interfaces
   as PG17. Exercise public and authenticated documents, section order,
   draft/published submissions, excluded moderation, comments/replies, user
   preferences and embedding/model identity. Validate every production profile
   individually and check projection queue integrity. Prove that a new document
   edit advances the projection revision and that restart/worker recovery works.
   The normal API starts SQLx migrations and the projection worker immediately,
   even when HTTP ingress is blocked; treat the first real API startup as the
   write boundary. Start real services only after accepting the target database
   checks and approving cutover. Keep frontend admission blocked until health
   checks pass and record the instant of the first service startup.
6. Reopen access explicitly and monitor error rates, write/read latency,
   worker/projection health and backup completion. Keep the PG17 cluster and
   original backup offline with restricted access for an agreed rollback window.
   Schedule and prove PG18 backups before retiring PG17, with a separate
   operator decision.

## Rollback is conditional

Before the first PG18 write, stop PG18 and restore the old connection/service
configuration; restart the unchanged PG17 cluster and check data and service
health before reopening ingress. If **any** write occurred on PG18, PG17 is a
stale snapshot (including background writes). Do not simply switch back or
restore a PostgreSQL 18 dump directly into 17: older-version restore is not a
guaranteed downgrade path. Block writers again, snapshot and verify PG18,
preserve both clusters, decide whether to fix forward or reconcile and replay
the new writes into a separate PG17 copy, test integrity and obtain explicit
approval for any data loss. No deletion of old storage is part of cutover.

## Explicit synthetic rehearsal configuration

`compose.pg18-rehearsal.yaml` is standalone and uses a separate volume and a
loopback-only port 55438. Run it in an isolated checkout with synthetic data,
never with a live project identifier. Inspect the resolved configuration before
starting:

```sh
docker compose -p rimbun-pg18-rehearsal -f compose.pg18-rehearsal.yaml config
docker compose -p rimbun-pg18-rehearsal -f compose.pg18-rehearsal.yaml up -d --wait postgres
```

The test database URL is
`postgres://postgres:postgres@127.0.0.1:55438/rimbun`. Use a separate test
checkout and point the application/fixtures explicitly at that URL; don't
run the usual profile-start command, which would start the default guarded PG18
Compose service on 5432. For the workspace integration suite, export
`TEST_DATABASE_URL` to that synthetic URL and set
`RIMBUN_REQUIRE_TEST_DATABASE=1`; run
`cargo test --workspace -- --test-threads=1`. The suite resets a shared schema,
so do not run it against a migration target that you intend to preserve.
After a synthetic test, stop only this explicitly named rehearsal project;
retain the volume if you need persistence evidence.

## Repository gates

The default development Compose service and CI PostgreSQL service use PG18.
The isolated synthetic fixture supports container recreation, dump/restore,
source retention and post-restore read/write checks. The guarded startup helper
is separately validated with disposable old/new volumes. Development defaults
and a real native production cutover are separate decisions. No real-data
migration or removal of legacy volumes is authorized by accepting these
repository changes.

References: [official PostgreSQL image](https://hub.docker.com/_/postgres),
[pg_dump](https://www.postgresql.org/docs/18/app-pgdump.html),
[pg_restore](https://www.postgresql.org/docs/18/app-pgrestore.html),
[pg_dumpall](https://www.postgresql.org/docs/18/app-pg-dumpall.html).
