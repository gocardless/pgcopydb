#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# --index-cpus holds for the whole run, not for each table. Every index build
# takes one CPU from it for itself and then as many of its planned parallel
# workers as are free, so two tables building indexes at once share it. Both
# tables here have an index on a slow expression, so that their builds
# overlap: one waits for a CPU, or gets fewer workers than it planned.

TMPDB="pgcopydb_icp"
SOURCE_URI="${PGCOPYDB_SOURCE_PGURI%/*}/${TMPDB}"
TARGET_URI="${PGCOPYDB_TARGET_PGURI%/*}/${TMPDB}"
TMPDIR="/tmp/pgcopydb-icp"
LOG="/tmp/pgcopydb-icp.log"

dst() { psql -AtqX -d "${TARGET_URI}" -c "$1"; }

psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null

psql -q -d "${SOURCE_URI}" > /dev/null <<'SQL'
create function slow(x int) returns int
  language plpgsql immutable parallel safe
as $$ begin perform pg_sleep(0.0002); return x; end $$;

create table items(id int, b int);
insert into items select x, x % 100 from generate_series(1, 20000) as t(x);
create index items_slow_idx on items(slow(id));

create table parent(id int, b int);
insert into parent select x, x % 100 from generate_series(1, 20000) as t(x);
create index parent_slow_idx on parent(slow(id));
SQL

# clone <args...>: clone into a fresh target database, notice log in ${LOG}
clone() {
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null
    # Lower min_parallel_table_scan_size so that these small tables may get
    # workers: --index-cpus, not their size, decides them here.
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" \
         -c "ALTER DATABASE ${TMPDB} SET min_parallel_table_scan_size = '8kB'" > /dev/null
    rm -rf "${TMPDIR}"
    pgcopydb clone \
        --source "${SOURCE_URI}" \
        --target "${TARGET_URI}" \
        --dir "${TMPDIR}" \
        --table-jobs 2 \
        --index-jobs 2 \
        --index-max-workers-per-build 2 \
        --not-consistent \
        --skip-collations \
        --skip-vacuum \
        --fail-fast \
        --notice \
        "$@" > "${LOG}" 2>&1
}

# workers: each build's parallel workers, fewest first
workers() {
    sed -nE 's/.*CREATE INDEX .*\(([0-9]+) parallel workers?[,)].*$/\1/p' "${LOG}" \
        | sort -n | tr '\n' ' ' | sed 's/ $//'
}

waits() { grep -c "Waiting for a CPU from --index-cpus" "${LOG}" || true; }
partial() { grep -c "gets [0-9]* of its [0-9]* parallel workers" "${LOG}" || true; }

valid() {
    echo "valid indexes: $(dst "select count(*) from pg_index where indisvalid
                                  and indrelid in ('items'::regclass, 'parent'::regclass)")"
}

# Each build plans 2 workers (3 CPUs less its own). The first takes all 3
# CPUs, so the second waits for it and then gets its 2 workers.
echo "== pool of 3"
clone --index-cpus 3
echo "waits: $(waits), partial: $(partial), workers: $(workers)"
valid

# Each build plans 2 workers (4 CPUs less its own, capped at 2). The first
# takes 3 CPUs, and the second gets the last one for itself and no workers.
echo "== pool of 4"
clone --index-cpus 4
echo "waits: $(waits), partial: $(partial), workers: $(workers)"
valid

psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
rm -rf "${TMPDIR}" "${LOG}"
