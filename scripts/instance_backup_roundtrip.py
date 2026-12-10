#!/usr/bin/env python3
"""Verify an encrypted instance backup against live PostgreSQL and HTTP clients."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from pgwire_compare import Libpq
from pgwire_meta import PASSWORDS, check_error, connect, daemon

ENGINES = ("pollytree", "file", "memory")
PASSPHRASE = "fixture-instance-passphrase-independent-of-login"
AUDIT = "SELECT * FROM POLLY_AUDIT_LOG('backup_pollytree', 100)"
DATABASES = "SELECT oid, datname, datdba FROM pg_database ORDER BY datname"
ROLES = "SELECT oid, rolname FROM pg_roles ORDER BY rolname"


def request(port, token):
    link = f"http://127.0.0.1:{port}/repos/pollytree/backup_pollytree"
    try:
        with urlopen(Request(link, headers={"Authorization": "Bearer " + token.decode()}),
                     timeout=10) as reply:
            return reply.status
    except HTTPError as reply:
        return reply.code


def expect_failed_restore(cli, env, archive, target, detail):
    result = subprocess.run([cli, "backup", "restore", archive, "--meta-dir", target],
                            env=env, capture_output=True, text=True, timeout=30)
    assert result.returncode != 0 and detail in result.stderr, result
    assert not target.exists()


def meta_audit_ids(cli, root, env, timestamps):
    sql = "SELECT event_id, occurred_at_ns FROM pollyhub_audit"
    output = subprocess.check_output([cli, "--json", "sql", root, sql], text=True, env=env)
    return {event_id for event_id, timestamp in json.loads(output)[0]["rows"]
            if timestamp.encode() in timestamps}


def assert_retryable_start(binary, target_env):
    with socket.socket() as blocker:
        blocker.bind(("127.0.0.1", 0))
        blocker.listen()
        result = subprocess.run(
            [binary, "--pg-port", str(blocker.getsockname()[1])],
            env=target_env, capture_output=True, text=True, timeout=15,
        )
        assert result.returncode != 0 and "PostgreSQL listen failed" in result.stderr, result


def seed(pq, pg, http, process):
    with connect(pq, pg, process) as admin:
        admin.prepare(b"create_alice", "CREATE USER alice WITH PASSWORD $1")
        admin.execute(b"create_alice", ((PASSWORDS["alice"].encode(), 0),))
        for engine in ENGINES:
            admin.sql(f"CREATE DATABASE backup_{engine} ENGINE {engine}")
            admin.sql(f"GRANT READER ON DATABASE backup_{engine} TO alice")
        admin.sql("CREATE TABLE maintenance_check (id INTEGER PRIMARY KEY)")
        admin.sql("INSERT INTO maintenance_check VALUES (123)")
    for engine in ENGINES:
        with connect(pq, pg, process, database=f"backup_{engine}") as db:
            db.sql("CREATE TABLE items (id INTEGER PRIMARY KEY, label VARCHAR(40))")
            db.sql(f"INSERT INTO items VALUES (1, '{engine}')")
            db.sql("CREATE SEQUENCE counter START WITH 31 INCREMENT BY 7")
            assert db.sql("SELECT NEXT VALUE FOR counter FROM items") == [(b"31",)]
    with connect(pq, pg, process, database="backup_pollytree") as db:
        db.sql("CREATE BRANCH review FROM main")
        main_head = dict(db.sql("SELECT branch_name, head_commit FROM POLLY_BRANCHES()"))[b"main"]
        db.sql(f"CREATE TAG release_1 FROM COMMIT '{main_head.decode()}'")
        db.sql("SWITCH BRANCH review")
        db.sql("BEGIN")
        db.sql("INSERT INTO items VALUES (2, 'review')")
        db.sql("COMMIT MESSAGE 'preserved review commit'")
        db.sql("ALTER BRANCH review SET WRITE_MODE = 'merge_only'")
        db.sql("SWITCH BRANCH main")
        branches = db.sql("SELECT branch_name, head_commit FROM POLLY_BRANCHES()")
        history = db.sql("SELECT * FROM POLLY_LOG('review', 50)")
        tags = db.sql("SELECT * FROM POLLY_TAGS()")
        review = dict(branches)[b"review"].decode()
        commit = db.sql(f"SELECT * FROM POLLY_COMMIT('{review}')")
    with connect(pq, pg, process, user="alice") as alice:
        live = alice.sql("CREATE TOKEN live UNTIL '2099-01-01T00:00:00Z'")[0][0]
        revoked = alice.sql("CREATE TOKEN revoked UNTIL '2099-01-01T00:00:00Z'")[0][0]
        alice.sql("REVOKE TOKEN revoked")
    assert request(http, live) == 200
    assert request(http, revoked) == 401
    return live, revoked, branches, history, tags, commit


def capture_while_commits_wait(cli, env, root, archive, pq, pg, pollyd):
    file, = root.glob("managed/*/backup_file.pollydb")
    with ExitStack() as stack:
        sessions = [stack.enter_context(connect(pq, pg, pollyd, database=f"backup_{engine}"))
                    for engine in ENGINES]
        for db in sessions:
            db.sql("BEGIN")
            db.sql("INSERT INTO items VALUES (10, 'after backup')")
        locker = stack.enter_context(closing(sqlite3.connect(file)))
        locker.execute("BEGIN IMMEDIATE")
        with subprocess.Popen([cli, "backup", "create", archive], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as backup:
            try:
                deadline = time.monotonic() + 4
                while not any(root.glob(".backup-jobs/*/payload")):
                    assert backup.poll() is None and time.monotonic() < deadline, "backup never entered the write gate"
                    time.sleep(0.01)
                with ThreadPoolExecutor(max_workers=len(sessions)) as workers:
                    commits = [workers.submit(db.sql, "COMMIT") for db in sessions]
                    try:
                        time.sleep(0.2)
                        assert all(not commit.done() for commit in commits), "a commit passed the backup gate"
                    finally:
                        locker.rollback()
                    for commit in commits:
                        commit.result(timeout=15)
                out, err = backup.communicate(timeout=45)
                assert backup.returncode == 0, (out, err)
            finally:
                locker.rollback()
                if backup.poll() is None:
                    backup.kill()
        for db in sessions:
            assert db.sql("SELECT id FROM items WHERE id = 10") == [(b"10",)]


def verify(pq, pg, http, process, snapshot, audit, databases, roles):
    live, revoked, branches, history, tags, commit = snapshot
    with connect(pq, pg, process) as admin:
        # pollyd binds HTTP before it starts handling PostgreSQL connections.
        assert request(http, live) == 200
        assert request(http, revoked) == 401
        assert admin.sql(DATABASES) == databases
        assert admin.sql(ROLES) == roles
        assert admin.sql("SELECT id FROM maintenance_check") == [(b"123",)]
        restored_audit = set(admin.sql(AUDIT))
        assert audit <= restored_audit
        for engine in ENGINES:
            name = f"backup_{engine}"
            assert admin.sql(f"SELECT * FROM POLLY_GRANTS('{name}')") == [
                (b"alice", name.encode(), b"reader")
            ]
    for engine in ENGINES:
        database = f"backup_{engine}"
        with connect(pq, pg, process, database=database, user="alice") as alice:
            assert alice.sql("SELECT id, label FROM items ORDER BY id") == [(b"1", engine.encode())]
            assert alice.sql(
                "SELECT a.amname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_am a ON a.oid = c.relam "
                "WHERE c.relname = 'items'"
            ) == [(engine.encode(),)]
            check_error(alice, "INSERT INTO items VALUES (4, 'denied')", b"42501")
        with connect(pq, pg, process, database=database) as admin:
            if engine == "pollytree":
                assert sorted(admin.sql("SELECT branch_name, head_commit FROM POLLY_BRANCHES()")) == sorted(branches)
                assert admin.sql("SELECT * FROM POLLY_LOG('review', 50)") == history
                assert admin.sql("SELECT * FROM POLLY_TAGS()") == tags
                assert b"preserved review commit" in history[0]
                review = dict(branches)[b"review"].decode()
                main = dict(branches)[b"main"].decode()
                assert admin.sql(f"SELECT * FROM POLLY_COMMIT('{review}')") == commit
                admin.sql("SWITCH BRANCH review")
                assert admin.sql(f"SELECT id FROM items AS OF COMMIT '{main}'") == [(b"1",)]
                assert admin.sql("SELECT id, label FROM items ORDER BY id") == [
                    (b"1", b"pollytree"), (b"2", b"review"),
                ]
                check_error(admin, "INSERT INTO items VALUES (4, 'policy denied')", b"42501")
                admin.sql("SWITCH BRANCH main")
            assert admin.sql("SELECT NEXT VALUE FOR counter FROM items") == [(b"38",)]
        print(f"{engine}: data, engine, OIDs, grants and sequence state restored", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--polly", type=Path, default=Path("build/polly"))
    parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
    parser.add_argument("--pg-config", default="pg_config")
    args = parser.parse_args()
    libdir = Path(subprocess.check_output([args.pg_config, "--libdir"], text=True).strip())
    pq = Libpq(next(libdir / name for name in ("libpq.dylib", "libpq.so", "libpq.so.5")
                    if (libdir / name).is_file()))
    cli, binary = args.polly.resolve(), args.pollyd.resolve()
    with tempfile.TemporaryDirectory(prefix="polly-native-backup-") as tmp:
        work = Path(tmp)
        source = work / "original" / "meta"
        source.parent.mkdir()
        env = {**os.environ, "POLLYTREE_META_DIR": str(source), "POLLY_BACKUP_PASSPHRASE": PASSPHRASE}
        subprocess.run([binary, "auth-bootstrap", "root"], cwd=source.parent, env=env,
                       input=(PASSWORDS["root"] + "\n").encode(), check=True)
        archive = work / "instance.pollybackup"
        with daemon(binary, source.parent, env, "source.log") as (pg, http, process):
            snapshot = seed(pq, pg, http, process)
            with connect(pq, pg, process) as admin:
                audit = set(admin.sql(AUDIT))
                assert any(b"http" in event and b"f" in event for event in audit)
                databases, roles = admin.sql(DATABASES), admin.sql(ROLES)
            capture_while_commits_wait(cli, env, source, archive, pq, pg, process)
        timestamps = {row[-1] for row in audit}
        audit_ids = meta_audit_ids(cli, source, env, timestamps)
        assert len(audit_ids) == len(audit)
        source.parent.rename(work / "original-offline")
        data = archive.read_bytes()
        assert data.startswith(b"POLLYB01")
        assert all(value not in data for value in (*snapshot[:2], b"SCRAM-SHA-256", PASSPHRASE.encode()))
        target_parent = work / "new location"
        target_parent.mkdir()
        expect_failed_restore(cli, {**env, "POLLY_BACKUP_PASSPHRASE": "fixture-incorrect-password"},
                              archive, target_parent / "bad-passphrase", "wrong backup passphrase")
        corrupt = work / "truncated.pollybackup"
        corrupt.write_bytes(data[:-10])
        expect_failed_restore(cli, env, corrupt, target_parent / "incomplete", "failed to fill whole buffer")
        target = target_parent / "restored-meta"
        subprocess.run([cli, "backup", "restore", archive, "--meta-dir", target],
                       env=env, check=True, timeout=45)
        target_env = {**env, "POLLYTREE_META_DIR": str(target)}
        assert_retryable_start(binary, target_env)
        restored_file, = target.glob("managed/*/backup_file.pollydb")
        result = subprocess.check_output(
            [cli, "--json", "sql", "--engine", "file", restored_file, "SELECT id FROM items"],
            env=target_env, text=True,
        )
        assert json.loads(result)[0]["rows"] == [["1"]]
        with daemon(binary, target_parent, target_env, "target.log") as (pg, http, process):
            verify(pq, pg, http, process, snapshot, audit, databases, roles)
        assert meta_audit_ids(cli, target, target_env, timestamps) == audit_ids
        print("Original SCRAM login and HTTP token, revoked token rejection, Meta audit, "
              "and PollyTree branches, tags, and commits passed", flush=True)


if __name__ == "__main__":
    main()
