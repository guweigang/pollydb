#!/usr/bin/env python3
"""Exercise real psql table listings and descriptions on every PollyDB engine."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from pgwire_compare import Libpq
from pgwire_meta import PASSWORDS, check_error, connect, daemon


def psql_command(psql, port, user, database, *commands):
    args = [psql, "-X", "-w", "-v", "ON_ERROR_STOP=1", "-d",
            f"host=127.0.0.1 port={port} dbname={database} user={user} sslmode=disable"]
    for command in commands:
        args.extend(("-c", command))
    result = subprocess.run(args, text=True, capture_output=True, timeout=30,
                            env={**os.environ, "PGPASSWORD": PASSWORDS[user], "LC_ALL": "C"})
    assert result.returncode == 0, (database, user, commands, result.stdout, result.stderr)
    return result.stdout


def check_engine(psql, pq, pg, process, engine):
    database = "describe_" + engine
    with connect(pq, pg, process) as admin:
        admin.sql(f"CREATE DATABASE {database} ENGINE {engine}")
        admin.sql(f"GRANT READER ON DATABASE {database} TO alice")
    with connect(pq, pg, process, database=database) as admin:
        admin.sql("CREATE TABLE customers (id BIGINT PRIMARY KEY, name VARCHAR(80) NOT NULL)")
        admin.sql(
            "CREATE TABLE orders (id BIGINT PRIMARY KEY, customer_id BIGINT NOT NULL, "
            "amount NUMERIC(12,2) CHECK (amount >= 0), status VARCHAR(24) DEFAULT 'new', "
            "ordered_at TIMESTAMP(3) WITH TIME ZONE, "
            "CONSTRAINT orders_customer_fk FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE CASCADE)"
        )
        admin.sql("CREATE INDEX orders_customer_idx ON orders (customer_id, status)")
        admin.sql("CREATE SCHEMA inventory")
        admin.sql("CREATE TABLE inventory.stock (id INTEGER PRIMARY KEY, reserved BOOLEAN)")
        admin.sql("CREATE VIEW order_view AS SELECT id AS order_id, amount, status, ordered_at FROM orders")
        admin.sql(
            'CREATE VIEW inventory.stock_view AS /* retained */ '
            'SELECT id AS "Stock ID", reserved FROM inventory.stock'
        )
        admin.sql("CREATE INDEX inventory.stock_reserved_idx ON inventory.stock (reserved)")
        admin.sql("BEGIN")
        admin.sql("CREATE SEQUENCE order_seq START WITH 15 INCREMENT BY 5 MINVALUE 5 MAXVALUE 55 CYCLE")
        assert admin.sql("SELECT NEXT VALUE FOR order_seq FROM singlerow") == [(b"15",)]
        admin.sql("COMMIT")
        assert admin.sql("SELECT NEXT VALUE FOR order_seq FROM singlerow") == [(b"20",)]
        admin.sql("CREATE SEQUENCE inventory.stock_seq START WITH 20")
    for user in ("root", "alice"):
        routines = psql_command(psql, pg, user, database, r"\df")
        assert "markdown_selector" in routines and "markdown_metric" in routines, routines
        catalog_routines = psql_command(psql, pg, user, database, r"\df pg_catalog.*")
        assert "pg_get_functiondef" in catalog_routines, catalog_routines
        for command in (r"\dp", r"\dp orders"):
            help_text = psql_command(psql, pg, user, database, command)
            assert "object ACLs are not supported" in help_text and "POLLY_GRANTS" in help_text, help_text
        schemas = psql_command(psql, pg, user, database, r"\dn")
        assert "inventory" in schemas and "public" in schemas and "root" in schemas, schemas
        for command, public_name, inventory_name in (
            (r"\dv", "order_view", "stock_view"),
            (r"\di", "orders_customer_idx", "stock_reserved_idx"),
            (r"\ds", "order_seq", "stock_seq"),
        ):
            entries = psql_command(psql, pg, user, database, command)
            assert public_name in entries and inventory_name not in entries, entries
            qualified_entries = psql_command(psql, pg, user, database, command + " inventory.*")
            assert inventory_name in qualified_entries and public_name not in qualified_entries, qualified_entries
            current_entries = psql_command(psql, pg, user, database, "SET SCHEMA 'inventory'", command)
            assert inventory_name in current_entries and public_name not in current_entries, current_entries
            if command == r"\di":
                assert "orders_pkey" in entries and "stock_pkey" in qualified_entries, (entries, qualified_entries)
        view = psql_command(psql, pg, user, database, r"\d order_view")
        view_columns = {row[0]: row[1] for row in psql_result_rows(view)}
        assert {name: view_columns.get(name) for name in ("order_id", "amount", "status", "ordered_at")} == {
            "order_id": "bigint", "amount": "numeric(12,2)", "status": "character varying(24)",
            "ordered_at": "timestamp(3) with time zone",
        }, (engine, user, view)
        index = psql_command(psql, pg, user, database, r"\d orders_customer_idx")
        index_rows = psql_result_rows(index)
        assert ("customer_id", "bigint", "yes", "customer_id") in index_rows, index
        assert ("status", "character varying(24)", "yes", "status") in index_rows, index
        assert 'btree, for table "public.orders"' in index, index
        sequence = psql_command(psql, pg, user, database, r"\d order_seq")
        assert ("bigint", "15", "5", "55", "5", "yes", "1") in psql_result_rows(sequence), sequence
        listing = psql_command(psql, pg, user, database, r"\dt")
        assert "customers" in listing and "orders" in listing and "root" in listing, listing
        assert "stock" not in listing, listing
        qualified = psql_command(psql, pg, user, database, r"\dt inventory.*", r"\d inventory.stock")
        assert "stock" in qualified and "boolean" in qualified, qualified
        details = psql_command(psql, pg, user, database, r"\d orders")
        for expected in (
            "public.orders", "bigint", "numeric(12,2)", "character varying(24)",
            "timestamp(3) with time zone", "'new'", "orders_pkey", "PRIMARY KEY",
            "orders_customer_idx", "(customer_id, status)", "orders_customer_fk",
            "FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE CASCADE", "CHECK",
        ):
            assert expected in details, (engine, user, expected, details)
        referenced = psql_command(psql, pg, user, database, r"\d customers")
        assert "Referenced by:" in referenced and "orders_customer_fk" in referenced, referenced
        check_verbose(psql, pg, user, database, engine)
    with connect(pq, pg, process, database=database) as admin:
        check_error(admin, "COPY orders TO STDOUT (FORMAT binary)", b"0A000")
        check_error(admin, "COPY orders FROM '/server-file'", b"0A000")
        check_error(admin, "CREATE EXTENSION pg_trgm", b"0A000")
        admin.sql("ALTER SEQUENCE order_seq RESTART WITH 30 INCREMENT BY 3 NO CYCLE")
        assert admin.sql("SELECT NEXT VALUE FOR order_seq FROM singlerow") == [(b"30",)]
    with tempfile.TemporaryDirectory(prefix="polly-copy-") as directory:
        source = Path(directory) / "source.tsv"
        target = Path(directory) / "target.tsv"
        contents = b"50\tnew customer\n51\tliteral \\\\N\n"
        source.write_bytes(contents)
        psql_command(psql, pg, "root", database, rf"\copy customers FROM '{source}'")
        psql_command(psql, pg, "alice", database, rf"\copy customers TO '{target}'")
        assert sorted(target.read_bytes().splitlines()) == sorted(contents.splitlines()), target.read_bytes()
        with connect(pq, pg, process, user="alice", database=database) as reader:
            check_error(reader, "COPY customers FROM STDIN", b"42501")
    sequence = psql_command(psql, pg, "alice", database, r"\d order_seq")
    assert ("bigint", "15", "5", "55", "3", "no", "1") in psql_result_rows(sequence), sequence
    with connect(pq, pg, process, database=database) as admin:
        admin.sql("DROP INDEX orders_customer_idx")
        admin.sql("DROP VIEW order_view")
        admin.sql("DROP SEQUENCE order_seq")
        admin.sql("ALTER TABLE orders ADD COLUMN tax NUMERIC(5,2)")
    changed = psql_command(psql, pg, "alice", database, r"\d orders")
    assert "orders_customer_idx" not in changed and "numeric(5,2)" in changed, changed
    for command, dropped in ((r"\dv", "order_view"), (r"\di", "orders_customer_idx"), (r"\ds", "order_seq")):
        entries = psql_command(psql, pg, "alice", database, command)
        assert dropped not in entries, entries
    visible_indexes = psql_command(psql, pg, "alice", database, r"\di")
    assert "orders_pkey" in visible_indexes, visible_indexes
    print(f"{engine}: psql catalog checks, COPY file round trip, and reader permissions passed", flush=True)


def check_verbose(psql, pg, user, database, engine):
    location = {
        "pollytree": "content-addressed repository tree nodes",
        "file": "tree node blobs in the SQLite .pollydb file",
        "memory": "in-process tree nodes",
    }[engine]
    table = psql_command(psql, pg, user, database, r"\d+ orders")
    assert "Storage" in table and "Stats target" in table and "Description" in table, table
    assert "orders_customer_fk" in table and "orders_customer_idx" in table, table
    assert f"Access method: {engine}" in table, table
    assert f"Options: pollydb_storage={engine}: typed rows in {location}" in table, table
    assert any(row[:2] == ("status", "character varying(24)") and "plain" in row
               for row in psql_result_rows(table)), table
    view = psql_command(psql, pg, user, database, r"\d+ inventory.stock_view")
    assert any(row[:2] == ("Stock ID", "integer") for row in psql_result_rows(view)), view
    heading, separator, definition = view.partition("View definition:")
    assert separator and "inventory.stock_view" in heading, view
    assert '/* retained */ SELECT id AS "Stock ID", reserved FROM inventory.stock' in definition, view
    assert "Options: pollydb_storage=computed from the view query; no stored rows" in view, view
    index = psql_command(psql, pg, user, database, r"\d+ orders_customer_idx")
    assert "Storage" in index and "Stats target" in index, index
    assert any(row[:4] == ("status", "character varying(24)", "yes", "status") for row in psql_result_rows(index)), index
    assert 'btree, for table "public.orders"' in index, index
    assert f"Options: pollydb_storage={engine}: index entries in {location}" in index, index
    sequence = psql_command(psql, pg, user, database, r"\d+ order_seq")
    assert ("bigint", "15", "5", "55", "5", "yes", "1") in psql_result_rows(sequence), sequence
    for output in (table, view, index, sequence):
        assert "???" not in output, output


def psql_result_rows(output):
    return [tuple(part.strip() for part in line.split("|")) for line in output.splitlines() if "|" in line]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
    parser.add_argument("--pg-config", default="pg_config")
    parser.add_argument("--libpq", type=Path)
    parser.add_argument("--psql", type=Path)
    args = parser.parse_args()
    library = args.libpq
    if library is None:
        libdir = Path(subprocess.check_output([args.pg_config, "--libdir"], text=True).strip())
        library = next((libdir / name for name in ("libpq.dylib", "libpq.so", "libpq.so.5")
                        if (libdir / name).is_file()), None)
        if library is None:
            parser.error("libpq not found in pg_config --libdir")
    psql = args.psql
    if psql is None:
        bindir = Path(subprocess.check_output([args.pg_config, "--bindir"], text=True).strip())
        psql = bindir / "psql" if (bindir / "psql").is_file() else shutil.which("psql")
        if psql is None:
            parser.error("psql not found; specify --psql")
    pq = Libpq(library)
    binary = args.pollyd.resolve()
    with tempfile.TemporaryDirectory(prefix="polly-psql-schema-") as tmp:
        work = Path(tmp)
        env = {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
        subprocess.run([binary, "auth-bootstrap", "root"], cwd=work, env=env,
                       input=(PASSWORDS["root"] + "\n").encode(), check=True)
        with daemon(binary, work, env, "pollyd.log") as (pg, _, process):
            with connect(pq, pg, process) as admin:
                admin.prepare(b"new_user", "CREATE USER alice WITH PASSWORD $1")
                admin.execute(b"new_user", ((PASSWORDS["alice"].encode(), 0),))
            for engine in ("pollytree", "file", "memory"):
                check_engine(psql, pq, pg, process, engine)


if __name__ == "__main__":
    main()
