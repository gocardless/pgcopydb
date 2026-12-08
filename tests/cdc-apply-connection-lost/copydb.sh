#! /bin/bash

# The apply must fail, not spin, when the target connection is lost while a
# pipeline sync waits for results.
#
# A deferred trigger only the target has stalls the COMMIT, and the backend is
# terminated so that libpq reads its FATAL message and then finds the
# connection closed on the next read, which drops the unparsed message. libpq
# then reports the connection as not busy and returns no more results: the
# sync loop used to wait for the Sync forever, at full CPU, and ignore SIGTERM.
# The apply then resumes and applies the transaction.

set -euxo pipefail

TMPDIR=$(mktemp -d /tmp/pgcopydb-connection-lost.XXXXXX)
export TMPDIR
export XDG_DATA_HOME=${TMPDIR}/cdc
snapshot_pid= failures=0

cleanup() {
    local status=$?
    trap - EXIT
    if test "${status}" -ne 0; then
        for log in "${TMPDIR}"/*.log; do
            test ! -f "${log}" || cat "${log}"
        done
    fi
    test -z "${snapshot_pid}" || kill -TERM "${snapshot_pid}" 2>/dev/null || true
    exit "${status}"
}
trap cleanup EXIT

source_sql() { timeout 15s psql -AtqX -v ON_ERROR_STOP=1 -d "${PGCOPYDB_SOURCE_PGURI}" -c "$1"; }
target_sql() { timeout 15s psql -AtqX -v ON_ERROR_STOP=1 -d "${PGCOPYDB_TARGET_PGURI}" -c "$1"; }
origin() { target_sql "select pg_replication_origin_progress('pgcopydb', false)"; }
digest() { echo "select count(*), md5(string_agg(row(id, v)::text, ',' order by id)) from cl where $1"; }

# commit_lsn <xid>: the COMMIT LSN receive spooled for that transaction
commit_lsn() {
    local file lsn
    for file in "${XDG_DATA_HOME}/pgcopydb"/*-output.db; do
        lsn=$(sqlite3 -readonly -init /dev/null -batch -noheader -list "${file}" \
            "select printf('%X/%X', lsn >> 32, lsn & 4294967295) from output where xid = $1 and action = 'C'")
        if test -n "${lsn}"; then echo "${lsn}"; return; fi
    done
    echo "FAIL: no COMMIT spooled for xid $1" >&2
    return 1
}

# spool <sql>: run a transaction on the source and spool it, prints its COMMIT LSN
spool() {
    local xid
    xid=$(source_sql "begin; select pg_current_xact_id(); $1; commit")
    timeout 60s pgcopydb stream prefetch --resume --endpos "$(source_sql 'select pg_current_wal_flush_lsn()')" >&2
    commit_lsn "${xid}"
}

check() {
    if test "$2" = "$3"; then
        echo "OK   $1: $3"
    else
        echo "FAIL $1: expected $2, got $3"
        failures=$((failures + 1))
    fi
}

pgcopydb ping
source_sql 'drop table if exists cl; create table cl (id integer primary key, v text)'
source_sql "insert into cl select i, md5(i::text) from generate_series(1, 10) i"
target_sql 'drop table if exists cl'
pgcopydb snapshot --follow --plugin pgoutput >"${TMPDIR}/snapshot.out" &
snapshot_pid=$!
deadline=$((SECONDS + 60))
while ! test -s "${TMPDIR}/snapshot.out"; do
    kill -0 "${snapshot_pid}"
    test "${SECONDS}" -lt "${deadline}"
    sleep 0.1
done
pgcopydb stream setup
pgcopydb clone --drop-if-exists
kill -TERM "${snapshot_pid}"
wait "${snapshot_pid}" || true
snapshot_pid=
pgcopydb stream sentinel set apply

target_sql "create function cl_stall() returns trigger language plpgsql as \$\$
    begin perform pg_sleep(300); return null; end \$\$;
    create constraint trigger cl_stall after insert on cl deferrable initially deferred
    for each row when (new.v = 'stall') execute function cl_stall();
    alter table cl enable always trigger cl_stall"
commit_lsn=$(spool "insert into cl values (1001, 'stall')")
pgcopydb stream sentinel set endpos "${commit_lsn}"
origin_before=$(origin)

# timeout's own exit status, 124, means the apply never noticed
status=0
timeout -k 10s 60s gdb -q -batch \
    -x /usr/src/pgcopydb/drop-connection.gdb \
    --args pgcopydb stream catchup --resume --endpos "${commit_lsn}" >"${TMPDIR}/gdb.log" 2>&1 || status=$?
grep -E 'Terminated|ERROR|FATAL' "${TMPDIR}/gdb.log" | cut -c1-300 || true
grep -q 'Terminated target backend' "${TMPDIR}/gdb.log"
check "apply exits after losing the target connection" "failed" \
    "$(case ${status} in 0) echo succeeded ;; 124|137) echo hung ;; *) echo failed ;; esac)"
check "origin after the lost connection" "${origin_before}" "$(origin)"

target_sql 'drop trigger cl_stall on cl'
timeout 60s pgcopydb stream catchup --resume --endpos "${commit_lsn}"
check "origin after resume" "${commit_lsn}" "$(origin)"
check "rows after resume" "$(source_sql "$(digest 'id > 1000')")" "$(target_sql "$(digest 'id > 1000')")"

pgcopydb stream cleanup
echo "RESULT failures=${failures}"
test "${failures}" -eq 0
