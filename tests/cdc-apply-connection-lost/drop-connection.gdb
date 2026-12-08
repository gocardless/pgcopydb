set pagination off
set confirm off
python
import os
import subprocess

target = os.environ["PGCOPYDB_TARGET_PGURI"]


def target_sql(sql):
    return subprocess.run(
        ["psql", "-AtqX", "-v", "ON_ERROR_STOP=1", "-d", target, "-c", sql],
        check=True, capture_output=True, text=True, timeout=30,
    ).stdout.strip()


class DropConnection(gdb.Breakpoint):
    """Terminates the apply's target backend while a pipeline sync waits on it.

    It stops in the PQflush() that starts each pass of the sync loop, so the
    backend's FATAL message and the end of the connection are both waiting on
    the socket before the loop reads again: the first read returns the
    message, the next one finds the connection closed, and libpq drops the
    unparsed message with it.
    """

    terminated = False

    def stop(self):
        if self.terminated:
            return False
        caller = gdb.selected_frame().older()
        if caller is None or caller.name() != "pgsql_sync_pipeline":
            return False
        pid = target_sql(
            "select pid from pg_stat_activity"
            " where application_name like 'pgcopydb%' and wait_event = 'PgSleep'"
        )
        if not pid:
            return False
        target_sql(f"select pg_terminate_backend({pid}, 10000)")
        self.terminated = True
        gdb.write(f"Terminated target backend {pid} during the pipeline sync\n")
        return False


drop = DropConnection("PQflush")
end
run
python
if not drop.terminated:
    raise gdb.GdbError("the apply never waited on a stalled backend in a pipeline sync")
end
quit $_exitcode
