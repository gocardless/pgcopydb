#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# Postgres gives a CREATE INDEX at most as many parallel workers as the
# table's size allows: none below min_parallel_table_scan_size, then one more
# each time the table triples past it. With --index-cpus, pgcopydb reads the
# table's size on the target once it is copied and never gives a build more
# workers than that, so none of the table's CPUs are handed to workers that
# Postgres would not start.

TMPDB="pgcopydb_iwtc"
SOURCE_URI="${PGCOPYDB_SOURCE_PGURI%/*}/${TMPDB}"
TARGET_URI="${PGCOPYDB_TARGET_PGURI%/*}/${TMPDB}"
TMPDIR="/tmp/pgcopydb-iwtc"
LOG="/tmp/pgcopydb-iwtc.log"

dst() { psql -AtqX -d "${TARGET_URI}" -c "$1"; }

psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null

psql -q -d "${SOURCE_URI}" > /dev/null <<SQL
create table parent(id bigint primary key, a text, b int);
insert into parent
     select x, md5(x::text), x % 1000
       from generate_series(1, 200000) as t(x);
create index parent_a_idx on parent(a);
create index parent_b_idx on parent(b);

create table measurements(id bigint, at date, v int) partition by range (at);
create table measurements_2026 partition of measurements
   for values from ('2026-01-01') to ('2027-01-01');
insert into measurements
     select x, date '2026-01-01' + (x % 365), x
       from generate_series(1, 1000) as t(x);
create index measurements_v_idx on measurements(v);
SQL

# clone <threshold> <args...>: clone into a fresh target database whose
# min_parallel_table_scan_size is <threshold> ("" keeps the default). Its
# max_parallel_workers is raised so that the pool never caps the budget first.
clone() {
    local threshold="$1"
    shift
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null
    psql -q -d "${PGCOPYDB_TARGET_PGURI}" \
         -c "ALTER DATABASE ${TMPDB} SET max_parallel_workers = 64" > /dev/null
    if [ -n "${threshold}" ]; then
        psql -q -d "${PGCOPYDB_TARGET_PGURI}" \
             -c "ALTER DATABASE ${TMPDB} SET min_parallel_table_scan_size = '${threshold}'" > /dev/null
    fi
    rm -rf "${TMPDIR}"
    pgcopydb clone \
        --source "${SOURCE_URI}" \
        --target "${TARGET_URI}" \
        --dir "${TMPDIR}" \
        --index-jobs 1 \
        --not-consistent \
        --skip-collations \
        --fail-fast \
        --notice \
        "$@" > "${LOG}" 2>&1
}

# limit <blocks> <threshold blocks>: Postgres's worker limit for a table
limit() {
    local blocks="$1" t="$2" w=1
    if (( blocks < t )); then echo 0; return; fi
    (( t < 1 )) && t=1
    while (( blocks >= t * 3 )); do w=$((w + 1)); t=$((t * 3)); done
    echo "${w}"
}

blocks() { dst "select pg_relation_size('$1') / current_setting('block_size')::int"; }

# cap <table>: the per-build cap pgcopydb logged for the table, or "none"
cap() {
    sed -nE "s/.*Index builds on ([^ ]+\.)?\"?$1\"? get at most ([0-9]+) parallel workers each.*/\2/p" "${LOG}" \
        | head -1 | grep . || echo none
}

# workers <table>: "<n>" per build of the table's indexes, most first
workers() {
    sed -nE "s/.*CREATE (UNIQUE )?INDEX (IF NOT EXISTS )?([^ ]+) ON ([^ ]+\.)?\"?$1\"? .*\(([0-9]+) parallel workers?[,)].*$/\5/p" "${LOG}" \
        | sort -rn | tr '\n' ' ' | sed 's/ $//'
}

valid() {
    local public="from pg_index i join pg_class c on c.oid = i.indrelid
                  join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public'"
    echo "valid indexes: $(dst "select count(*) filter (where i.indisvalid) ${public}")" \
         "of $(dst "select count(*) ${public}")"
}

echo "== threshold 8kB"
clone 8kB --index-cpus 40 --index-max-workers-per-build 30
expected="$(limit "$(blocks parent)" 1)"
echo "cap matches Postgres: $([ "$(cap parent)" = "${expected}" ] && echo yes || echo "no: $(cap parent) vs ${expected}")"
echo "cap above 1: $([ "${expected}" -gt 1 ] && echo yes || echo no)"
echo "workers at the cap: $([ "$(workers parent)" = "${expected} ${expected} ${expected}" ] && echo yes || echo "no: $(workers parent)")"

echo "== default threshold"
clone "" --index-cpus 40 --index-max-workers-per-build 30
expected="$(limit "$(blocks parent)" 1024)"
echo "cap matches Postgres: $([ "$(cap parent)" = "${expected}" ] && echo yes || echo "no: $(cap parent) vs ${expected}")"
echo "parent: $(workers parent)"

echo "== threshold above the table"
clone 1GB --index-cpus 40 --index-max-workers-per-build 30
echo "cap: $(cap parent), parent: $(workers parent)"

echo "== partitioned"
echo "measurements cap: $(cap measurements)"
echo "size warnings: $(grep -c 'Failed to read the size' "${LOG}" || true)"
valid

echo "== without --index-cpus"
clone 8kB
echo "cap: $(cap parent), parent: $(workers parent)"

psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
rm -rf "${TMPDIR}" "${LOG}"
