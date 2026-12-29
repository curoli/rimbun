# PostgreSQL 17 / 18 → 19 upgrade runbook

Do **not** merge the tag-only Dependabot PR #21 as a migration. This runbook is a
planning and rehearsal aid, not authorization to upgrade any deployed database.
PostgreSQL 17 and 18 remain supported. Upgrade only during an independently approved
maintenance window; do not combine this procedure with application or schema
changes.

## Select the actual deployment

Two previous development storage layouts may exist:

| Major | Docker volume key | Mount | Data directory |
| --- | --- | --- | --- |
| 17 | `postgres-data` | `/var/lib/postgresql/data` | `/var/lib/postgresql/data` |
| 18 | `postgres18-data` | `/var/lib/postgresql` | `/var/lib/postgresql/18/docker` |
| 19 (new) | `postgres19-data` | `/var/lib/postgresql` | `/var/lib/postgresql/19/docker` |

A tag replacement alone is insufficient. PostgreSQL 19 runs in a **new Compose
project identity** to protect older project-labeled storage, not merely a new
volume key. Some Compose versions remove volumes by project label on `down -v`
even when not declared in the current file. The default new project is
`rimbun-pg19`, with volume `rimbun-pg19_postgres19-data`; the previous
`rimbun_postgres-data` and `rimbun_postgres18-data` remain owned by the original
`rimbun` project. This protects both historical volumes even if a current
synthetic project runs `down -v`. Never run `down -v` on actual old or new data.
Preserve both older volumes and matching repository/configuration revisions. Do not copy their physical files into PG19.
If both PG17 and PG18 contain files, determine which source is authoritative
from deployment records and approved source checks; do not assume the newer
major version is the most recent database or merge datasets automatically.
No data is migrated simply by upgrading the repository default.

For normal development start through `./scripts/compose-up-pg19.sh -d --wait postgres`.
The helper resolves the Compose project and exact target mounts. It checks both legacy
volumes using a networkless utility with read-only mounts and refuses to start
if either contains files. A nonempty target with an unexpected cluster layout
also fails closed. PostgreSQL health and the local-docker readiness check verify
the actual server major and data directory, not just TCP availability. The
default Compose dependency rejects accidental
direct `docker compose up` without the helper. `rimbunctl` local-docker
bootstrap calls this helper. The helper requires Python 3 and Docker Compose.
Do not set its internal startup marker by hand. The helper uses ordinary
Compose project/file/`.env` discovery; choose `COMPOSE_PROJECT_NAME` and
`COMPOSE_FILE` in the environment rather than passing project/file flags to the
helper. For an existing installation, identify the previous project's exact
name using the old container's `com.docker.compose.project` label and mounts.
Then set the new project name to that name plus `-pg19`, e.g.
`COMPOSE_PROJECT_NAME=custom-rimbun-pg19` for previous `custom-rimbun`. The
helper requires this suffix and derives the old namespace by stripping it;
use the same new project name for **all** PG19 Compose/rimbunctl commands. A
fresh install can use the default `rimbun-pg19` even in a renamed checkout.
If the old project name itself ended in `-pg19`, append the suffix again.
Do not use the old project name as a selector with the new Compose file.
The helper fails closed if the proposed new project already owns unexpected
volumes or its target volume has unexpected labels. The helper rejects unsupported
storage, PGDATA, non-loopback ports and PostgreSQL command overrides; review custom deployment
settings explicitly. The retired `compose-up-pg18.sh` path fails closed with
upgrade guidance; update any custom local-docker bootstrap command explicitly.
Alternate test ports belong only to disposable override
configurations, not the normal rimbunctl profile.

After an explicitly authorized backup/restore and verification, start
with `PG19_LEGACY_MIGRATION_CONFIRMED=1 ./scripts/compose-up-pg19.sh -d --wait postgres`
using the exact suffixed PG19 project containing the restored target volume. This flag is an
operator confirmation, not evidence that the dump or contents were checked;
the helper additionally requires a PG19 target data directory initialized in
the new volume. Do not use the flag to initialize a blank replacement database.
Before preparing a real target, stop all source services, protect the old
volumes, and confirm their resolved names. Use an isolated restore project
first; if preparing the intended default target volume explicitly, an operator
may start **only** the target `postgres` service with dependency startup disabled
(`docker compose up -d --wait --no-deps postgres`), after checking the exact
new project and volume names. This is a migration-preparation step, not normal
startup; it must never be used on an unverified project. Restore/verify the
database before enabling the normal startup helper or any app service. Preserve
the source-version Compose configuration and matching original volumes for rollback.

The [single-host production design](production-single-host.md) uses native
PostgreSQL on Linux, not this Compose service. Its one instance can serve
`quran_translations_prod`, `rimbun_feature_requests_prod`, and
`benaristan_prod`. Confirm actual topology, PostgreSQL version, package source,
cluster and port, database inventory (including non-Rimbun databases), roles,
tablespaces, extensions, encoding/collations, replication, backup policy, and
available disk space before choosing an upgrade method. For native installations,
prepare a separate PG19 cluster on a separate port, with reviewed equivalent
configuration and binaries/extensions. Never change the current cluster in place.
For Compose, use a separate project while restoring and confirm the mount by
container inspection and SQL `SHOW data_directory`. Bind temporary database
ports to loopback only.

## Dry run and cutover sequence

1. Rehearse on synthetic data and then on an approved protected backup in an
   isolated staging environment. Record exact application revision, source/target
   versions/image digests, duration, storage and health. Verify a backup from
   the actual PostgreSQL 17 or 18 source can be restored
   independently before attempting cutover. Review the [PostgreSQL 19 release
   notes](https://www.postgresql.org/docs/19/release-19.html) (and intervening
   [18 release notes](https://www.postgresql.org/docs/18/release-18.html) if
   starting at 17). In particular, use the new client tools; validate settings
   for nonstandard string escaping, authentication, and locale-sensitive search
   and index behavior. Rebuild affected indexes/recompute stored search vectors
   where the release notes require it; do not presume locale compatibility.
2. Block ingress to all affected project APIs and stop **all** writers, including
   admin jobs, importers, and background projection processors. For the documented
   native installation, stop all three `rimbun-api@<profile>` units and any
   embedding services/jobs that can write; inspect database sessions and confirm
   no other writers remain. Keep old PostgreSQL available only to the backup
   operator. Record the maintenance start and exact source version.
3. Create a restricted backup directory on protected independent storage
   (directories mode 0700, files 0600; no application content or passwords in
   CI logs). Use PostgreSQL 19 client tools connected to the selected PG17 or
   PG18 source. Capture roles and
   tablespaces with `pg_dumpall --globals-only`, each database with
   `pg_dump --format=custom --create`, and cluster configuration and service
   settings separately. Capture the full database inventory; never omit
   unrelated databases on a shared cluster. Use local trusted authentication or
   a protected password file, not passwords on the command line.
   Verify each command succeeds, inspect `pg_restore --list`, and generate
   a SHA256 manifest for all files; verify that manifest after transfer.
   Record the source row counts and a deterministic per-table digest, schema,
   sequence state, key extensions, database roles/grants, and collation metadata.
   Retain a protected independent copy of the complete backup; keep the source's
   original storage intact and stop the old cluster once the backup is complete.
4. Initialize PG19 in its independent storage with a temporary maintenance role
   distinct from source roles. Review and restore source globals before the
   databases (including owner roles and memberships; arrange tablespace paths
   separately). Handle built-in roles and existing databases explicitly; don't
   ignore restore errors, strip owners/grants, or run `--clean` against unknown
   targets. Use `psql -X --set=ON_ERROR_STOP=1` for reviewed globals and
   `pg_restore --exit-on-error --create` to restore each database through a
   maintenance database. Keep PG19 private. Check target configurations,
   authentication, ownership, extension versions and collations. Refresh
   planner statistics on every restored database using `vacuumdb --all
   --analyze-in-stages` against the explicitly selected PG19 cluster (or run
   `vacuumdb --analyze-in-stages` separately per database); investigate any
   collation-version warnings and rebuild affected indexes as required.
5. Before admitting writes verify all schema/data digests and row counts,
   sequence states, grants, application migration state, and indexes/constraints.
   Keep the actual target limited to read-only database verification until
   cutover approval. Perform **all application acceptance** on a disposable
   restored clone, using the same application revision and database interfaces
   as the source version. Exercise public and authenticated documents, section order,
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
   worker/projection health and backup completion. Keep the source cluster and
   original backup offline with restricted access for an agreed rollback window.
   Schedule and prove PG19 backups before retiring the source, with a separate
   operator decision.

## Rollback is conditional

Before the first PG19 write, stop PG19 and restore the old connection/service
configuration; restart the unchanged PG17 or PG18 source cluster and check data and service
health before reopening ingress. If **any** write occurred on PG19, the source is a
stale snapshot (including background writes). Do not simply switch back or
restore a PostgreSQL 19 dump directly into 17 or 18: older-version restore is not a
guaranteed downgrade path. Block writers again, snapshot and verify PG19,
preserve both clusters, decide whether to fix forward or reconcile and replay
the new writes into a separate source-version copy, test integrity and obtain explicit
approval for any data loss. No deletion of old storage is part of cutover.

## Explicit synthetic rehearsal configuration

`compose.pg19-rehearsal.yaml` is standalone and uses a separate volume and a
loopback-only port 55491. Run it in an isolated checkout with synthetic data,
never with a live project identifier. Inspect the resolved configuration before
starting:

```sh
docker compose -p rimbun-pg19-rehearsal -f compose.pg19-rehearsal.yaml config
docker compose -p rimbun-pg19-rehearsal -f compose.pg19-rehearsal.yaml up -d --wait postgres
```

The test database URL is
`postgres://postgres:postgres@127.0.0.1:55491/rimbun`. Use a separate test
checkout and point the application/fixtures explicitly at that URL; don't
run the usual profile-start command, which would start the default guarded PG19
Compose service on 5432. For the workspace integration suite, export
`TEST_DATABASE_URL` to that synthetic URL and set
`RIMBUN_REQUIRE_TEST_DATABASE=1`; run
`cargo test --workspace -- --test-threads=1`. The suite resets a shared schema,
so do not run it against a migration target that you intend to preserve.
After a synthetic test, stop only this explicitly named rehearsal project;
retain the volume if you need persistence evidence.

## Repository gates

The default development Compose service and CI PostgreSQL service use PG19.
The isolated synthetic fixture supports container recreation, dump/restore,
source retention and post-restore read/write checks. The guarded startup helper
is separately validated with disposable old/new volumes, independent PG17/PG18
refusal, PG19 invalid-target detection, an actual PG18 logical dump using the
PG19 client, restore and sequence check, and retention of both historical
volumes bearing their original distinct Compose project labels after current
`down -v`. The guard also refuses old or colliding project identities. The source PG18 container is restarted and
checked independently. CI runs the full application test suite against PG19.
Development defaults
and a real native production cutover are separate decisions. No real-data
migration or removal of legacy volumes is authorized by accepting these
repository changes.

References: [official PostgreSQL image](https://hub.docker.com/_/postgres),
[pg_dump](https://www.postgresql.org/docs/19/app-pgdump.html),
[pg_restore](https://www.postgresql.org/docs/19/app-pgrestore.html),
[pg_dumpall](https://www.postgresql.org/docs/19/app-pg-dumpall.html).
