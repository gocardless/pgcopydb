#! /bin/bash

# One transaction deletes many rows from a table with a two-column primary
# key.  Apply coalesces the deletes into DELETE ... WHERE (k1, k2) IN (...),
# which the server parses one nesting level per row: too many rows in one
# statement fails with "stack depth limit exceeded".  Apply must split the
# batch, and every row must be gone from the target.

set -x
set -euo pipefail

rows=${DELETE_ROWS:-20000}

pgcopydb ping

psql -X -v ON_ERROR_STOP=1 -d "${PGCOPYDB_SOURCE_PGURI}" <<SQL
create table items (k1 bigint, k2 date, val text, primary key (k1, k2));
create table single (id bigint primary key, val text);
insert into items select g, date '2026-01-01' + g % 7, 'v' || g from generate_series(1, ${rows}) g;
insert into single select g, 'v' || g from generate_series(1, ${rows}) g;
SQL

coproc ( pgcopydb snapshot --follow )
sleep 1
pgcopydb stream setup
pgcopydb clone
kill -TERM ${COPROC_PID}
wait ${COPROC_PID}

test "$(psql -AtqX -d "${PGCOPYDB_TARGET_PGURI}" -c 'select count(*) from items')" -eq "${rows}"

psql -X -v ON_ERROR_STOP=1 -d "${PGCOPYDB_SOURCE_PGURI}" \
     -c 'begin; delete from items; delete from single; commit;'

lsn=$(psql -AtqX -d "${PGCOPYDB_SOURCE_PGURI}" -c 'select pg_current_wal_flush_lsn()')

pgcopydb stream prefetch --resume --endpos "${lsn}"
pgcopydb stream sentinel set apply
pgcopydb stream catchup --resume --endpos "${lsn}"

SHAREDIR=/var/lib/postgres/.local/share/pgcopydb
REPLAYDB=$(find ${SHAREDIR} -maxdepth 1 -name '*-replay.db' -type f | head -1)

# statements per table, and the most parameters any of them binds
batches() {
    sqlite3 -init /dev/null -list -noheader "${REPLAYDB}" \
        "select count(*) || '|' || max(json_array_length(r.stmt_args))
           from replay r join stmt s on s.hash = r.stmt_hash
          where s.sql like 'DELETE FROM \"public\".\"$1\" %'"
}

IFS='|' read -r items_stmts items_params <<<"$(batches items)"
IFS='|' read -r single_stmts single_params <<<"$(batches single)"
echo "items: ${items_stmts} DELETE statements, at most ${items_params} parameters"
echo "single: ${single_stmts} DELETE statements, at most ${single_params} parameters"

test "${items_stmts}" -gt 1
test "${items_params}" -le 2000
test "${single_stmts}" -eq 1

for t in items single; do
    count=$(psql -AtqX -d "${PGCOPYDB_TARGET_PGURI}" -c "select count(*) from ${t}")
    echo "target ${t}: ${count} rows"
    test "${count}" -eq 0
done

pgcopydb stream cleanup
