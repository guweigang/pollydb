#!/usr/bin/env python3
"""Exercise PollyHub PostgreSQL and HTTP authorization against a temporary daemon."""
from pathlib import Path
from contextlib import contextmanager, ExitStack
from urllib.request import Request, urlopen
from urllib.error import HTTPError
import argparse
import hashlib
import json
import os
import subprocess
import tempfile
import time

from pgwire_compare import Client, Libpq, port, server

parser = argparse.ArgumentParser(description="Check shared PollyHub authorization over PostgreSQL and HTTP")
parser.add_argument("--pollyd", type=Path, default=Path("build/pollyd"))
parser.add_argument("--pg-config", default="pg_config")
parser.add_argument("--libpq", type=Path)
options = parser.parse_args()
library = options.libpq
if library is None:
    libdir = Path(subprocess.check_output([options.pg_config, "--libdir"], text=True).strip())
    library = next((libdir / name for name in ("libpq.dylib", "libpq.so", "libpq.so.5")
                    if (libdir / name).is_file()), None)
    if library is None:
        parser.error("libpq not found in pg_config --libdir")
pq = Libpq(library)
binary = str(options.pollyd.resolve())
root_password = b"bootstrap-password-test"
alice_password = b"alice-password-example"
bob_password = b"bob-password-example"

@contextmanager
def connect(pg, user, password, db, proc):
    deadline = time.monotonic() + 8
    while True:
        conn = pq.connectdb(f"host=127.0.0.1 port={pg} dbname={db} user={user} sslmode=disable connect_timeout=1 password={password.decode()}".encode())
        if pq.status(conn) == 0:
            break
        detail = pq.errorMessage(conn).decode()
        pq.finish(conn)
        if proc.poll() is not None or time.monotonic() > deadline or "FATAL" in detail:
            raise AssertionError(detail)
        time.sleep(.05)
    try:
        yield Client(pq, conn)
    finally:
        pq.finish(conn)

def sql_error(client, sql, expected):
    result = pq.exec(client.connection, sql.encode())
    try:
        assert pq.resultStatus(result) == 7, (sql, pq.cmdStatus(result))
        assert pq.resultErrorField(result, ord("C")) == expected.encode(), (sql, pq.resultErrorMessage(result))
    finally:
        pq.clear(result)

with tempfile.TemporaryDirectory(prefix="pollyhub-auth-") as tmp, ExitStack() as stack:
    work = Path(tmp)
    env = {**os.environ, "POLLYTREE_META_DIR": str(work / "meta")}
    subprocess.run([binary, "auth-bootstrap", "root"], cwd=work, env=env, input=root_password+b"\n", check=True)
    pg, http = port(), port()
    process = stack.enter_context(server([binary, "--pg-port", str(pg), "--http-addr",f"127.0.0.1:{http}"], work, work / "pollyd.log", env))
    admin = stack.enter_context(connect(pg, "root", root_password, "postgres", process))
    try:
        with connect(pg, "root", b"incorrect-password", "postgres", process):
            raise RuntimeError("the daemon accepted an incorrect SCRAM password")
    except AssertionError as error:
        assert "password authentication failed" in str(error)
    sql_error(admin, "REVOKE SYSADMIN FROM root", "42501")
    admin.sql("CREATE DATABASE projects ENGINE pollytree")
    for user, password in [("alice", alice_password), ("bob", bob_password)]:
        assert admin.prepare(user.encode(), f"CREATE USER {user} WITH PASSWORD $1") == (1043,)
        admin.execute(user.encode(), ((password, 0),))
    admin.sql("GRANT WRITER ON DATABASE projects TO alice")
    for engine in ("file", "memory"):
        name = "auth_" + engine
        admin.sql(f"CREATE DATABASE {name} ENGINE {engine}")
        admin.sql(f"GRANT WRITER ON DATABASE {name} TO alice")
        with connect(pg, "root", root_password, name, process) as owner:
            owner.sql("CREATE TABLE audit_check (id INT PRIMARY KEY)")
        with connect(pg, "alice", alice_password, name, process) as contributor:
            sql_error(contributor, "CREATE TABLE forbidden (id INT PRIMARY KEY)", "42501")
            contributor.sql("INSERT INTO audit_check VALUES (1)")
            assert contributor.sql("SELECT id FROM audit_check") == [(b"1",)]

    admin.sql("GRANT READER ON DATABASE projects TO bob")
    rootdb = stack.enter_context(connect(pg, "root", root_password, "projects", process))
    alice = stack.enter_context(connect(pg, "alice", alice_password, "projects", process))
    bob = stack.enter_context(connect(pg, "bob", bob_password, "projects", process))
    rootdb.sql("CREATE TABLE notes (id INT PRIMARY KEY, body VARCHAR(120))")
    rootdb.sql("INSERT INTO notes VALUES (1, 'before')")
    sql_error(alice, "CREATE TABLE forbidden (id INT PRIMARY KEY)", "42501")
    sql_error(bob, "INSERT INTO notes VALUES (2, 'no writer role')", "42501")
    alice.sql("BEGIN")
    alice.sql("UPDATE notes SET body = 'staged' WHERE id = 1")
    admin.sql("GRANT READER ON DATABASE projects TO alice")
    sql_error(alice, "COMMIT", "42501")
    alice.sql("ROLLBACK")
    assert bob.sql("SELECT body FROM notes") == [(b"before",)]
    admin.sql("GRANT WRITER ON DATABASE projects TO alice")
    alice.sql("CREATE BRANCH review FROM main")
    alice.sql("SWITCH BRANCH review")
    alice.sql("UPDATE notes SET body = 'reviewed' WHERE id = 1")
    alice.sql("SWITCH BRANCH main")
    source, target = alice.sql("SELECT source_commit, target_commit FROM POLLY_MERGE_PREVIEW('main','review')")[0]
    rootdb.sql("ALTER BRANCH main SET WRITE_MODE = 'merge_only'")
    sql_error(alice, "UPDATE notes SET body = 'direct' WHERE id = 1", "42501")
    sql_error(rootdb, "UPDATE notes SET body = 'sysadmin direct' WHERE id = 1", "42501")
    sql_error(alice, "COPY notes FROM STDIN", "42501")
    sql_error(rootdb, "COPY notes FROM STDIN", "42501")
    admin.sql("GRANT ADMIN ON DATABASE projects TO alice")
    manager = stack.enter_context(connect(pg, "alice", alice_password, "postgres", process))
    token = manager.sql("CREATE TOKEN ci UNTIL '2099-01-01T00:00:00Z'")[0][0]
    assert manager.sql("SELECT token_name FROM POLLY_TOKENS()") == [(b"ci",)]

    def call(path, method="GET", body=None, bearer=token):
        headers = {"Content-Type": "application/json"}
        if bearer:
            headers["Authorization"] = "Bearer " + bearer.decode()
        req = Request(f"http://127.0.0.1:{http}{path}", headers=headers, method=method,
                      data=json.dumps(body).encode() if body is not None else None)
        try:
            with urlopen(req, timeout=5) as reply:
                return reply.status, reply.read()
        except HTTPError as err:
            return err.code, err.read()

    repo = "/repos/pollytree/projects"
    # Anonymous discovery must not disclose whether a private repository exists.
    missing = call('/repos/pollytree/missing', bearer=None)
    assert missing[0] == 404
    assert call(repo, bearer=None) == missing
    assert call(repo + '/git/refs/heads/main', bearer=None)[0] == 401
    assert call(repo, bearer=b'invalid')[0] == 401
    assert call(repo)[0] == 200, call(repo)
    assert call(repo + "/git/refs/heads/main", "PATCH", {"sha": source.decode()})[0] == 403
    assert call(repo + "/v1/sync/apply", "POST", {"exchange": {"session": {"request_branch_name": "main"}}})[0] == 403
    status, out = call(repo + "/merges", "POST", {"base": "main", "head": "review", "expected_source": source.decode(), "expected_target": target.decode()})
    assert status == 201, (status, out)
    assert alice.sql("SELECT body FROM notes") == [(b"reviewed",)]
    assert rootdb.sql("SELECT author FROM POLLY_LOG('main', 1)") == [(b"alice",)]
    assert (b"http", b"push_branch", b"f") in admin.sql("SELECT protocol, operation, allowed FROM POLLY_AUDIT_LOG('projects', 100)")
    legacy = next((work / "meta" / "managed").glob("*/projects")) / ".pollyhub"
    legacy.mkdir()
    secret = b"legacy-test-bearer-token"
    (legacy / "governance.json").write_text(json.dumps({
        "tokens": [{"actor": "legacy_actor", "token_hash": hashlib.sha256(secret).hexdigest(),
                    "global_admin": True}],
        "branch_policies": [{"repo_name": ".", "branch_name": "main", "allow_push": True}],
    }))
    subprocess.run([binary, "auth-import", "projects"], cwd=work, env=env, check=True)
    assert (b"legacy_actor", b"admin") in admin.sql("SELECT user_name, role FROM POLLY_GRANTS('projects')")
    assert call(repo, bearer=secret)[0] == 200
    assert call(repo + "/git/refs/heads/main", "PATCH", {"sha": source.decode()}, bearer=secret)[0] == 403
    temporary = manager.sql("CREATE TOKEN ci_short UNTIL '2099-01-01T00:00:00Z'")[0][0]
    assert call(repo, bearer=temporary)[0] == 200
    manager.sql("REVOKE TOKEN ci_short")
    assert call(repo, bearer=temporary)[0] == 401
    admin.sql("ALTER USER alice NOLOGIN")
    sql_error(alice, "SELECT * FROM notes", "42501")
    assert call(repo)[0] == 401
    print("SCRAM, shared identity, SQL role management, precommit revocation, HTTP token, merge-only, HTTP merge, and audit passed")
