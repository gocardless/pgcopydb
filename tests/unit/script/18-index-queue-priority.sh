#! /bin/bash

set -e

# This script expects the following environment variables to be set:
#
#  - PGCOPYDB_SOURCE_PGURI
#  - PGCOPYDB_TARGET_PGURI
#
# The CREATE INDEX workers build the biggest index waiting first, whichever
# table it is on, not the indexes in the order their tables were copied.
# Tables are copied biggest first, one at a time. The single index worker is
# busy with parent's slow index while items, then child, are copied, so both
# of their indexes are waiting when it is done: child's is the bigger one, and
# is built first although child was copied last.

TMPDB="pgcopydb_iqp"
SOURCE_URI="${PGCOPYDB_SOURCE_PGURI%/*}/${TMPDB}"
TARGET_URI="${PGCOPYDB_TARGET_PGURI%/*}/${TMPDB}"
TMPDIR="/tmp/pgcopydb-iqp"
LOG="/tmp/pgcopydb-iqp.log"

psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null
psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE IF EXISTS ${TMPDB}" > /dev/null 2>&1
psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "CREATE DATABASE ${TMPDB}" > /dev/null

psql -q -d "${SOURCE_URI}" > /dev/null <<'SQL'
create function slow(x int) returns int
  language plpgsql immutable parallel safe
as $$ begin perform pg_sleep(0.0002); return x; end $$;

create table parent(id int, pad text);
insert into parent select x, repeat('x', 1000) from generate_series(1, 20000) as t(x);
create index parent_slow_idx on parent(slow(id));

create table items(id int, b int);
insert into items select x, x % 100 from generate_series(1, 200000) as t(x);
create index items_small_idx on items(id) where id < 10;

create table child(id int, b int);
insert into child select x, x % 100 from generate_series(1, 100000) as t(x);
create index child_big_idx on child(id, b);
SQL

# split tables would queue their indexes after the last part, keep it simple
unset PGCOPYDB_SPLIT_TABLES_LARGER_THAN

rm -rf "${TMPDIR}"
pgcopydb clone \
    --source "${SOURCE_URI}" \
    --target "${TARGET_URI}" \
    --dir "${TMPDIR}" \
    --table-jobs 1 \
    --index-jobs 1 \
    --not-consistent \
    --skip-collations \
    --skip-vacuum \
    --fail-fast \
    --notice > "${LOG}" 2>&1

echo "copy order:"
sed -nE 's/.*COPY "?public"?\."?([a-z]+).*/\1/p' "${LOG}" | awk '!seen[$0]++'

echo "index build order:"
sed -nE 's/.*CREATE INDEX ([a-z_]+) ON .*parallel workers.*/\1/p' "${LOG}"

psql -q -d "${PGCOPYDB_TARGET_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
psql -q -d "${PGCOPYDB_SOURCE_PGURI}" -c "DROP DATABASE ${TMPDB}" > /dev/null
rm -rf "${TMPDIR}" "${LOG}"
