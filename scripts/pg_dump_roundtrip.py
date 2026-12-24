#!/usr/bin/env python3
"""Round-trip plain SQL and custom PostgreSQL archives on each PollyDB engine."""
import argparse
import os
import re
import select
import socket
from socketserver import BaseRequestHandler, ThreadingTCPServer
from pathlib import Path
from queue import SimpleQueue
import subprocess
import tempfile
from threading import Event, Thread

from pgwire_compare import COMMAND_OK, COPY_IN, Libpq
from pgwire_meta import PASSWORDS, check_error, connect, daemon


DATABASE_OBJECTS = (
    "CREATE TABLE accounts (id BIGINT, code VARCHAR(40) NOT NULL UNIQUE)",
    "ALTER TABLE accounts ADD CONSTRAINT accounts_uid PRIMARY KEY (id)",
    "CREATE SCHEMA inventory",
    "CREATE TABLE inventory.orders (id BIGINT PRIMARY KEY, "
    "account_id BIGINT NOT NULL, amount NUMERIC(12,2) DEFAULT 0, note VARCHAR(80), "
    "CONSTRAINT amount_positive CHECK (amount >= 0), "
    "CONSTRAINT orders_account_fk FOREIGN KEY (account_id) REFERENCES accounts(id) ON DELETE CASCADE)",
    "CREATE INDEX orders_account_idx ON inventory.orders (account_id, amount)",
    "CREATE TABLE inventory.shipments (id BIGINT PRIMARY KEY, order_id BIGINT NOT NULL, "
    "CONSTRAINT shipments_order_fk FOREIGN KEY (order_id) REFERENCES inventory.orders(id))",
    "CREATE TABLE public.regions (id BIGINT PRIMARY KEY, label VARCHAR(20))",
    "CREATE VIEW public.order_report AS SELECT id, amount FROM inventory.orders",
    "CREATE SEQUENCE inventory.order_seq START WITH 7 INCREMENT BY 3 MINVALUE 1 MAXVALUE 100 CYCLE",
    "CREATE SEQUENCE inventory.untouched START WITH 18 INCREMENT BY 5",
    "INSERT INTO accounts VALUES (1,'first'), (2,'second')",
    r"INSERT INTO inventory.orders VALUES (10,1,19.25,E'中文\tline\nnext'), (11,2,DEFAULT,NULL)",
    "INSERT INTO inventory.shipments VALUES (101,11), (102,11)",
    "INSERT INTO regions VALUES (1,'north'), (2,'south')",
)


def run_client(binary, port, database, *args, expected_error=None):
    conninfo = f"host=127.0.0.1 port={port} dbname={database} user=root sslmode=disable"
    result = subprocess.run(
        [binary, "-w", "-d", conninfo, *args], text=True, capture_output=True, timeout=60,
        env={**os.environ, "PGPASSWORD": PASSWORDS["root"], "LC_ALL": "C"},
    )
    if expected_error is not None:
        assert result.returncode != 0 and expected_error in result.stderr, result.stderr
    else:
        assert result.returncode == 0, (binary, database, result.stdout, result.stderr)
    return result


class DumpWorkerGate(ThreadingTCPServer):
    """Pause worker connections until the concurrent write is committed."""

    daemon_threads = True

    def __init__(self, upstream):
        super().__init__(("127.0.0.1", 0), DumpConnection)
        self.upstream = upstream
        self.leader = None
        self.connection_count = 0
        self.worker_waiting = Event()
        self.release_workers = Event()
        self.worker_snapshots = SimpleQueue()

    def get_request(self):
        connection, address = super().get_request()
        if self.leader is None:
            self.leader = connection
        self.connection_count += 1
        return connection, address


class DumpConnection(BaseRequestHandler):
    def handle(self):
        server = self.server
        worker = self.request is not server.leader
        if worker:
            server.worker_waiting.set()
            if not server.release_workers.wait(30):
                return
        snapshot_seen = False
        tail = b""
        with socket.create_connection(server.upstream) as upstream:
            peers = {self.request: upstream, upstream: self.request}
            while True:
                readable, _, _ = select.select(list(peers), [], [])
                for source in readable:
                    data = source.recv(65536)
                    if not data:
                        return
                    if worker and not snapshot_seen and source is self.request:
                        window = tail + data
                        match = re.search(rb"SET TRANSACTION SNAPSHOT '([0-9a-f]{32})'", window)
                        if match:
                            server.worker_snapshots.put(match[1])
                            snapshot_seen = True
                        tail = window[-96:]
                    peers[source].sendall(data)


def parallel_dump(bindir, work, port, writer, source, engine):
    archive = work / f"{engine}.dir"
    log = work / f"{engine}-parallel-dump.log"
    with DumpWorkerGate(("127.0.0.1", port)) as gate, log.open("w+") as stderr:
        thread = Thread(target=gate.serve_forever, daemon=True)
        thread.start()
        try:
            conninfo = (
                f"host=127.0.0.1 port={gate.server_address[1]} dbname={source} "
                "user=root sslmode=disable"
            )
            args = [bindir / "pg_dump", "-w", "-Fd", "-j", "4", "--verbose",
                    "--no-privileges", "-d", conninfo, "-f", archive]
            env = {**os.environ, "PGPASSWORD": PASSWORDS["root"], "LC_ALL": "C"}
            with subprocess.Popen(args, env=env, stderr=stderr) as dump:
                try:
                    assert gate.worker_waiting.wait(15), log.read_text()
                    writer.sql("BEGIN")
                    writer.sql("UPDATE accounts SET code = 'after_snapshot' WHERE id = 1")
                    writer.sql("UPDATE inventory.orders SET note = 'after_snapshot' WHERE id = 10")
                    writer.sql("INSERT INTO inventory.shipments VALUES (103,11)")
                    writer.sql("UPDATE regions SET label = 'after_snapshot' WHERE id = 1")
                    writer.sql("SELECT pg_catalog.setval('inventory.order_seq', 31, true)")
                    writer.sql("COMMIT")
                    assert writer.sql("SELECT code FROM accounts WHERE id = 1") == [(b"after_snapshot",)]
                    assert writer.sql("SELECT NEXT VALUE FOR inventory.order_seq FROM singlerow") == [(b"34",)]
                    gate.release_workers.set()
                    assert dump.wait(timeout=60) == 0, log.read_text()
                finally:
                    if dump.poll() is None:
                        dump.kill()
        finally:
            gate.release_workers.set()
            gate.shutdown()
            thread.join()
    assert gate.connection_count == 5, (gate.connection_count, log.read_text())
    assert gate.worker_snapshots.qsize() == 4, log.read_text()
    tokens = {gate.worker_snapshots.get_nowait() for _ in range(4)}
    assert len(tokens) == 1, log.read_text()
    assert (archive / "toc.dat").is_file()
    return archive


def check_engine(pq, bindir, work, port, process, engine):
    source = f"dump_{engine}"
    plain_target, archive_target = f"restore_{engine}", f"archive_{engine}"
    parallel_target = f"parallel_{engine}"
    directory_target = f"directory_{engine}"
    with connect(pq, port, process) as admin:
        admin.sql(f"CREATE DATABASE {source} ENGINE {engine}")
        admin.sql(f"CREATE DATABASE {plain_target} ENGINE {engine}")
        admin.sql(f"CREATE DATABASE {archive_target} ENGINE {engine}")
        admin.sql(f"CREATE DATABASE {parallel_target} ENGINE {engine}")
        admin.sql(f"CREATE DATABASE {directory_target} ENGINE {engine}")
    with connect(pq, port, process, database=source) as src:
        for sql in DATABASE_OBJECTS:
            src.sql(sql)
        for value in (b"7", b"10"):
            assert src.sql("SELECT NEXT VALUE FOR inventory.order_seq FROM singlerow") == [(value,)]
        accounts = src.sql("SELECT id, code FROM accounts ORDER BY id")
        orders = src.sql("SELECT id, account_id, amount, note FROM inventory.orders ORDER BY id")
    dump = work / f"{engine}.sql"
    run_client(bindir / "pg_dump", port, source, "--no-owner", "--no-privileges", "-f", dump)
    sql = dump.read_text()
    for expected in (
        "CREATE TABLE public.accounts", "CREATE TABLE inventory.orders",
        "COPY inventory.orders", "accounts_uid PRIMARY KEY (id)", "FOREIGN KEY (account_id)",
        "CREATE INDEX orders_account_idx", "CREATE SEQUENCE inventory.order_seq",
        "CREATE VIEW public.order_report",
        "pg_catalog.setval('inventory.order_seq', 10, true)",
        "pg_catalog.setval('inventory.untouched', 18, false)",
    ):
        assert expected in sql, (engine, expected, sql)

    run_client(bindir / "psql", port, plain_target, "-X", "-v", "ON_ERROR_STOP=1", "-f", dump)
    check_restored(pq, bindir, port, process, plain_target, accounts, orders)
    print(f"{engine}: plain pg_dump and psql round trip passed", flush=True)

    archive = work / f"{engine}.dump"
    run_client(bindir / "pg_dump", port, source, "-Fc", "--no-privileges", "-f", archive)
    contents = subprocess.check_output(
        [bindir / "pg_restore", "--list", archive], text=True, timeout=60,
        env={**os.environ, "LC_ALL": "C"},
    )
    for expected in (
        "Format: CUSTOM", f"dbname: {source}", "TABLE DATA public accounts",
        "TABLE DATA inventory orders",
        "CONSTRAINT public accounts accounts_uid", "FK CONSTRAINT inventory orders orders_account_fk",
        "INDEX inventory orders_account_idx", "VIEW public order_report",
        "SEQUENCE inventory order_seq", "SEQUENCE SET inventory order_seq",
        "SEQUENCE SET inventory untouched",
    ):
        assert expected in contents, (engine, expected, contents)
    run_client(bindir / "pg_restore", port, archive_target, "--exit-on-error", "--no-owner",
               "--no-privileges", archive)
    check_restored(pq, bindir, port, process, archive_target, accounts, orders)
    print(
        f"{engine}: custom archive and direct pg_restore verified rows, constraints, indexes, and sequences",
        flush=True,
    )

    parallel = run_client(
        bindir / "pg_restore", port, parallel_target, "-j", "4", "--verbose",
        "--exit-on-error", "--no-owner", "--no-privileges", archive,
    )
    peak_loads = check_parallel_dependencies(parallel.stderr)
    check_restored(pq, bindir, port, process, parallel_target, accounts, orders)
    check_same_table_conflict(pq, port, process, parallel_target)
    print(
        f"{engine}: pg_restore -j 4 verified with {peak_loads} overlapping table loads",
        flush=True,
    )

    with connect(pq, port, process, database=source) as writer:
        directory = parallel_dump(bindir, work, port, writer, source, engine)
    restored = run_client(
        bindir / "pg_restore", port, directory_target, "-j", "4", "--verbose",
        "--exit-on-error", "--no-owner", "--no-privileges", directory,
    )
    check_parallel_dependencies(restored.stderr)
    check_restored(pq, bindir, port, process, directory_target, accounts, orders)
    print(f"{engine}: four pg_dump workers read the pre-write snapshot and the directory archive restored",
          flush=True)

    if engine == "memory":
        check_snapshot_lifetime(pq, port, process, source, directory_target)
        with connect(pq, port, process, database=source) as src:
            src.sql("CREATE SEQUENCE inventory.unbounded_cycle START WITH 10 MAXVALUE 12 CYCLE")
        run_client(bindir / "pg_dump", port, source, "--no-owner", "--no-privileges",
                   "-f", work / "unbounded-cycle.sql",
                   expected_error="without an explicit cycle bound")


def check_snapshot_lifetime(pq, port, process, source, other):
    def begin(reader):
        reader.sql("BEGIN")
        reader.sql("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")

    with connect(pq, port, process, database=source) as leader:
        begin(leader)
        [(token,)] = leader.sql("SELECT pg_catalog.pg_export_snapshot()")
        assert re.fullmatch(rb"[0-9a-f]{32}", token)
        import_sql = f"SET TRANSACTION SNAPSHOT '{token.decode()}'"
        with connect(pq, port, process, database=other) as external:
            begin(external)
            check_error(external, import_sql, b"22023")
        with connect(pq, port, process, database=source) as reader:
            begin(reader)
            reader.sql("SELECT id FROM accounts")
            check_error(reader, import_sql, b"25001")
            reader.sql("ROLLBACK")
            begin(reader)
            reader.sql(import_sql)
            leader.sql("COMMIT")
            assert reader.sql("SELECT code FROM accounts WHERE id = 1") == [(b"after_snapshot",)]
            check_error(reader, "UPDATE accounts SET code = 'denied' WHERE id = 1", b"25006")
            reader.sql("ROLLBACK")
            begin(reader)
            check_error(reader, import_sql, b"22023")


def check_parallel_dependencies(log):
    started, finished = {}, {}
    active_loads, peak_loads = set(), 0
    # Parallel workers share stderr, so pg_restore's "pg_restore:" prefix and
    # message body can interleave across writes. Split on the prefix so events
    # are parsed regardless of how the worker output was interleaved.
    normalized = log.replace("pg_restore:", "\n")
    for n, line in enumerate(normalized.splitlines()):
        event = re.search(r"^\s*(launching|finished) item [0-9]+ (.+)", line)
        if event is None:
            continue
        action, item = event.groups()
        item = item.strip()
        if action == "launching":
            started[item] = n
            if item.startswith("TABLE DATA "):
                active_loads.add(item)
                peak_loads = max(peak_loads, len(active_loads))
        else:
            finished[item] = n
            active_loads.discard(item)
    assert peak_loads >= 2 and not active_loads, log
    for table in ("accounts", "orders", "shipments", "regions"):
        assert f"TABLE DATA {table}" in finished, log
    for item, dependencies in {
        "INDEX orders_account_idx": ("TABLE DATA orders",),
        "CONSTRAINT orders orders_pkey": ("TABLE DATA orders",),
        "CONSTRAINT accounts accounts_uid": ("TABLE DATA accounts",),
        "FK CONSTRAINT orders orders_account_fk": (
            "TABLE DATA orders", "TABLE DATA accounts", "CONSTRAINT accounts accounts_uid",
        ),
        "FK CONSTRAINT shipments shipments_order_fk": (
            "TABLE DATA shipments", "TABLE DATA orders", "CONSTRAINT orders orders_pkey",
        ),
    }.items():
        assert item in started and item in finished, log
        for prerequisite in dependencies:
            assert prerequisite in finished and finished[prerequisite] < started[item], log
    assert log.index('creating TABLE "inventory.orders"') < log.index('creating VIEW "public.order_report"'), log
    pre_data, _, _ = log.partition("entering main parallel loop")
    for name in ("order_seq", "untouched"):
        assert f'creating SEQUENCE "inventory.{name}"' in pre_data, log
        assert f"SEQUENCE SET {name}" in finished, log
    return peak_loads


def check_same_table_conflict(pq, port, process, database):
    def load(client, payload):
        client.sql("BEGIN")
        client.sql("TRUNCATE TABLE ONLY public.load_conflict")
        connection = client.connection
        result = pq.exec(connection, b"COPY public.load_conflict FROM STDIN")
        try:
            assert pq.resultStatus(result) == COPY_IN, pq.resultErrorMessage(result)
        finally:
            pq.clear(result)
        assert pq.putCopyData(connection, payload, len(payload)) == 1
        assert pq.putCopyEnd(connection, None) == 1
        result = pq.getResult(connection)
        try:
            assert pq.resultStatus(result) == COMMAND_OK, pq.resultErrorMessage(result)
        finally:
            pq.clear(result)
        assert pq.getResult(connection) is None

    with connect(pq, port, process, database=database) as first:
        first.sql("CREATE TABLE public.load_conflict (id BIGINT PRIMARY KEY)")
        with connect(pq, port, process, database=database) as second:
            load(first, b"1\n")
            load(second, b"2\n")
            first.sql("COMMIT")
            check_error(second, "COMMIT", b"40001")
        assert first.sql("SELECT id FROM load_conflict") == [(b"1",)]


def check_restored(pq, bindir, port, process, target, accounts, orders):
    with connect(pq, port, process, database=target) as restored:
        assert restored.sql("SELECT id, code FROM accounts ORDER BY id") == accounts
        assert restored.sql("SELECT id, account_id, amount, note FROM inventory.orders ORDER BY id") == orders
        assert restored.sql("SELECT id, amount FROM order_report ORDER BY id") == [
            (row[0], row[2]) for row in orders
        ]
        assert restored.sql("SELECT id, order_id FROM inventory.shipments ORDER BY id") == [
            (b"101", b"11"), (b"102", b"11"),
        ]
        assert restored.sql("SELECT id, label FROM regions ORDER BY id") == [
            (b"1", b"north"), (b"2", b"south"),
        ]
        check_error(restored, "INSERT INTO inventory.shipments VALUES (103,88)", b"23503")
        check_error(restored, "TRUNCATE TABLE ONLY accounts", b"0A000")
        check_error(restored, "INSERT INTO accounts VALUES (1,'duplicate id')", b"23505")
        check_error(restored, "INSERT INTO accounts VALUES (3,'first')", b"23505")
        check_error(restored, "INSERT INTO accounts VALUES (NULL,'missing id')", b"23502")
        check_error(restored, "INSERT INTO inventory.orders VALUES (12,88,1,NULL)", b"23503")
        check_error(restored, "INSERT INTO inventory.orders VALUES (12,1,-1,NULL)", b"23514")
        assert restored.sql("SELECT NEXT VALUE FOR inventory.order_seq FROM singlerow") == [(b"13",)]
        assert restored.sql("SELECT NEXT VALUE FOR inventory.untouched FROM singlerow") == [(b"18",)]
        restored.sql("SELECT pg_catalog.setval('inventory.order_seq', 100, true)")
        assert restored.sql("SELECT NEXT VALUE FOR inventory.order_seq FROM singlerow") == [(b"1",)]
        restored.sql("DELETE FROM accounts WHERE id = 1")
        assert restored.sql("SELECT id FROM inventory.orders") == [(b"11",)]
    order_details = run_client(bindir / "psql", port, target, "-X", "-c", r"\d inventory.orders").stdout
    for name in ("orders_account_idx", "(account_id, amount)", "orders_pkey", "orders_account_fk", "amount_positive"):
        assert name in order_details, order_details
    sequence_details = run_client(bindir / "psql", port, target, "-X", "-A", "-t", "-c", r"\d inventory.order_seq").stdout
    assert "bigint|7|1|100|3|yes|1" in sequence_details, sequence_details


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
    parser.add_argument("--pg-config", default="pg_config")
    args = parser.parse_args()
    bindir = Path(subprocess.check_output([args.pg_config, "--bindir"], text=True).strip())
    libdir = Path(subprocess.check_output([args.pg_config, "--libdir"], text=True).strip())
    library = next(libdir / name for name in ("libpq.dylib", "libpq.so", "libpq.so.5")
                   if (libdir / name).is_file())
    pq = Libpq(library)
    binary = args.pollyd.resolve()
    with tempfile.TemporaryDirectory(prefix="polly-pg-dump-") as tmp:
        work = Path(tmp)
        env = {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
        subprocess.run([binary, "auth-bootstrap", "root"], cwd=work, env=env,
                       input=(PASSWORDS["root"] + "\n").encode(), check=True)
        with daemon(binary, work, env, "pollyd.log") as (port, _, process):
            for engine in ("pollytree", "file", "memory"):
                check_engine(pq, bindir, work, port, process, engine)


if __name__ == "__main__":
    main()
