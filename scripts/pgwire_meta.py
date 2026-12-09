#!/usr/bin/env python3
"""Check Meta catalog shapes and restart-stable OIDs through PostgreSQL libpq."""
import argparse
from contextlib import contextmanager
from pathlib import Path
import os
import shutil
import struct
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen
from urllib.error import HTTPError

from pgwire_compare import Client, Libpq, port, server

DATABASE_FIELDS = (
    ("oid", 26), ("datname", 19), ("datdba", 26), ("encoding", 23),
    ("datistemplate", 16), ("datallowconn", 16), ("datconnlimit", 23),
    ("datlocprovider", 18), ("datcollate", 25), ("datctype", 25),
    ("daticulocale", 25), ("daticurules", 25), ("datacl", 1034),
)
ROLE_FIELDS = (
    ("rolname", 19), ("rolsuper", 16), ("rolinherit", 16), ("rolcreaterole", 16),
    ("rolcreatedb", 16), ("rolcanlogin", 16), ("rolreplication", 16), ("rolconnlimit", 23),
    ("rolpassword", 25), ("rolvaliduntil", 1184), ("rolbypassrls", 16),
    ("rolconfig", 1009), ("oid", 26),
)
PASSWORDS = {"root": "bootstrap-meta-test-password", "alice": "alice-meta-test-password"}


@contextmanager
def connect(pq, pg, process, user="root", database="postgres"):
    deadline = time.monotonic() + 12
    while True:
        conn = pq.connectdb(
            f"host=127.0.0.1 port={pg} dbname={database} user={user} "
            f"password={PASSWORDS[user]} sslmode=disable connect_timeout=1".encode()
        )
        if pq.status(conn) == 0:
            break
        detail = pq.errorMessage(conn).decode()
        pq.finish(conn)
        if process.poll() is not None or time.monotonic() > deadline or "FATAL" in detail:
            raise AssertionError(detail)
        time.sleep(0.05)
    try:
        yield Client(pq, conn)
    finally:
        pq.finish(conn)


@contextmanager
def daemon(binary, work, env, log):
    pg, http = port(), port()
    args = [binary, "--pg-port", str(pg), "--http-addr", f"127.0.0.1:{http}"]
    with server(args, work, work / log, env) as process:
        yield pg, http, process


def catalog(client, table, expected_fields):
    pq = client.pq
    with client.result(pq.exec, f"SELECT * FROM pg_catalog.{table}".encode()) as result:
        fields = tuple((pq.fname(result, col).decode(), pq.ftype(result, col))
                       for col in range(pq.nfields(result)))
        assert fields == expected_fields, (fields, expected_fields)
        return client.rows(result)


def check_error(client, query, sqlstate):
    pq = client.pq
    result = pq.exec(client.connection, query.encode())
    try:
        assert pq.resultStatus(result) == 7, query
        assert pq.resultErrorField(result, ord("C")) == sqlstate, (query, pq.resultErrorMessage(result))
    finally:
        pq.clear(result)


def check_catalog(admin, expected_owner):
    databases = {row[1]: row for row in catalog(admin, "pg_database", DATABASE_FIELDS)}
    roles = {row[0]: row for row in catalog(admin, "pg_roles", ROLE_FIELDS)}
    assert databases[b"postgres"][:12] == (
        b"5", b"postgres", b"10", b"6", b"f", b"t", b"-1", b"c", b"C", b"C", None, None,
    )
    assert databases[b"carried"][2:7] == (roles[expected_owner][-1], b"6", b"f", b"t", b"-1")
    assert b"alice=c/" in databases[b"carried"][-1]
    assert roles[b"polly.system"] == (
        b"polly.system", b"f", b"f", b"f", b"f", b"f", b"f", b"-1",
        b"********", None, b"f", None, b"10",
    )
    assert (roles[b"root"][1], roles[b"root"][3], roles[b"root"][4], roles[b"root"][5]) == (b"t",) * 4
    assert roles[b"alice"][1:7] == (b"f", b"f", b"f", b"f", b"t", b"f")
    assert all(row[8] == b"********" for row in roles.values())
    assert len({row[-1] for row in roles.values()}) == len(roles)
    assert len({row[0] for row in databases.values()}) == len(databases)

    assert admin.sql(
        "SELECT d.datname, r.rolname FROM pg_catalog.pg_database d "
        "JOIN pg_catalog.pg_roles r ON d.datdba = r.oid WHERE d.datname = 'carried'"
    ) == [(b"carried", expected_owner)]
    assert admin.prepare(
        b"catalog_binary", "SELECT datname, oid, datlocprovider FROM pg_database WHERE oid = $1", (26,),
    ) == (26,)
    carried_oid = struct.pack("!I", int(databases[b"carried"][0]))
    fields, rows = admin.execute(b"catalog_binary", ((carried_oid, 1),), binary=True)
    assert tuple((oid, fmt) for oid, fmt, _ in fields) == ((19, 1), (26, 1), (18, 1)), fields
    assert rows == [(b"carried", carried_oid, b"c")], rows
    admin.prepare(
        b"role_binary",
        "SELECT rolname, oid, rolcanlogin, rolpassword, rolvaliduntil, rolconfig "
        "FROM pg_catalog.pg_roles WHERE rolname = 'alice'",
    )
    fields, rows = admin.execute(b"role_binary", (), binary=True)
    assert tuple((oid, fmt) for oid, fmt, _ in fields) == (
        (19, 1), (26, 1), (16, 1), (25, 1), (1184, 1), (1009, 1),
    ), fields
    assert rows == [(b"alice", struct.pack("!I", int(roles[b"alice"][-1])),
                     b"\x01", b"********", None, None)], rows
    for relation in ("polly_database_source", "polly_role_source"):
        check_error(admin, f"SELECT * FROM pg_catalog.{relation}", b"42P01")
    check_error(admin, "DROP VIEW pg_catalog.pg_roles", b"0A000")
    check_error(admin, "CREATE VIEW pg_catalog.pg_database AS SELECT * FROM pg_roles", b"42P07")
    check_error(admin, "CREATE TABLE pg_roles (id INTEGER PRIMARY KEY)", b"42P07")
    return databases, roles


def seed(pq, pg, process):
    with connect(pq, pg, process) as admin:
        admin.sql("CREATE DATABASE carried ENGINE pollytree")
        admin.sql("CREATE DATABASE hidden ENGINE file")
        admin.prepare(b"new_user", "CREATE USER alice WITH PASSWORD $1")
        admin.execute(b"new_user", ((PASSWORDS["alice"].encode(), 0),))
        admin.prepare(b"pg_hidden_user", "CREATE USER pg_hidden WITH PASSWORD $1")
        admin.execute(b"pg_hidden_user", ((PASSWORDS["alice"].encode(), 0),))
        admin.sql("GRANT WRITER ON DATABASE carried TO alice")
    with connect(pq, pg, process, database="carried") as admin:
        admin.sql("CREATE TABLE preserved (id INTEGER PRIMARY KEY)")
        admin.sql("INSERT INTO preserved VALUES (7)")
        admin.sql("ALTER BRANCH main SET WRITE_MODE = 'merge_only'")
    with connect(pq, pg, process, user="alice") as alice:
        return alice.sql("CREATE TOKEN carried_token UNTIL '2099-01-01T00:00:00Z'")[0][0]


def check_permissions(pq, pg, http, process, token):
    with connect(pq, pg, process, user="alice", database="carried") as alice:
        assert alice.sql("SELECT id FROM preserved") == [(b"7",)]
        assert alice.sql("SELECT datname FROM pg_database ORDER BY datname") == [(b"carried",), (b"postgres",)]
        assert alice.sql("SELECT token_name FROM POLLY_TOKENS()") == [(b"carried_token",)]
        assert alice.sql("SELECT datname FROM pg_catalog.pg_database WHERE datname = 'hidden'") == []
        masks = alice.sql("SELECT rolpassword FROM pg_catalog.pg_roles")
        assert masks and all(row == (b"********",) for row in masks)
        for relation in ("polly_database_source", "polly_role_source"):
            check_error(alice, f"SELECT * FROM pg_catalog.{relation}", b"42P01")
        check_error(alice, "INSERT INTO preserved VALUES (8)", b"42501")
    path = f"http://127.0.0.1:{http}/repos/pollytree/carried"
    with urlopen(Request(path, headers={"Authorization": "Bearer " + token.decode()}), timeout=5) as reply:
        assert reply.status == 200
    try:
        with urlopen(Request(path.replace("carried", "hidden"),
                             headers={"Authorization": "Bearer " + token.decode()}), timeout=5):
            raise AssertionError("token unexpectedly accessed an ungranted database")
    except HTTPError as error:
        assert error.code in (403, 404)


def check_psql(psql, pg):
    for user in ("root", "alice"):
        for command in (r"\l", r"\du"):
            args = [psql, "-XAtw", "-v", "ON_ERROR_STOP=1",
                    "-d", f"host=127.0.0.1 port={pg} user={user} dbname=postgres sslmode=disable",
                    "-c", command]
            result = subprocess.run(args, text=True, capture_output=True,
                                    env={**os.environ, "PGPASSWORD": PASSWORDS[user], "LC_ALL": "C"})
            assert result.returncode == 0, (user, command, result.stderr)
            entries = {line.split("|", 1)[0] for line in result.stdout.splitlines()}
            if command == r"\l":
                assert {"postgres", "carried"} <= entries, (user, result.stdout)
                assert ("hidden" in entries) == (user == "root"), (user, result.stdout)
                assert "UTF8" in result.stdout and "alice=c/" in result.stdout, result.stdout
            else:
                assert {"root", "alice", "polly.system"} <= entries, (user, result.stdout)
                assert "pg_hidden" not in entries, (user, result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
    parser.add_argument("--legacy-pollyd", type=Path)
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
    pq = Libpq(library)
    psql = args.psql
    if psql is None:
        pg_bin = Path(subprocess.check_output([args.pg_config, "--bindir"], text=True).strip())
        psql = pg_bin / "psql" if (pg_bin / "psql").is_file() else shutil.which("psql")
        if psql is None:
            parser.error("psql not found; specify --psql")
    binary = args.pollyd.resolve()
    seed_binary = args.legacy_pollyd.resolve() if args.legacy_pollyd else binary
    expected_owner = b"polly.system" if args.legacy_pollyd else b"root"
    with tempfile.TemporaryDirectory(prefix="polly-meta-wire-") as tmp:
        work = Path(tmp)
        env = {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
        subprocess.run([seed_binary, "auth-bootstrap", "root"], cwd=work, env=env,
                       input=(PASSWORDS["root"] + "\n").encode(), check=True)
        with daemon(seed_binary, work, env, "seed.log") as (pg, _, process):
            token = seed(pq, pg, process)
        with daemon(binary, work, env, "catalog.log") as (pg, http, process):
            check_permissions(pq, pg, http, process, token)
            check_psql(psql, pg)
            with connect(pq, pg, process) as admin:
                assert admin.sql("SELECT user_name, role FROM POLLY_GRANTS('carried')") == [(b"alice", b"writer")]
                admin.sql("CREATE DATABASE new_database ENGINE file")
                admin.prepare(b"new_disabled", "CREATE USER disabled_user WITH PASSWORD $1")
                admin.execute(b"new_disabled", ((PASSWORDS["alice"].encode(), 0),))
                admin.sql("ALTER USER disabled_user NOLOGIN")
                baseline = check_catalog(admin, expected_owner)
                assert baseline[0][b"new_database"][2] == baseline[1][b"root"][-1]
                assert baseline[1][b"disabled_user"][5] == b"f"
        with daemon(binary, work, env, "restart.log") as (pg, http, process):
            check_permissions(pq, pg, http, process, token)
            check_psql(psql, pg)
            with connect(pq, pg, process) as admin:
                assert check_catalog(admin, expected_owner) == baseline
    print("libpq catalog fields, binary results, owners, grants, tokens and restart-stable OIDs passed")
    print("psql database and role listings passed as administrator and standard user")


if __name__ == "__main__":
    main()
