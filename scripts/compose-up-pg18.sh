#!/bin/sh
# Fail closed for old custom local-docker bootstrap configurations. Never
# forward an explicitly PG18 invocation into a different database version.
printf '%s\n' 'The PG18 startup helper is retired in this revision. Use ./scripts/compose-up-pg19.sh after consulting docs/postgres19-upgrade.md, or the previous PG18 repository revision for the old storage.' >&2
exit 1
