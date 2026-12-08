#!/usr/bin/env python3
"""Compare the pgwire pollyd build against an isolated PostgreSQL using libpq."""

import argparse
from contextlib import ExitStack, contextmanager
import ctypes as c
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import tempfile
import time

INT8, NUMERIC = 20, 1700
COMMAND_OK, TUPLES_OK, FATAL_ERROR, PIPELINE_SYNC, PIPELINE_ABORTED = 1, 2, 7, 10, 11
IDLE, IN_TRANSACTION, IN_ERROR = 0, 2, 3
VALUES = (
    (9223372036854775806, b"-123456789012345678901234567890123456.7890"),
    (2, b"0.0000"),
    (3, b"0.0001"),
    (4, b"2.50e+4"),
    (5, None),
)


def require(condition, message):
    if not condition:
        raise AssertionError(message)


class Libpq:
    def __init__(self, library):
        self.library = c.CDLL(str(library))
        ptr, text, integer, oid = c.c_void_p, c.c_char_p, c.c_int, c.c_uint
        ints, texts, oids = c.POINTER(integer), c.POINTER(text), c.POINTER(oid)
        signatures = {
            "connectdb": (ptr, text), "status": (integer, ptr), "errorMessage": (text, ptr),
            "finish": (None, ptr), "clear": (None, ptr),
            "exec": (ptr, ptr, text), "resultStatus": (integer, ptr),
            "resultErrorMessage": (text, ptr), "prepare": (ptr, ptr, text, text, integer, oids),
            "describePrepared": (ptr, ptr, text),
            "execPrepared": (ptr, ptr, text, integer, texts, ints, ints, integer),
            "enterPipelineMode": (integer, ptr), "exitPipelineMode": (integer, ptr),
            "sendQueryParams": (integer, ptr, text, integer, oids, texts, ints, ints, integer),
            "pipelineSync": (integer, ptr), "sendFlushRequest": (integer, ptr),
            "flush": (integer, ptr), "socket": (integer, ptr), "consumeInput": (integer, ptr),
            "isBusy": (integer, ptr), "getResult": (ptr, ptr), "transactionStatus": (integer, ptr),
            "cmdStatus": (text, ptr), "resultErrorField": (text, ptr, integer),
            "nparams": (integer, ptr), "paramtype": (oid, ptr, integer),
            "nfields": (integer, ptr), "ntuples": (integer, ptr), "ftype": (oid, ptr, integer),
            "fformat": (integer, ptr, integer), "fmod": (integer, ptr, integer),
            "getisnull": (integer, ptr, integer, integer),
            "getlength": (integer, ptr, integer, integer),
            "getvalue": (ptr, ptr, integer, integer),
        }
        for name, (result, *args) in signatures.items():
            function = getattr(self.library, "PQ" + name)
            function.restype, function.argtypes = result, args
            setattr(self, name, function)

    @contextmanager
    def connection(self, port, database, process):
        deadline = time.monotonic() + 15
        while True:
            connection = self.connectdb(
                f"host=127.0.0.1 port={port} user=tester dbname={database} "
                "sslmode=disable connect_timeout=2".encode()
            )
            if self.status(connection) == 0:
                break
            message = self.errorMessage(connection).decode()
            self.finish(connection)
            if process.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError(message)
            time.sleep(0.05)
        try:
            yield Client(self, connection)
        finally:
            self.finish(connection)


class Client:
    def __init__(self, pq, connection):
        self.pq, self.connection = pq, connection

    @contextmanager
    def result(self, function, *args):
        result = function(self.connection, *args)
        if not result:
            raise RuntimeError(self.pq.errorMessage(self.connection).decode())
        try:
            require(self.pq.resultStatus(result) in (1, 2),
                    self.pq.resultErrorMessage(result).decode())
            yield result
        finally:
            self.pq.clear(result)

    def sql(self, query):
        with self.result(self.pq.exec, query.encode()) as result:
            return self.rows(result)

    def prepare(self, name, query, oids=()):
        array = (c.c_uint * len(oids))(*oids) if oids else None
        with self.result(self.pq.prepare, name, query.encode(), len(oids), array):
            pass
        with self.result(self.pq.describePrepared, name) as result:
            return tuple(self.pq.paramtype(result, i) for i in range(self.pq.nparams(result)))

    def execute(self, name, values, binary=False):
        params = (c.c_char_p * len(values))(*(value for value, _ in values))
        counts = (c.c_int * len(values))(*(len(value or b"") for value, _ in values))
        formats = (c.c_int * len(values))(*(format_code for _, format_code in values))
        with self.result(self.pq.execPrepared, name, len(values), params, counts, formats,
                         int(binary)) as result:
            fields = tuple((self.pq.ftype(result, i), self.pq.fformat(result, i),
                            self.pq.fmod(result, i)) for i in range(self.pq.nfields(result)))
            return fields, self.rows(result)

    def rows(self, result):
        pq = self.pq
        return [
            tuple(None if pq.getisnull(result, row, col) else
                  c.string_at(pq.getvalue(result, row, col), pq.getlength(result, row, col))
                  for col in range(pq.nfields(result)))
            for row in range(pq.ntuples(result))
        ]


class Pipeline:
    """A libpq pipeline with one expected result per statement and per Sync."""

    def __init__(self, client):
        self.client = client
        self.pq, self.connection = client.pq, client.connection

    def check(self, function, *args):
        require(function(self.connection, *args) == 1,
                self.pq.errorMessage(self.connection).decode())

    def __enter__(self):
        self.check(self.pq.enterPipelineMode)
        return self

    def __exit__(self, exc_type, *_):
        if exc_type is None:
            self.check(self.pq.exitPipelineMode)

    def send(self, sql, *values):
        params = (c.c_char_p * len(values))(*(str(value).encode() for value in values))
        self.check(self.pq.sendQueryParams, sql.encode(), len(params),
                   None, params, None, None, 0)

    def read_results(self, total):
        deadline = time.monotonic() + 10
        results = []
        while len(results) < total:
            self.check(self.pq.consumeInput)
            while self.pq.isBusy(self.connection):
                ready, _, _ = select.select([self.pq.socket(self.connection)], [], [],
                                            max(0, deadline - time.monotonic()))
                require(ready, f"pipeline result timeout after {results!r}")
                self.check(self.pq.consumeInput)
            result = self.pq.getResult(self.connection)
            if not result:
                require(time.monotonic() < deadline, f"missing pipeline result after {results!r}")
                continue
            try:
                results.append((
                    self.pq.resultStatus(result),
                    self.pq.resultErrorField(result, ord("C")),
                    self.pq.cmdStatus(result),
                    self.client.rows(result),
                ))
            finally:
                self.pq.clear(result)
        return results

    def flush(self, count):
        self.check(self.pq.sendFlushRequest)
        require(self.pq.flush(self.connection) == 0, "pipeline flush failed")
        return self.read_results(count)

    def sync(self):
        self.check(self.pq.pipelineSync)

    def batch(self, statements):
        for sql, *values in statements:
            self.send(sql, *values)
        self.sync()
        result = self.read_results(len(statements) + 1)
        return result, self.pq.transactionStatus(self.connection)


def run_pipeline_cases(writer, observer):
    writer.sql("CREATE TABLE pipeline_items (id BIGINT PRIMARY KEY, tally BIGINT NOT NULL)")
    insert = "INSERT INTO pipeline_items VALUES ($1, $2)"
    lookup = "SELECT tally FROM pipeline_items WHERE id = $1"
    snapshot = "SELECT id, tally FROM pipeline_items ORDER BY id"
    batch_fail_states = [COMMAND_OK, FATAL_ERROR, PIPELINE_ABORTED, PIPELINE_SYNC]
    observed = {}

    def check(label, result, statuses, transaction):
        responses, status = result
        codes = [item[0] for item in responses]
        require((codes, status) == (statuses, transaction), f"{label}: {result!r}")
        observed[label] = result
        return responses

    with Pipeline(writer) as pipe:
        pipe.send(insert, 1, 10)
        pipe.send(lookup, 1)
        before_sync = pipe.flush(2)
        require(before_sync[-1][3] == [(b"10",)], f"read-your-writes failed: {before_sync!r}")
        observed["Flush returns results before Sync"] = before_sync
        require(observer.sql(snapshot) == [], "Flush committed the transaction early")
        check("implicit commit on Sync", pipe.batch([]), [PIPELINE_SYNC], IDLE)
        require(observer.sql(snapshot) == [(b"1", b"10")], "Sync did not commit")

        # Queue the following group before reading the first one. Recovery is
        # scoped to its Sync even when the client has more requests in flight.
        for sql, *values in [(insert, 2, 20), (insert, 1, 100), (insert, 3, 30)]:
            pipe.send(sql, *values)
        pipe.sync()
        pipe.send(insert, 4, 40)
        pipe.sync()
        responses = pipe.read_results(6)
        failed = check("execution error, skip and recovery across queued Syncs",
                       (responses, pipe.pq.transactionStatus(pipe.connection)),
                       batch_fail_states + [COMMAND_OK, PIPELINE_SYNC], IDLE)
        require(failed[1][1] == b"23505", f"unexpected duplicate key SQLSTATE: {failed!r}")
        require(observer.sql(snapshot) == [(b"1", b"10"), (b"4", b"40")],
                "implicit failure leaked rows or skipped the next batch")

        parse_error = check("parse error rolls back implicit writes", pipe.batch(
            [(insert, 5, 50), ("SELECT (",), (insert, 6, 60)]), batch_fail_states, IDLE)
        require(parse_error[1][1] == b"42601", f"unexpected syntax SQLSTATE: {parse_error!r}")

        check("explicit BEGIN survives Sync", pipe.batch(
            [("BEGIN",), (insert, 7, 70)]), [COMMAND_OK, COMMAND_OK, PIPELINE_SYNC],
            IN_TRANSACTION)
        require(observer.sql(snapshot) == [(b"1", b"10"), (b"4", b"40")],
                "Sync promoted an explicit transaction to committed")
        check("explicit COMMIT", pipe.batch(
            [(lookup, 7), ("COMMIT",)]), [TUPLES_OK, COMMAND_OK, PIPELINE_SYNC], IDLE)
        require(observer.sql(snapshot) == [(b"1", b"10"), (b"4", b"40"), (b"7", b"70")],
                "explicit COMMIT did not persist exactly the expected rows")

        check("explicit ROLLBACK", pipe.batch(
            [("BEGIN",), (insert, 8, 80), ("ROLLBACK",)]),
            [COMMAND_OK, COMMAND_OK, COMMAND_OK, PIPELINE_SYNC], IDLE)
        check("explicit failure persists across Sync", pipe.batch(
            [("BEGIN",), (insert, 9, 90), (insert, 1, 100), ("ROLLBACK",)]),
            [COMMAND_OK] + batch_fail_states, IN_ERROR)
        rejected = check("aborted transaction rejects work", pipe.batch(
            [(lookup, 9)]), [FATAL_ERROR, PIPELINE_SYNC], IN_ERROR)
        require(rejected[0][1] == b"25P02", f"unexpected failed transaction SQLSTATE: {rejected!r}")
        recovered = check("COMMIT of failed transaction rolls back", pipe.batch(
            [("COMMIT",), (insert, 10, 100)]), [COMMAND_OK, COMMAND_OK, PIPELINE_SYNC], IDLE)
        require(recovered[0][2] == b"ROLLBACK", f"aborted COMMIT tag: {recovered!r}")

    observed["observer sees only committed rows"] = observer.sql(snapshot)
    require(observed["observer sees only committed rows"] ==
            [(b"1", b"10"), (b"4", b"40"), (b"7", b"70"), (b"10", b"100")],
            "observer saw wrong rows after rollback and recovery")
    return observed


def run_cases(client, pg_numeric_payloads=None):
    results = {}
    client.sql("CREATE TABLE amounts (id BIGINT PRIMARY KEY, amount NUMERIC(40,4))")
    results["inferred INSERT types"] = client.prepare(
        b"insert_inferred", "INSERT INTO amounts (id, amount) VALUES ($1, $2)"
    )
    results["explicit INSERT types"] = client.prepare(
        b"insert_amount", "INSERT INTO amounts (id, amount) VALUES ($1, $2)", (INT8, NUMERIC)
    )
    require(results["explicit INSERT types"] == (INT8, NUMERIC), "unexpected INSERT OIDs")
    require(results["inferred INSERT types"] == (INT8, NUMERIC), "unexpected inferred INSERT OIDs")
    for index, (identifier, value) in enumerate(VALUES):
        name = b"insert_amount" if index == 0 else b"insert_inferred"
        client.execute(name, ((str(identifier).encode(), 0), (value, 0)))

    key = str(VALUES[0][0]).encode()
    numeric = VALUES[0][1]
    results["inferred BIGINT"] = client.prepare(b"by_id", "SELECT id, amount FROM amounts WHERE id = $1")
    results["inferred NUMERIC"] = client.prepare(
        b"by_amount", "SELECT id FROM amounts WHERE amount = $1"
    )
    results["explicit NUMERIC"] = client.prepare(
        b"by_typed_amount", "SELECT id FROM amounts WHERE amount = $1", (NUMERIC,)
    )
    results["cast to BIGINT"] = client.prepare(b"cast_id", "SELECT CAST($1 AS BIGINT)")
    for label, oid in (("inferred BIGINT", INT8), ("inferred NUMERIC", NUMERIC),
                       ("explicit NUMERIC", NUMERIC), ("cast to BIGINT", INT8)):
        require(results[label] == (oid,), f"{label}: expected OID {oid}, got {results[label]}")
    for name in (b"by_amount", b"by_typed_amount"):
        result = client.execute(name, ((numeric, 0),), binary=True)
        require(result[1] == [(struct.pack("!q", VALUES[0][0]),)], f"NUMERIC did not round-trip: {result}")
        results[name.decode()] = result

    results["binary BIGINT and NUMERIC"] = client.execute(b"by_id", ((key, 0),), binary=True)
    results["text NUMERIC scale"] = client.execute(b"by_id", ((key, 0),))
    results["binary BIGINT input"] = client.execute(
        b"by_id", ((struct.pack("!q", VALUES[0][0]), 1),), binary=True
    )
    require(results["text NUMERIC scale"][1] == [(key, numeric)], "decimal digits changed")
    require(results["binary BIGINT and NUMERIC"][0] ==
            ((INT8, 1, -1), (NUMERIC, 1, ((40 << 16) | 4) + 4)), "binary field metadata differs")
    require(results["binary BIGINT input"] == results["binary BIGINT and NUMERIC"],
            "BIGINT binary bind differs")

    client.prepare(b"all_amounts", "SELECT id, amount FROM amounts ORDER BY id")
    results["binary results including zero, exponent and NULL"] = client.execute(
        b"all_amounts", (), binary=True
    )
    rows = results["binary results including zero, exponent and NULL"][1]
    require(len(rows) == 5 and rows[3][1] is None, "NULL did not round-trip")
    pg_payloads = pg_numeric_payloads if pg_numeric_payloads is not None else rows
    for key_raw, numeric_raw in pg_payloads:
        if numeric_raw is None:
            continue
        result = client.execute(b"by_amount", ((numeric_raw, 1),), binary=True)
        require(result[1] == [(key_raw,)], f"binary NUMERIC bind did not match stored value: {result}")
        results[f"binary NUMERIC input {struct.unpack('!q', key_raw)[0]}"] = result
    return results, rows


def port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


@contextmanager
def server(command, cwd, log, env=None):
    with log.open("w") as output:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            yield process
        except Exception:
            output.flush()
            print(f"--- {log.name} ---\n{log.read_text()}", flush=True)
            raise
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
    parser.add_argument("--pg-config", type=Path, default=Path("pg_config"))
    parser.add_argument("--libpq", type=Path, help="override the library reported by pg_config")
    options = parser.parse_args()
    pg_config = str(options.pg_config)
    pg_bin = Path(subprocess.check_output([pg_config, "--bindir"], text=True).strip())
    lib_dir = Path(subprocess.check_output([pg_config, "--libdir"], text=True).strip())
    libraries = [lib_dir / name for name in ("libpq.dylib", "libpq.so", "libpq.so.5")]
    library = options.libpq or next((path for path in libraries if path.is_file()), None)
    if library is None:
        parser.error("libpq not found in pg_config --libdir; specify --libpq")
    pq = Libpq(library)

    with tempfile.TemporaryDirectory(prefix="pgwire-") as scratch, ExitStack() as stack:
        work = Path(scratch)
        data = work / "pg"
        subprocess.run([pg_bin / "initdb", "-A", "trust", "-U", "tester", "--no-locale",
                        "-E", "UTF8", "-D", data], check=True, stdout=subprocess.DEVNULL)
        pg_port, polly_port, http_port = port(), port(), port()
        postgres = stack.enter_context(server(
            [pg_bin / "postgres", "-D", data, "-h", "127.0.0.1", "-p", str(pg_port), "-k", work],
            work, work / "postgres.log"
        ))
        pollyd = stack.enter_context(server(
            [options.pollyd.resolve(), "--pg-port", str(polly_port),
             "--http-addr", f"127.0.0.1:{http_port}"],
            work, work / "pollyd.log", {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
        ))

        with pq.connection(pg_port, "postgres", postgres) as reference:
            version = reference.sql("SHOW server_version")[0][0].decode()
            expected, pg_numeric_payloads = run_cases(reference)
            with pq.connection(pg_port, "postgres", postgres) as observer:
                expected_pipeline = run_pipeline_cases(reference, observer)
        with pq.connection(polly_port, "postgres", pollyd) as polly:
            for engine in ("memory", "file", "pollytree"):
                polly.sql(f"CREATE DATABASE compare_{engine} ENGINE {engine}")
        for engine in ("memory", "file", "pollytree"):
            with pq.connection(polly_port, f"compare_{engine}", pollyd) as client:
                actual, _ = run_cases(client, pg_numeric_payloads)
                with pq.connection(polly_port, f"compare_{engine}", pollyd) as observer:
                    actual_pipeline = run_pipeline_cases(client, observer)
            actual.update(actual_pipeline)
            for label, result in (expected | expected_pipeline).items():
                actual_result = actual[label]
                require(actual_result == result,
                        f"{engine} {label}\nPostgreSQL: {result!r}\npollyd: {actual_result!r}")
            print(f"{engine}: {len(expected_pipeline)} pipeline and {len(expected)} scalar checks "
                  f"matched PostgreSQL {version}", flush=True)


if __name__ == "__main__":
    main()
