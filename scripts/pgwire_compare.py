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
COPY_OUT, COPY_IN = 3, 4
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
            "putCopyData": (integer, ptr, text, integer), "putCopyEnd": (integer, ptr, text),
            "getCopyData": (integer, ptr, c.POINTER(ptr), integer), "freemem": (None, ptr),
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
            "fname": (text, ptr, integer),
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

    def sql_fields(self, query):
        with self.result(self.pq.exec, query.encode()) as result:
            fields = tuple(self.pq.fname(result, i) for i in range(self.pq.nfields(result)))
            return fields, self.rows(result)

    def sql_error_state(self, query):
        result = self.pq.exec(self.connection, query.encode())
        require(result, self.pq.errorMessage(self.connection).decode())
        try:
            require(self.pq.resultStatus(result) == FATAL_ERROR, f"expected SQL failure: {query}")
            return self.pq.resultErrorField(result, ord("C"))
        finally:
            self.pq.clear(result)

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
        check("read-only implicit transaction closes on Sync", pipe.batch(
            [(lookup, 1)]), [TUPLES_OK, PIPELINE_SYNC], IDLE)

        pipe.send(lookup, 1)
        pipe.send(insert, 1, 10)
        pipe.send(lookup, 1)
        before_sync = pipe.flush(3)
        require(before_sync[0][3] == [], f"lookup before insert found rows: {before_sync!r}")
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

        check("explicit BEGIN READ WRITE survives Sync", pipe.batch(
            [("BEGIN READ WRITE",), (insert, 7, 70)]), [COMMAND_OK, COMMAND_OK, PIPELINE_SYNC],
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
    results["LIMIT/OFFSET parameter types"] = client.prepare(
        b"paged", 'SELECT id::pg_catalog.text AS "ID" FROM amounts ORDER BY id LIMIT $1 OFFSET $2'
    )
    results["LIMIT/OFFSET binary page"] = client.execute(b"paged", ((b"2", 0), (b"1", 0)), binary=True)
    results["nullable LIMIT/OFFSET"] = client.execute(b"paged", ((None, 0), (None, 0)))
    results["LIMIT ALL with preceding OFFSET"] = client.sql(
        "SELECT id FROM amounts ORDER BY id OFFSET 4 LIMIT ALL"
    )
    for clause in ("LIMIT -1", "OFFSET -1", "LIMIT TRUE", "LIMIT 'invalid'"):
        results[f"invalid pagination {clause}"] = client.sql_error_state(f"SELECT 1 {clause}")
    results["inferred TEXT cast"] = client.prepare(
        b"text_cast", 'SELECT $1::text AS "TextAlias", NULL::text, (1 + 2::int4)::int8 LIMIT 1'
    )
    results["TEXT and chained casts in binary"] = client.execute(b"text_cast", ((b"polly", 0),), binary=True)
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


def run_identifier_cases(client):
    client.sql("CREATE SCHEMA CaseRules")
    client.sql('CREATE TABLE CASERULES.CaseFold (ID INTEGER, "ID" INTEGER, "iD" INTEGER)')
    client.sql('INSERT INTO "caserules"."casefold" ("id", "ID", "iD") VALUES (1, 2, 3)')
    results = {
        "unquoted names fold across schema, table and column": client.sql_fields(
            'SELECT Id, "ID", "iD" FROM CaSeRuLeS.CaSeFoLd'
        ),
        "quoted lowercase matches the unquoted name": client.sql_fields(
            'SELECT "id" FROM CASERULES."casefold" WHERE "id" = 1'
        ),
        "quoted uppercase column cannot see a lowercase column": client.sql_error_state(
            'SELECT "Id" FROM caserules.casefold'
        ),
        "quoted uppercase cannot see a lowercase table": client.sql_error_state(
            'SELECT * FROM caserules."CASEFOLD"'
        ),
        "duplicate lowercase form rejects CREATE TABLE": client.sql_error_state(
            'CREATE TABLE "caserules"."casefold" (payload INTEGER)'
        ),
    }
    client.sql('CREATE TABLE caserules."CASEFOLD" (payload INTEGER)')
    client.sql('CREATE TABLE caserules."CaseFold" (payload INTEGER)')
    client.sql('INSERT INTO caserules."CASEFOLD" VALUES (20)')
    client.sql('INSERT INTO caserules."CaseFold" VALUES (30)')
    client.sql('UPDATE "caserules".CaseFold SET "ID" = 12 WHERE Id = 1')
    client.sql('CREATE SCHEMA "CASERULES"')
    client.sql('CREATE TABLE "CASERULES"."has.dot" ("a""b" INTEGER)')
    client.sql('INSERT INTO "CASERULES"."has.dot" VALUES (40)')
    client.sql('CREATE VIEW caserules."CASEVIEW" AS SELECT "ID", id FROM caserules.casefold')
    client.sql('CREATE TABLE caserules.checked (id INTEGER, "ID" INTEGER, CHECK ("ID" > id))')
    client.sql('INSERT INTO caserules.checked VALUES (1, 2)')
    client.sql('ALTER TABLE caserules.checked ALTER COLUMN "ID" TYPE BIGINT USING "ID" + 2')
    client.sql('CREATE TABLE caserules.Équipe$One (id INTEGER)')
    client.sql('INSERT INTO caserules."Équipe$one" VALUES (50)')
    results.update({
        "unquoted and quoted case variants coexist": (
            client.sql_fields('SELECT "id", "ID", "iD" FROM caserules.casefold'),
            client.sql_fields('SELECT payload FROM caserules."CASEFOLD"'),
            client.sql_fields('SELECT payload FROM caserules."CaseFold"'),
        ),
        "quotes and dots inside delimited names": client.sql_fields(
            'SELECT "a""b" FROM "CASERULES"."has.dot"'
        ),
        "view replay preserves the creation dialect": client.sql_fields(
            'SELECT "ID", id FROM caserules."CASEVIEW"'
        ),
        "saved CHECK distinguishes quoted uppercase columns": client.sql_error_state(
            'INSERT INTO caserules.checked VALUES (2, 1)'
        ),
        "saved USING distinguishes quoted uppercase columns": client.sql_fields(
            'SELECT "ID", id FROM caserules.checked'
        ),
        "UTF-8 letters preserve case while ASCII folds": client.sql_fields(
            'SELECT id FROM caserules.ÉQUIPE$ONE'
        ),
        "PostgreSQL catalog exposes exact case and names": client.sql(
            "SELECT c.relname FROM pg_catalog.pg_class c "
            "JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid "
            "WHERE n.nspname = 'caserules' AND c.relname LIKE 'case%' ORDER BY c.relname"
        ),
    })
    client.sql("SET SCHEMA 'caserules'")
    results["SET SCHEMA resolves the PostgreSQL schema label"] = client.sql_fields(
        'SELECT "id" FROM casefold'
    )
    client.sql("SET SCHEMA 'public'")
    client.sql('CREATE TABLE public.cache_scope (payload INTEGER)')
    client.sql('CREATE TABLE caserules.cache_scope (payload BIGINT)')
    client.sql('INSERT INTO public.cache_scope VALUES (1)')
    client.sql('INSERT INTO caserules.cache_scope VALUES (2)')
    scope_query = 'SELECT payload FROM cache_scope'
    scope_params = scope_query + ' WHERE payload = $1'
    first = (client.sql(scope_query), client.prepare(b"scope_int", scope_params))
    client.sql("SET SCHEMA 'caserules'")
    second = (client.sql(scope_query), client.prepare(b"scope_bigint", scope_params))
    client.sql("SET SCHEMA 'public'")
    results["same SQL resolves names and infers types in the current schema"] = (
        first, second, client.sql(scope_query)
    )
    return results


def run_query_compatibility_cases(client):
    client.sql("CREATE TABLE samples (id INTEGER PRIMARY KEY, qty INTEGER, label VARCHAR(20))")
    client.sql(
        "INSERT INTO samples VALUES (1, 7, 'x'), (2, 7, 'x '), "
        "(3, 9, 'y'), (4, NULL, 'z'), (5, NULL, 'z')"
    )
    results = {
        "oid casts preserve unsigned values and null": client.sql(
            "SELECT CAST('0xff' AS pg_catalog.oid), CAST(-1 AS oid), CAST(NULL AS oid)"
        ),
        "oid casts reject an out-of-range bigint": client.sql_error_state(
            "SELECT CAST(4294967296 AS pg_catalog.oid)"
        ),
        "oid casts reject a negative bigint": client.sql_error_state(
            "SELECT CAST(CAST(-1 AS bigint) AS pg_catalog.oid)"
        ),
        "oid casts reject malformed input": client.sql_error_state(
            "SELECT CAST('1.0' AS pg_catalog.oid)"
        ),
        "oid casts infer the wire parameter type": client.prepare(
            b"oid_cast", "SELECT $1::pg_catalog.oid"
        ),
        "oid casts use an unsigned four-byte wire result": client.execute(
            b"oid_cast", ((struct.pack("!I", 4294967295), 1),), binary=True
        ),
        "one message scopes catalog reads to pg_catalog": client.sql(
            "SET LOCAL search_path = pg_catalog, pg_temp; "
            "SELECT COUNT(*) FROM pg_database WHERE datname = current_database()"
        ),
        "a semicolon inside a catalog batch literal stays in the query": client.sql(
            "SET LOCAL search_path = pg_catalog, pg_temp; SELECT '前;后'"
        ),
        "catalog-qualified COUNT uses ordinary aggregate semantics": client.sql(
            "SELECT pg_catalog.count(*), pg_catalog.count(qty) FROM samples"
        ),
        "quoted catalog names can be used to browse a table": client.sql(
            'SELECT "id", "label" FROM "public"."samples" WHERE "id" = 1'
        ),
        "ordinary ORDER BY ordinal": client.sql("SELECT id FROM samples ORDER BY 1 DESC"),
        "ordinary ORDER BY output alias": client.sql(
            "SELECT id, -id AS qty FROM samples ORDER BY qty LIMIT 2"
        ),
        "ordinary ORDER BY non-selected column": client.sql("SELECT id FROM samples ORDER BY qty, id"),
        "ordinary descending defaults to NULLS FIRST": client.sql(
            "SELECT id, qty FROM samples ORDER BY qty DESC, id LIMIT 3"
        ),
        "explicit NULLS FIRST": client.sql("SELECT qty FROM samples ORDER BY qty NULLS FIRST"),
        "explicit NULLS LAST": client.sql("SELECT qty FROM samples ORDER BY qty DESC NULLS LAST"),
        "invalid ORDER BY ordinal": client.sql_error_state("SELECT id FROM samples ORDER BY 2"),
        "DISTINCT before LIMIT": client.sql(
            "SELECT DISTINCT qty AS quantity FROM samples ORDER BY quantity LIMIT 2"
        ),
        "DISTINCT grouping NULL": client.sql("SELECT DISTINCT qty FROM samples ORDER BY 1"),
        "DISTINCT unordered LIMIT": client.sql(
            "SELECT COUNT(*) FROM (SELECT DISTINCT qty FROM samples WHERE qty IS NOT NULL LIMIT 2) AS d"
        ),
        "DISTINCT VARCHAR spaces": client.sql("SELECT DISTINCT label FROM samples ORDER BY label"),
        "UNION ALL keeps duplicates": client.sql(
            "SELECT qty AS quantity FROM samples WHERE id < 3 UNION ALL "
            "SELECT qty FROM samples WHERE id = 3 UNION ALL SELECT 7 ORDER BY quantity"
        ),
        "UNION ALL name and bigint type": client.prepare(
            b"union_widen", "SELECT 1 AS ident UNION ALL SELECT 9223372036854775806::bigint"
        ),
        "UNION ALL bigint binary": client.execute(b"union_widen", (), binary=True),
        "UNION ALL unknown literals": client.sql(
            "SELECT NULL AS quantity UNION ALL SELECT 2 UNION ALL SELECT '3' ORDER BY 1"
        ),
        "UNION ALL integer literal type": client.prepare(
            b"union_integers", "SELECT 1 AS number UNION ALL SELECT 2"
        ),
        "UNION ALL integer literal binary": client.execute(b"union_integers", (), binary=True),
        "scalar empty and one-row results": client.sql(
            "SELECT (SELECT qty FROM samples WHERE id = 99), (SELECT qty FROM samples WHERE id = 3)"
        ),
        "correlated scalar subquery": client.sql(
            "SELECT s.id, (SELECT t.qty FROM samples AS t WHERE t.id = s.id + 1) AS next_qty "
            "FROM samples AS s ORDER BY s.id"
        ),
        "scalar subquery in predicate": client.sql(
            "SELECT id FROM samples WHERE qty = (SELECT qty FROM samples WHERE id = 1) ORDER BY id"
        ),
        "scalar bind type": client.prepare(
            b"scalar_id", "SELECT (SELECT qty FROM samples WHERE id = $1) AS quantity"
        ),
        "scalar bind result": client.execute(b"scalar_id", ((b"3", 0),), binary=True),
        "scalar multiple rows": client.sql_error_state("SELECT (SELECT qty FROM samples)"),
        "scalar multiple columns": client.sql_error_state("SELECT (SELECT id, qty FROM samples)"),
        "UNION ALL column count": client.sql_error_state("SELECT 1 UNION ALL SELECT 2, 3"),
        "UNION ALL mismatched types": client.sql_error_state("SELECT 1 UNION ALL SELECT TRUE"),
        "DISTINCT ORDER BY non-output": client.sql_error_state(
            "SELECT DISTINCT qty FROM samples ORDER BY id"
        ),
        "correlated EXISTS and NOT EXISTS": client.sql(
            "SELECT outer_row.id, EXISTS (SELECT 1 FROM samples AS inner_row "
            "WHERE inner_row.qty = outer_row.qty AND inner_row.id <> outer_row.id), "
            "NOT EXISTS (SELECT 1 FROM samples AS inner_row WHERE inner_row.qty = outer_row.qty) "
            "FROM samples AS outer_row ORDER BY outer_row.id"
        ),
        "EXISTS observes offset and ignores unused projection": client.sql(
            "SELECT EXISTS (SELECT 1 / 0 FROM samples WHERE id = 1), "
            "EXISTS (SELECT id FROM samples LIMIT 0), "
            "EXISTS (SELECT DISTINCT qty FROM samples WHERE qty = 7 OFFSET 1)"
        ),
        "IN subquery and empty-set three-valued logic": client.sql(
            "SELECT 7 IN (SELECT qty FROM samples), 42 IN (SELECT qty FROM samples), "
            "42 NOT IN (SELECT qty FROM samples), NULL IN (SELECT qty FROM samples WHERE id < 1), "
            "NULL::integer NOT IN (SELECT qty FROM samples WHERE id < 1)"
        ),
        "correlated IN subquery": client.sql(
            "SELECT a.id, a.qty IN (SELECT b.qty FROM samples AS b WHERE b.id > a.id) "
            "FROM samples AS a ORDER BY a.id"
        ),
        "IN subquery width validation": client.sql_error_state(
            "SELECT 1 IN (SELECT id, qty FROM samples)"
        ),
        "IN subquery incompatible types with no rows": client.sql_error_state(
            "SELECT TRUE IN (SELECT id FROM samples WHERE id < 1)"
        ),
        "IN subquery contextual literal type": client.sql("SELECT '2' IN (SELECT id FROM samples)"),
        "IN subquery parameter OID": client.prepare(
            b"subquery_member", "SELECT $1 IN (SELECT id FROM samples)"
        ),
        "IN subquery parameter result": client.execute(b"subquery_member", ((b"2", 0),), binary=True),
    }
    client.sql("CREATE TABLE join_left (id INTEGER PRIMARY KEY, grp INTEGER)")
    client.sql("CREATE TABLE join_right (id INTEGER PRIMARY KEY, grp INTEGER)")
    client.sql("INSERT INTO join_left VALUES (1, 10), (2, 10), (3, NULL), (4, 20)")
    client.sql("INSERT INTO join_right VALUES (5, 10), (6, 10), (7, NULL), (8, 30)")
    results["FULL OUTER JOIN duplicates and unmatched NULLs"] = client.sql(
        "SELECT aa.id AS left_id, bb.id AS right_id FROM join_left AS aa "
        "FULL OUTER JOIN join_right AS bb ON aa.grp = bb.grp ORDER BY left_id, right_id"
    )
    results["FULL JOIN with empty left side"] = client.sql(
        "SELECT aa.id AS left_id, bb.id AS right_id FROM "
        "(SELECT id FROM join_left WHERE id < 0) AS aa "
        "FULL JOIN join_right AS bb ON aa.id = bb.id ORDER BY right_id"
    )
    results["CROSS JOIN product"] = client.sql(
        "SELECT aa.id AS left_id, bb.id AS right_id FROM join_left AS aa "
        "CROSS JOIN join_right AS bb WHERE aa.id < 3 AND bb.id > 6 ORDER BY left_id, right_id"
    )
    results["CROSS JOIN with empty side"] = client.sql(
        "SELECT count(*) FROM join_left AS aa CROSS JOIN "
        "(SELECT id FROM join_right WHERE id < 0) AS bb"
    )
    results["CROSS JOIN feeds a subsequent LEFT JOIN"] = client.sql(
        "SELECT aa.id AS left_id, bb.id AS right_id, cc.id AS matched_id "
        "FROM join_left AS aa CROSS JOIN join_right AS bb "
        "LEFT JOIN join_left AS cc ON cc.id = aa.id + bb.id - 4 "
        "WHERE aa.id = 1 AND bb.id < 7 ORDER BY right_id"
    )
    client.sql(
        "CREATE TABLE conflict_named (id INTEGER PRIMARY KEY, tenant INTEGER, code INTEGER, "
        "qty INTEGER, CONSTRAINT named_code_key UNIQUE (tenant, code), "
        "CONSTRAINT qty_check CHECK (qty >= 0))"
    )
    client.sql("INSERT INTO conflict_named VALUES (1, 7, 8, 2)")
    results["ON CONSTRAINT named composite key"] = client.sql(
        "INSERT INTO conflict_named VALUES (2, 7, 8, 9) "
        "ON CONFLICT ON CONSTRAINT named_code_key DO UPDATE SET qty = excluded.qty "
        "WHERE excluded.qty > conflict_named.qty RETURNING id, qty"
    )
    results["ON CONSTRAINT implicit primary key"] = client.sql(
        "INSERT INTO conflict_named VALUES (1, 7, 9, 3) "
        'ON CONFLICT ON CONSTRAINT "conflict_named_pkey" DO NOTHING RETURNING id'
    )
    results["ON CONSTRAINT unknown constraint"] = client.sql_error_state(
        "INSERT INTO conflict_named VALUES (3, 7, 9, 3) ON CONFLICT ON CONSTRAINT missing_key DO NOTHING"
    )
    results["ON CONSTRAINT ineligible CHECK"] = client.sql_error_state(
        "INSERT INTO conflict_named VALUES (3, 7, 9, 3) ON CONFLICT ON CONSTRAINT qty_check DO NOTHING"
    )
    client.sql("CREATE OR REPLACE VIEW sample_view AS SELECT id, qty FROM samples")
    client.sql("CREATE VIEW dependent_view AS SELECT * FROM sample_view")
    client.sql("CREATE VIEW distinct_dependent AS SELECT DISTINCT * FROM sample_view ORDER BY id")
    client.sql("BEGIN")
    client.sql("CREATE OR REPLACE VIEW sample_view AS SELECT id, qty, label FROM samples WHERE id = 3")
    results["transactional replacement"] = client.sql("SELECT * FROM sample_view")
    results["preserved dependent shape"] = client.sql("SELECT * FROM dependent_view")
    results["preserved DISTINCT dependent shape"] = client.sql("SELECT * FROM distinct_dependent")
    client.sql("ROLLBACK")
    results["rollback preserves original view"] = client.sql("SELECT * FROM sample_view ORDER BY id")
    client.sql("CREATE OR REPLACE VIEW sample_view AS SELECT id, qty, label FROM samples WHERE id = 3")
    results["replace rejects column type changes"] = client.sql_error_state(
        "CREATE OR REPLACE VIEW sample_view AS SELECT id::bigint AS id, qty, label FROM samples"
    )
    results["replace rejects column renames"] = client.sql_error_state(
        "CREATE OR REPLACE VIEW sample_view AS SELECT id AS other_id, qty, label FROM samples"
    )
    results["failed replacement preserves view"] = client.sql("SELECT * FROM sample_view")
    client.sql("CREATE TABLE scalar_source (k INTEGER PRIMARY KEY)")
    client.sql("CREATE VIEW scalar_view AS SELECT (SELECT max(k) FROM scalar_source) AS observed")
    results["view scalar dependency"] = client.sql_error_state("DROP TABLE scalar_source")
    return results


def run_temporal_cases(client):
    oids = (1082, 1083, 1114, 1184)
    params = (
        b"2000-01-02", b"01:02:03.123456", b"2000-01-02 01:02:03.123456",
        b"2000-01-02 01:02:03.123456+08:30",
    )
    payloads = (
        struct.pack("!i", 1),
        struct.pack("!q", 3_723_123_456),
        struct.pack("!q", 90_123_123_456),
        struct.pack("!q", 59_523_123_456),
    )
    results = {
        "explicit temporal parameter OIDs": client.prepare(
            b"typed_temporal", "SELECT $1 AS d, $2 AS t, $3 AS ts, $4 AS tz", oids
        ),
        "inferred temporal parameter OIDs": client.prepare(
            b"inferred_temporal", "SELECT $1::date, $2::time, $3::timestamp, $4::timestamp with time zone"
        ),
    }
    results["temporal text bind, binary result"] = client.execute(
        b"typed_temporal", tuple((value, 0) for value in params), binary=True
    )
    results["temporal binary bind and result"] = client.execute(
        b"typed_temporal", tuple((value, 1) for value in payloads), binary=True
    )
    results["NULL temporal binds stay typed"] = client.execute(
        b"typed_temporal", ((None, 1),) * len(oids), binary=True
    )
    client.sql(
        "CREATE TABLE wire_times (id INTEGER PRIMARY KEY, d DATE, t TIME(6), "
        "ts TIMESTAMP(6), tz TIMESTAMP(6) WITH TIME ZONE)"
    )
    results["inferred INSERT temporal parameter OIDs"] = client.prepare(
        b"insert_temporal", "INSERT INTO wire_times VALUES (1, $1, $2, $3, $4)"
    )
    client.execute(b"insert_temporal", tuple((value, 1) for value in payloads))
    client.prepare(b"stored_temporal", "SELECT d, t, ts, tz FROM wire_times")
    fields, rows = client.execute(b"stored_temporal", (), binary=True)
    results["stored temporal OIDs and binary values"] = tuple(field[0] for field in fields), rows
    extended_oids = (1266, 1082, 1114, 1184)
    maximums = (
        struct.pack("!qi", 86_400_000_000, -57_599),
        struct.pack("!i", (1 << 31) - 1),
        struct.pack("!q", (1 << 63) - 1),
        struct.pack("!q", (1 << 63) - 1),
    )
    minimums = (
        struct.pack("!qi", 37_230_123_400, 17),
        struct.pack("!i", -(1 << 31)),
        struct.pack("!q", -(1 << 63)),
        struct.pack("!q", -(1 << 63)),
    )
    results["TIMETZ and infinity inferred OIDs"] = client.prepare(
        b"extended_temporal", "SELECT $1::timetz, $2::date, $3::timestamp, $4::timestamptz"
    )
    results["TIMETZ and infinity explicit OIDs"] = client.prepare(
        b"raw_temporal", "SELECT $1 AS t, $2 AS d, $3 AS ts, $4 AS tz", extended_oids
    )
    results["TIMETZ and positive infinity text to binary"] = client.execute(
        b"raw_temporal", ((b"24:00:00+15:59:59", 0), (b"+infinity", 0),
                          (b"infinity", 0), (b"INFINITY", 0)), binary=True
    )
    results["TIMETZ and negative infinity binary to text"] = client.execute(
        b"raw_temporal", tuple((value, 1) for value in minimums)
    )
    results["TIMETZ and infinity binary round trip"] = client.execute(
        b"raw_temporal", tuple((value, 1) for value in maximums), binary=True
    )
    results["TIMETZ and infinity typed NULL"] = client.execute(
        b"raw_temporal", ((None, 1),) * len(extended_oids), binary=True
    )
    results["infinity casts across types"] = client.sql(
        "SELECT DATE '-infinity'::timestamp, 'infinity'::timestamp::timestamptz, "
        "'infinity'::timestamptz::date, 'infinity'::timestamp::time, 'infinity'::timestamptz::timetz"
    )
    results["infinity is invalid for TIME"] = client.sql_error_state("SELECT 'infinity'::time")
    results["equal UTC clock time uses the TIMETZ offset as tiebreak"] = client.sql(
        "SELECT '00:00:00+00'::timetz = '01:00:00+01'::timetz, "
        "'00:00:00+00'::timetz > '01:00:00+01'::timetz"
    )
    results["TIMETZ fractional precision rounds to end of day"] = client.sql(
        "SELECT '23:59:59.9999+02:30'::timetz(3), '12:00:00.1235+02:30'::timetz(3)"
    )
    client.sql(
        "CREATE TABLE extended_times (id INTEGER PRIMARY KEY, t TIMETZ(6), "
        "d DATE, ts TIMESTAMP(6), tz TIMESTAMPTZ(6))"
    )
    results["inferred TIMETZ and infinity insert OIDs"] = client.prepare(
        b"extended_insert", "INSERT INTO extended_times VALUES ($1, $2, $3, $4, $5)"
    )
    for identifier, payload in ((1, maximums), (2, minimums)):
        client.execute(b"extended_insert", ((str(identifier).encode(), 0),) +
                       tuple((value, 1) for value in payload))
    client.sql(
        "INSERT INTO extended_times VALUES (3, TIMETZ '01:00:00+01', DATE '2000-01-01', "
        "TIMESTAMP '2000-01-01 00:00:00', '2000-01-01 00:00:00+00'::timestamptz), "
        "(4, '00:00:00+00'::timetz, NULL, NULL, NULL)"
    )
    results["stored date infinity ordering"] = client.sql("SELECT id FROM extended_times ORDER BY d")
    results["stored timestamp infinity ordering"] = client.sql("SELECT id FROM extended_times ORDER BY ts")
    results["stored TIMESTAMPTZ infinity ordering"] = client.sql("SELECT id FROM extended_times ORDER BY tz")
    results["stored TIMETZ offset ordering"] = client.sql("SELECT id FROM extended_times ORDER BY t")
    results["TIMETZ and infinity DISTINCT"] = client.sql(
        "SELECT DISTINCT t, d, ts FROM extended_times ORDER BY t"
    )
    client.prepare(b"extended_stored", "SELECT t, d, ts, tz FROM extended_times WHERE id < 3 ORDER BY id")
    fields, rows = client.execute(b"extended_stored", (), binary=True)
    results["stored TIMETZ and infinity binary values"] = tuple(field[0] for field in fields), rows
    return results


def run_set_operation_cases(client):
    client.sql("CREATE TABLE set_left (id INTEGER PRIMARY KEY, item INTEGER)")
    client.sql("CREATE TABLE set_right (id INTEGER PRIMARY KEY, item INTEGER)")
    client.sql("INSERT INTO set_left VALUES (1, 1), (2, 1), (3, 1), (4, 2), (5, NULL), (6, NULL)")
    client.sql("INSERT INTO set_right VALUES (1, 1), (2, 1), (3, 3), (4, NULL), (5, NULL)")
    results = {}
    for operator in ("UNION", "UNION DISTINCT", "INTERSECT", "INTERSECT ALL",
                     "INTERSECT DISTINCT", "EXCEPT", "EXCEPT ALL", "EXCEPT DISTINCT"):
        results[f"{operator} duplicate and NULL semantics"] = client.sql(
            f"SELECT item AS result_value FROM set_left {operator} "
            "SELECT item FROM set_right ORDER BY result_value"
        )
    results["INTERSECT binds tighter than UNION"] = client.sql(
        "SELECT 1 AS n UNION SELECT 2 INTERSECT SELECT 2 ORDER BY n"
    )
    results["UNION and EXCEPT associate to the left"] = client.sql(
        "SELECT 1 AS n EXCEPT SELECT 1 UNION SELECT 1 ORDER BY n"
    )
    results["parentheses override INTERSECT precedence"] = client.sql(
        "(SELECT 1 AS n UNION SELECT 2) INTERSECT SELECT 2 ORDER BY n"
    )
    results["parenthesized branch ORDER and page before final page"] = client.sql(
        "(SELECT id AS n FROM set_left ORDER BY id DESC LIMIT 3) UNION ALL "
        "(SELECT id FROM set_right ORDER BY id OFFSET 1 LIMIT 2) ORDER BY n LIMIT 3 OFFSET 1"
    )
    results["parenthesized branch-local CTE"] = client.sql(
        "WITH first_side AS (SELECT 1 AS n) SELECT n FROM first_side UNION ALL "
        "(WITH other_side AS (SELECT n + 1 AS n FROM first_side) SELECT n FROM other_side) ORDER BY n"
    )
    results["set operand pagination binds"] = client.prepare(
        b"set_page", "(SELECT id AS n FROM set_left ORDER BY id DESC LIMIT $1) "
        "EXCEPT ALL (SELECT id FROM set_right ORDER BY id LIMIT $2) ORDER BY n"
    )
    results["set operand bound page"] = client.execute(
        b"set_page", ((b"3", 0), (b"4", 0)), binary=True
    )
    results["set operation numeric values compare after type resolution"] = client.sql(
        "SELECT COUNT(*) FROM (SELECT 12.50::numeric(8,2) AS n UNION "
        "SELECT 12.5000::numeric(10,4)) AS deduplicated"
    )
    results["set operation TIMESTAMPTZ equality compares instants"] = client.sql(
        "SELECT COUNT(*) FROM (SELECT '2000-01-01 00:00:00+00'::timestamptz AS t "
        "INTERSECT SELECT '2000-01-01 01:00:00+01'::timestamptz) AS matching_time"
    )
    results["DATE and TIMESTAMP resolve to one comparison type"] = client.sql(
        "SELECT COUNT(*) FROM (SELECT DATE '2000-01-01' AS d UNION SELECT TIMESTAMP '2000-01-01 00:00:00') AS dates"
    )
    results["VALUES type inference across all rows"] = client.prepare(
        b"set_values", "VALUES (1), (1), (2.5) UNION VALUES (2.5), (3) ORDER BY 1"
    )
    results["VALUES retain numeric precision and deduplicate"] = client.execute(
        b"set_values", (), binary=True
    )
    results["set result name comes from left branch"] = client.sql_error_state(
        "SELECT 1 AS lhs EXCEPT SELECT 2 AS rhs ORDER BY rhs"
    )
    results["set ORDER BY rejects an expression"] = client.sql_error_state(
        "SELECT 1 AS n UNION SELECT 2 ORDER BY n + 1"
    )
    results["set operation number of columns is validated"] = client.sql_error_state(
        "SELECT item FROM set_left EXCEPT SELECT id, item FROM set_right"
    )
    results["set operation types are validated"] = client.sql_error_state("SELECT 1 INTERSECT SELECT TRUE")
    client.sql("CREATE TABLE set_target (id INTEGER PRIMARY KEY DEFAULT 99, marker INTEGER DEFAULT 7)")
    client.sql("INSERT INTO set_target (id) SELECT id FROM set_left EXCEPT SELECT id FROM set_right")
    results["set result flows through INSERT SELECT"] = client.sql("SELECT id FROM set_target ORDER BY id")
    client.sql("INSERT INTO set_target (id) (SELECT id FROM set_right INTERSECT SELECT id FROM set_left) "
               "ON CONFLICT (id) DO NOTHING")
    results["parenthesized set insert with target list and ON CONFLICT"] = client.sql(
        "SELECT id FROM set_target ORDER BY id"
    )
    client.sql("INSERT INTO set_target DEFAULT VALUES")
    client.sql("INSERT INTO set_target (id, marker) VALUES (DEFAULT, DEFAULT) ON CONFLICT DO NOTHING")
    results["INSERT default constructors remain supported"] = client.sql(
        "SELECT id, marker FROM set_target WHERE id = 99"
    )
    client.sql("CREATE VIEW set_view AS (SELECT item FROM set_left) EXCEPT (SELECT item FROM set_right)")
    results["view reads parenthesized set operands"] = client.sql("SELECT item FROM set_view ORDER BY item")
    results["view retains right-operand dependency"] = client.sql_error_state("DROP TABLE set_right")
    return results


def run_savepoint_cases(client, observer):
    results = {"SAVEPOINT outside BEGIN": client.sql_error_state("SAVEPOINT outside_tx")}
    client.sql("CREATE TABLE savepoint_rows (id INTEGER PRIMARY KEY)")
    client.sql("BEGIN")
    client.sql("INSERT INTO savepoint_rows VALUES (1)")
    client.sql("SAVEPOINT outer_point")
    client.sql("CREATE VIEW rolled_back_view AS SELECT id FROM savepoint_rows")
    client.sql("INSERT INTO savepoint_rows VALUES (2)")
    client.sql("SAVEPOINT inner_point")
    client.sql("INSERT INTO savepoint_rows VALUES (3)")
    results["SAVEPOINT error enters aborted state"] = client.sql_error_state(
        "INSERT INTO savepoint_rows VALUES (1)"
    )
    results["SAVEPOINT aborted transaction status"] = client.pq.transactionStatus(client.connection)
    client.sql("ROLLBACK TO SAVEPOINT inner_point")
    results["ROLLBACK TO restores transaction status"] = client.pq.transactionStatus(client.connection)
    results["inner rollback restores data"] = client.sql("SELECT id FROM savepoint_rows ORDER BY id")
    client.sql("RELEASE SAVEPOINT inner_point")
    client.sql("ROLLBACK TO outer_point")
    client.sql("INSERT INTO savepoint_rows VALUES (4)")
    client.sql("ROLLBACK TO outer_point")
    results["savepoint can be reused"] = client.sql("SELECT id FROM savepoint_rows ORDER BY id")
    results["observer cannot see staged writes"] = observer.sql("SELECT id FROM savepoint_rows")
    client.sql("INSERT INTO savepoint_rows VALUES (5)")
    client.sql("RELEASE outer_point")
    client.sql("COMMIT")
    results["observer sees only surviving writes"] = observer.sql("SELECT id FROM savepoint_rows ORDER BY id")
    results["rolled back DDL is absent"] = client.sql_error_state("SELECT id FROM rolled_back_view")

    client.sql("BEGIN")
    client.sql("SAVEPOINT duplicate_name")
    client.sql("INSERT INTO savepoint_rows VALUES (6)")
    client.sql("SAVEPOINT duplicate_name")
    client.sql("INSERT INTO savepoint_rows VALUES (7)")
    client.sql("ROLLBACK TO duplicate_name")
    results["ROLLBACK TO finds most recent matching name"] = client.sql(
        "SELECT id FROM savepoint_rows ORDER BY id"
    )
    client.sql("RELEASE duplicate_name")
    client.sql("ROLLBACK TO duplicate_name")
    results["older same-name savepoint survives RELEASE"] = client.sql("SELECT id FROM savepoint_rows ORDER BY id")
    client.sql("ROLLBACK")

    with Pipeline(client) as pipe:
        before, status = pipe.batch([("BEGIN",), ("SAVEPOINT point",),
                                     ("INSERT INTO savepoint_rows VALUES (1)",)])
        require(status == IN_ERROR, f"expected failed explicit transaction: {before!r}")
        results["savepoint pipeline abort"] = before
        after, status = pipe.batch([("ROLLBACK TO point",), ("SELECT id FROM savepoint_rows ORDER BY id",)])
        require(status == IN_TRANSACTION, f"expected recovered explicit transaction: {after!r}")
        results["savepoint pipeline recovery"] = after
        pipe.batch([("ROLLBACK",)])
    return results


def run_editor_transaction_cases(client, observer):
    client.sql("CREATE TABLE editor_rows (id INTEGER PRIMARY KEY, note VARCHAR(40), tally INTEGER)")
    client.sql("INSERT INTO editor_rows VALUES (1, 'before', 0)")
    read = "SELECT note, tally FROM editor_rows WHERE id = 1"
    update = 'UPDATE "public"."editor_rows" SET "note" = $1, "tally" = $2 WHERE "id" = $3'
    client.sql("BEGIN READ WRITE")
    results = {
        "editor UPDATE infers assignment and primary-key types": client.prepare(b"editor_update", update),
    }
    client.execute(b"editor_update", ((b"saved", 0), (b"42", 0), (b"1", 0)))
    results.update({
        "editor reads its write before commit": client.sql(read),
        "editor write remains private before commit": observer.sql(read),
    })
    client.sql("COMMIT")
    results["editor write persists after commit"] = observer.sql(read)
    client.sql("START TRANSACTION READ WRITE")
    client.sql("UPDATE editor_rows SET tally = '43' WHERE id = 1")
    results["editor DELETE infers its primary-key type"] = client.prepare(
        b"editor_delete", 'DELETE FROM "public"."editor_rows" WHERE "id" = $1'
    )
    client.execute(b"editor_delete", ((b"1", 0),))
    client.sql("ROLLBACK")
    results["editor rollback leaves committed data intact"] = observer.sql(read)
    return results


def run_copy_cases(client, observer):
    pq, connection = client.pq, client.connection
    client.sql(
        "CREATE TABLE bulk_rows (id INTEGER PRIMARY KEY, note VARCHAR(128), "
        "active BOOLEAN DEFAULT TRUE, amount NUMERIC(7,2))"
    )

    def start(statement, expected):
        result = pq.exec(connection, statement.encode())
        try:
            require(pq.resultStatus(result) == expected, pq.resultErrorMessage(result).decode())
        finally:
            pq.clear(result)

    def finish():
        result = pq.getResult(connection)
        try:
            state = pq.resultErrorField(result, ord("C"))
            tag = pq.cmdStatus(result)
            require(pq.getResult(connection) is None, "unexpected trailing COPY result")
            return (state, tag or b""), pq.transactionStatus(connection)
        finally:
            pq.clear(result)

    def write(chunks, cancellation=None):
        start('COPY public.bulk_rows (id, note, active, amount) FROM STDIN WITH (FORMAT text)', COPY_IN)
        for chunk in chunks:
            require(pq.putCopyData(connection, chunk, len(chunk)) == 1, "sending COPY data failed")
        require(pq.putCopyEnd(connection, cancellation) == 1, "ending COPY failed")
        return finish()

    def read(statement="COPY bulk_rows (id, note, active, amount) TO STDOUT"):
        start(statement, COPY_OUT)
        chunks = []
        while True:
            buffer = c.c_void_p()
            size = pq.getCopyData(connection, c.byref(buffer), 0)
            if size == -1:
                break
            require(size > 0, pq.errorMessage(connection).decode())
            try:
                chunks.append(c.string_at(buffer, size))
            finally:
                pq.freemem(buffer)
        return sorted(chunks), finish()

    empty = read()
    first_row = "1\t中文".encode()
    results = {
        "COPY empty export reports zero rows": empty,
        "COPY text input and fragmented UTF-8": write([
            first_row[:4], first_row[4:] + b"\\tback", b"\\\\slash\tt\t1.20\r",
            b"\n2\t\\N\tf\t\\N\r\n",
        ]),
        "COPY text wire encoding and completion tag": read(),
    }
    start("COPY bulk_rows (id, note) FROM STDIN", COPY_IN)
    row = b"3\t\\134N"
    require(pq.putCopyData(connection, row, len(row)) == 1, "sending final COPY row failed")
    require(pq.putCopyEnd(connection, None) == 1, "ending COPY failed")
    results["COPY final line and omitted columns"] = finish()
    results["COPY default and escaped NULL marker"] = client.sql(
        "SELECT id, note, CASE WHEN active THEN 'yes' ELSE 'no' END FROM bulk_rows WHERE id = 3"
    )

    client.sql("BEGIN")
    client.sql("SAVEPOINT before_copy")
    results["COPY success leaves explicit transaction open"] = write([b"4\ttemp\tyes\t0.10\n"])
    results["COPY OUT preserves explicit transaction"] = read()
    results["COPY uncommitted rows invisible to another client"] = observer.sql(
        "SELECT id FROM bulk_rows ORDER BY id"
    )
    results["COPY constraint error aborts explicit transaction"] = write([
        b"5\tkeep?\tt\t1\n", b"1\tduplicate\tt\t1\n", b"6\tignored\tt\t1\n",
    ])
    client.sql("ROLLBACK TO SAVEPOINT before_copy")
    results["COPY savepoint rolls back both imports"] = client.sql("SELECT id FROM bulk_rows ORDER BY id")
    client.sql("COMMIT")
    results["COPY malformed row outside a transaction"] = write([b"7\tok\tf\t2\n8\tmissing\n"])
    results["COPY client cancellation"] = write([b"9\tok\tt\t2\n"], b"test cancellation")
    results["COPY failed and cancelled imports are atomic"] = client.sql("SELECT id FROM bulk_rows ORDER BY id")

    client.sql('CREATE TABLE "Copy Shape" (id INTEGER PRIMARY KEY, "value" DOUBLE PRECISION)')
    start('COPY "Copy Shape" (id, "value") FROM STDIN', COPY_IN)
    row = b"1\t1.2345678901234567\n"
    require(pq.putCopyData(connection, row, len(row)) == 1, "sending floating-point value failed")
    require(pq.putCopyEnd(connection, None) == 1, "ending COPY failed")
    results["COPY quoted names"] = finish()
    values, status = read('COPY "Copy Shape" ("value") TO STDOUT')
    results["COPY floating-point value round trips without display rounding"] = (
        [struct.pack('!d', float(value)) for value in values], status
    )
    return results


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
            [options.pollyd.resolve(), "--trust-local", "--pg-port", str(polly_port),
             "--http-addr", f"127.0.0.1:{http_port}"],
            work, work / "pollyd.log", {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
        ))

        with pq.connection(pg_port, "postgres", postgres) as reference:
            version = reference.sql("SHOW server_version")[0][0].decode()
            expected, pg_numeric_payloads = run_cases(reference)
            expected_queries = run_query_compatibility_cases(reference)
            expected_queries.update(run_identifier_cases(reference))
            expected_queries.update(run_set_operation_cases(reference))
            expected_queries.update(run_temporal_cases(reference))
            with pq.connection(pg_port, "postgres", postgres) as observer:
                expected_pipeline = run_pipeline_cases(reference, observer)
                expected_queries.update(run_savepoint_cases(reference, observer))
                expected_queries.update(run_editor_transaction_cases(reference, observer))
                expected_queries.update(run_copy_cases(reference, observer))
        with pq.connection(polly_port, "postgres", pollyd) as polly:
            for engine in ("memory", "file", "pollytree"):
                polly.sql(f"CREATE DATABASE compare_{engine} ENGINE {engine}")
        for engine in ("memory", "file", "pollytree"):
            with pq.connection(polly_port, f"compare_{engine}", pollyd) as client:
                actual, _ = run_cases(client, pg_numeric_payloads)
                actual.update(run_query_compatibility_cases(client))
                actual.update(run_identifier_cases(client))
                actual.update(run_set_operation_cases(client))
                actual.update(run_temporal_cases(client))
                with pq.connection(polly_port, f"compare_{engine}", pollyd) as observer:
                    actual_pipeline = run_pipeline_cases(client, observer)
                    actual.update(run_savepoint_cases(client, observer))
                    actual.update(run_editor_transaction_cases(client, observer))
                    actual.update(run_copy_cases(client, observer))
            actual.update(actual_pipeline)
            for label, result in (expected | expected_pipeline | expected_queries).items():
                actual_result = actual[label]
                require(actual_result == result,
                        f"{engine} {label}\nPostgreSQL: {result!r}\npollyd: {actual_result!r}")
            print(f"{engine}: {len(expected_pipeline)} pipeline and {len(expected) + len(expected_queries)} SQL checks "
                  f"matched PostgreSQL {version}", flush=True)


if __name__ == "__main__":
    main()
