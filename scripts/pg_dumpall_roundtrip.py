#!/usr/bin/env python3
"""Restore a real pg_dumpall script into a fresh PollyDB instance."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from pg_dump_roundtrip import DATABASE_OBJECTS, check_restored
from pgwire_compare import Libpq
from pgwire_meta import PASSWORDS, check_error, connect, daemon

ENGINES = ("pollytree", "file", "memory")
ACCESS = {"pollytree": "reader", "file": "writer", "memory": "admin"}
OWNERS = {"pollytree": "root", "file": "owner", "memory": "polly.system"}
TARGET_ADMIN = "restore_admin"


def bootstrap(binary, work, username):
    work.mkdir()
    env = {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
    subprocess.run([binary, "auth-bootstrap", username], cwd=work, env=env,
                   input=(PASSWORDS[username] + "\n").encode(), check=True)
    return env


def run_tool(binary, port, user, *args):
    conninfo = f"host=127.0.0.1 port={port} dbname=postgres user={user} sslmode=disable"
    result = subprocess.run(
        [binary, "-w", "-d", conninfo, *args], text=True, capture_output=True, timeout=90,
        env={**os.environ, "PGPASSWORD": PASSWORDS[user], "LC_ALL": "C"},
    )
    assert result.returncode == 0, (binary.name, result.stdout[-3000:], result.stderr)
    return result.stdout


def set_password(client, user, *, create=False):
    operation = "CREATE" if create else "ALTER"
    client.prepare(b"instance_password", f'{operation} USER "{user}" WITH PASSWORD $1')
    client.execute(b"instance_password", ((PASSWORDS[user].encode(), 0),))


def seed(pq, port, process):
    for role in ("alice", "owner", "dormant"):
        with connect(pq, port, process) as admin:
            set_password(admin, role, create=True)
    expected = {}
    with connect(pq, port, process) as admin:
        admin.sql("ALTER USER dormant NOLOGIN")
        for engine in ENGINES:
            name = f"whole_{engine}"
            admin.sql(f"CREATE DATABASE {name} ENGINE {engine}")
            admin.sql(f"ALTER DATABASE {name} SET \"pollydb.owner\" TO '{OWNERS[engine]}'")
            admin.sql(f"GRANT {ACCESS[engine]} ON DATABASE {name} TO alice")
            admin.sql(f"GRANT READER ON DATABASE {name} TO dormant")
    for engine in ENGINES:
        with connect(pq, port, process, database=f"whole_{engine}") as database:
            for sql in DATABASE_OBJECTS:
                database.sql(sql)
            for value in (b"7", b"10"):
                assert database.sql("SELECT NEXT VALUE FOR inventory.order_seq FROM singlerow") == [(value,)]
            expected[engine] = (
                database.sql("SELECT id, code FROM accounts ORDER BY id"),
                database.sql("SELECT id, account_id, amount, note FROM inventory.orders ORDER BY id"),
            )
    return expected


def compare_cluster(pq, bindir, port, process, expected):
    with connect(pq, port, process, user=TARGET_ADMIN) as admin:
        for engine in ENGINES:
            name = f"whole_{engine}"
            assert admin.sql(
                "SELECT r.rolname FROM pg_catalog.pg_database d "
                "JOIN pg_catalog.pg_roles r ON d.datdba = r.oid "
                f"WHERE d.datname = '{name}'"
            ) == [(OWNERS[engine].encode(),)]
            assert sorted(admin.sql(f"SELECT * FROM POLLY_GRANTS('{name}')")) == [
                (b"alice", name.encode(), ACCESS[engine].encode()),
                (b"dormant", name.encode(), b"reader"),
            ]
        roles = dict(admin.sql(
            "SELECT rolname, rolsuper FROM pg_catalog.pg_roles ORDER BY rolname"
        ))
        for name, superuser in ((b"root", b"t"), (b"alice", b"f"), (b"owner", b"f"), (b"dormant", b"f")):
            assert roles[name] == superuser
        assert admin.sql("SELECT rolcanlogin FROM pg_catalog.pg_roles WHERE rolname = 'alice'") == [(b"f",)]
    for role in ("root", "alice", "dormant"):
        with connect(pq, port, process, user=TARGET_ADMIN) as admin:
            set_password(admin, role)
    for engine in ENGINES:
        name = f"whole_{engine}"
        with connect(pq, port, process, database=name) as db:
            assert db.sql(
                "SELECT a.amname FROM pg_catalog.pg_class c "
                "JOIN pg_catalog.pg_am a ON c.relam = a.oid WHERE c.relname = 'accounts'"
            ) == [(engine.encode(),)]
        check_restored(pq, bindir, port, process, name, *expected[engine])
        with connect(pq, port, process, user="alice", database=name) as alice:
            assert alice.sql("SELECT id FROM accounts ORDER BY id") == [(b"2",)]
            if ACCESS[engine] == "reader":
                check_error(alice, "INSERT INTO accounts VALUES (3,'denied')", b"42501")
            else:
                alice.sql("INSERT INTO accounts VALUES (3,'allowed')")
            if ACCESS[engine] == "admin":
                alice.sql("CREATE TABLE permission_check (id INTEGER PRIMARY KEY)")
            else:
                check_error(alice, "CREATE TABLE permission_check (id INTEGER PRIMARY KEY)", b"42501")
        print(f"{engine}: engine, owner, grants, data, constraints, indexes and sequences passed", flush=True)
    with connect(pq, port, process, user=TARGET_ADMIN) as admin:
        assert admin.sql("SELECT rolcanlogin FROM pg_catalog.pg_roles WHERE rolname = 'dormant'") == [(b"f",)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
    parser.add_argument("--pg-config", default="pg_config")
    args = parser.parse_args()
    bindir = Path(subprocess.check_output([args.pg_config, "--bindir"], text=True).strip())
    libdir = Path(subprocess.check_output([args.pg_config, "--libdir"], text=True).strip())
    pq = Libpq(next(libdir / name for name in ("libpq.dylib", "libpq.so", "libpq.so.5")
                    if (libdir / name).is_file()))
    binary = args.pollyd.resolve()
    PASSWORDS.update({
        TARGET_ADMIN: "fixture-fresh-instance-admin-password",
        "owner": "fixture-database-owner-password",
        "dormant": "fixture-suspended-account-password",
    })
    with tempfile.TemporaryDirectory(prefix="polly-pg-dumpall-") as tmp:
        work = Path(tmp)
        source, target = work / "source", work / "target"
        source_env, target_env = bootstrap(binary, source, "root"), bootstrap(binary, target, TARGET_ADMIN)
        dump = work / "instance.sql"
        with daemon(binary, source, source_env, "pollyd.log") as (source_port, _, source_process):
            expected = seed(pq, source_port, source_process)
            run_tool(bindir / "pg_dumpall", source_port, "root",
                     "--no-owner", "--no-privileges", "--no-role-passwords", "-f", dump)
        sql = dump.read_text()
        assert "CREATE ROLE alice;" in sql and "CREATE ROLE dormant;" in sql
        assert "SCRAM-SHA-256" not in sql and all(password not in sql for password in PASSWORDS.values())
        for engine in ENGINES:
            assert f"TABLESPACE = pollydb_{engine}" in sql
            assert f"ALTER DATABASE whole_{engine} SET \"pollydb.owner\" TO '{OWNERS[engine]}';" in sql
            assert f"ALTER ROLE alice IN DATABASE whole_{engine} SET \"pollydb.access\" TO '{ACCESS[engine]}';" in sql
        with daemon(binary, target, target_env, "pollyd.log") as (target_port, _, target_process):
            with connect(pq, target_port, target_process, user=TARGET_ADMIN) as admin:
                assert admin.sql("SELECT datname FROM pg_catalog.pg_database ORDER BY datname") == [(b"postgres",)]
            run_tool(bindir / "psql", target_port, TARGET_ADMIN,
                     "-X", "-v", "ON_ERROR_STOP=1", "-f", dump)
            compare_cluster(pq, bindir, target_port, target_process, expected)


if __name__ == "__main__":
    main()
