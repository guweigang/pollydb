from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import http.client
import json
from queue import Queue
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import uuid
from urllib.parse import urlsplit, unquote, parse_qs
from xml.sax.saxutils import escape

objects = {}
object_lock = threading.Lock()
reads = []


def trace_read(key, data):
    with object_lock:
        reads.append((key, data))


def take_reads():
    with object_lock:
        captured = list(reads)
        reads.clear()
    return captured


def verify_cid_reads(label, captured, previous=None, changed=True):
    manifests = [json.loads(data) for key, data in captured if '/manifests/' in key]
    index_digest = manifests[-1]['object_index']
    by_digest = {key.rsplit('/', 1)[-1]: data for key, data in captured if '/objects/' in key}
    index = json.loads(by_digest[index_digest])
    assert index['format_version'] == 2
    assert not {'nodes.chunk', 'commits.chunk'} & {file['path'] for file in index['files']}
    fetched = Counter(key.rsplit('/', 1)[-1] for key, _ in captured if '/objects/' in key)
    for kind in ('nodes', 'commits'):
        old = previous[kind] if previous else {}
        current = index[kind]
        expected = {digest for cid, digest in current.items() if old.get(cid) != digest}
        known = set(current.values()) - expected
        assert bool(expected) == changed and (not previous or known), (label, kind, old, current)
        actual = {digest: fetched[digest] for digest in current.values() if fetched[digest]}
        assert actual == dict.fromkeys(expected, 1), (label, kind, actual, expected)
        print(f'{label}: fetched {len(expected)} {kind}, reused {len(known)}.', flush=True)
    return index


def traced_s3_proxy(endpoint, before_request=None, observe=None, drop_response=None, capture_reads=True):
    origin = urlsplit(endpoint)

    class TracedS3(BaseHTTPRequestHandler):
        def forward(self):
            connection_type = (http.client.HTTPSConnection if origin.scheme == 'https'
                               else http.client.HTTPConnection)
            connection = connection_type(origin.hostname, origin.port, timeout=10)
            try:
                length = int(self.headers.get('Content-Length', '0'))
                body = self.rfile.read(length) if length else None
                key = unquote(urlsplit(self.path).path)
                if before_request is not None:
                    failure = before_request(self.command, key)
                    if failure is not None:
                        self.send_error(failure)
                        return
                # Forward the signed Host, path, and headers verbatim.
                connection.request(self.command, self.path, body, dict(self.headers.items()))
                response = connection.getresponse()
                data = response.read()
                if capture_reads and self.command == 'GET' and response.status == 200:
                    trace_read(key, data)
                if observe is not None:
                    observe(self.command, key, body, response.status, data)
                if drop_response is not None and drop_response(self.command, self.path, response, data):
                    self.close_connection = True
                    return
                self.send_response_only(response.status)
                for name, value in response.getheaders():
                    if name.lower() not in ('content-length', 'transfer-encoding', 'connection'):
                        self.send_header(name, value)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                if data:
                    self.wfile.write(data)
            finally:
                connection.close()

        do_GET = do_PUT = do_POST = do_DELETE = forward

        def log_message(self, *args):
            pass

    return ThreadingHTTPServer(('127.0.0.1', 0), TracedS3)


class S3Fixture(BaseHTTPRequestHandler):
    def response(self, code, body=b'', etag=None):
        self.send_response(code)
        self.send_header('Content-Length', str(len(body)))
        if etag is not None:
            self.send_header('ETag', etag)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_PUT(self):
        assert self.headers['Authorization'].startswith('AWS4-HMAC-SHA256 ')
        key = unquote(urlsplit(self.path).path)
        data = self.rfile.read(int(self.headers['Content-Length']))
        assert self.headers['X-Amz-Content-Sha256'] == hashlib.sha256(data).hexdigest()
        etag = '"' + hashlib.md5(data).hexdigest() + '"'
        with object_lock:
            old = objects.get(key)
            if self.headers.get('If-None-Match') == '*' and old is not None:
                self.response(412)
                return
            match = self.headers.get('If-Match')
            if match is not None and (old is None or old[1] != match):
                self.response(412)
                return
            objects[key] = data, etag
        self.response(200, etag=etag)

    def do_GET(self):
        url = urlsplit(self.path)
        key = unquote(url.path)
        query = parse_qs(url.query)
        if query.get('list-type') == ['2']:
            bucket = key.rstrip('/')
            prefix = query['prefix'][0]
            start = bucket + '/' + prefix
            with object_lock:
                names = sorted(path.removeprefix(bucket + '/') for path in objects if path.startswith(start))
            contents = ''.join(f'<Contents><Key>{escape(name)}</Key></Contents>' for name in names)
            body = f'<ListBucketResult><IsTruncated>false</IsTruncated>{contents}</ListBucketResult>'.encode()
            self.response(200, body)
            return
        with object_lock:
            old = objects.get(key)
        if old is None:
            self.response(404)
        elif self.headers.get('If-None-Match') == old[1]:
            self.response(304, etag=old[1])
        else:
            trace_read(key, old[0])
            self.response(200, *old)

    def log_message(self, *args):
        pass

def port_number():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]

def run(args, env, desired=0):
    proc = subprocess.run(args, env=env, capture_output=True, text=True, timeout=20)
    assert (proc.returncode == 0) == (desired == 0), f'{args}: {proc.stdout} {proc.stderr}'
    return proc

def start_node(stack, exe, config, env, port, log_path):
    log = stack.enter_context(log_path.open('w+'))
    process = subprocess.Popen([exe, '--config', str(config)], env=env, stdout=log, stderr=log)

    def stop():
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=5)

    stack.callback(stop)
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and process.poll() is None:
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=0.2):
                return log, stop
        except OSError:
            time.sleep(0.1)
    log.seek(0)
    raise RuntimeError(log.read())


def connect(psql, port, database='orders'):
    return [psql, '-XqAt', '-d', f'postgresql://smoke@127.0.0.1:{port}/{database}?sslmode=disable&connect_timeout=2']


def open_session(stack, args):
    process = subprocess.Popen(args + ['-v', 'VERBOSITY=verbose'], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
    lines = Queue()

    def read():
        for line in process.stdout:
            lines.put(line)
        lines.put(None)

    def close():
        if process.stdin:
            process.stdin.close()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=5)
        process.stdout.close()

    threading.Thread(target=read, daemon=True).start()
    stack.callback(close)

    def query(sql):
        marker = uuid.uuid4().hex
        process.stdin.write(sql + '\n\\echo ' + marker + '\n')
        process.stdin.flush()
        output = []
        while True:
            line = lines.get(timeout=15)
            if line is None:
                raise RuntimeError('psql session closed while executing ' + sql)
            if line.strip() == marker:
                return ''.join(output)
            output.append(line)

    return query


def main():
    endpoint = os.getenv('POLLY_SMOKE_S3_ENDPOINT')
    remote = bool(endpoint)
    writes = os.getenv('POLLY_SMOKE_S3_WRITES', '1') != '0'
    polly = str(Path(os.getenv('POLLY_SMOKE_POLLY', 'build/polly')).resolve())
    pollyd = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    psql = shutil.which('psql')
    assert psql, 'psql is required'
    with tempfile.TemporaryDirectory(prefix='polly-s3-smoke-') as tmp, ExitStack() as stack:
        root = Path(tmp)
        env = dict(os.environ, POLLYTREE_META_DIR=str(root / 'source-meta'))
        bucket = os.getenv('POLLY_SMOKE_S3_BUCKET', 'polly-smoke')
        prefix = 'smoke-' + uuid.uuid4().hex
        if remote:
            fixture = traced_s3_proxy(endpoint)
        else:
            fixture = ThreadingHTTPServer(('127.0.0.1', 0), S3Fixture)
            env.update(AWS_ACCESS_KEY_ID='test-access', AWS_SECRET_ACCESS_KEY='test-secret')
            env.pop('AWS_SESSION_TOKEN', None)
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        stack.callback(fixture.server_close)
        stack.callback(fixture.shutdown)
        endpoint = f'http://127.0.0.1:{fixture.server_port}'
        source = str(root / 'source')
        run([polly, 'init', source], env)
        run([polly, 'sql', source, 'CREATE TABLE items (id BIGINT PRIMARY KEY, balance BIGINT); '
             'INSERT INTO items VALUES (42, 0); CREATE SEQUENCE ticket; '
             'VALUES NEXT VALUE FOR ticket;'], env)
        settings = f'[s3]\nuri = "s3://{bucket}/{prefix}"\nendpoint = "{endpoint}"\nregion = "us-east-1"\n'
        before = root / 'import.toml'
        before.write_text(settings)
        command = [pollyd, 's3-import', '--config', str(before), '--database', 'orders', '--from', source]
        assert run(command, env).stdout == run(command, env).stdout
        run([polly, 'sql', source, 'INSERT INTO items VALUES (99, 0)'], env)
        assert 'different snapshot' in run(command, env, desired=1).stderr

        ports = []
        for mode in ('named', 'meta'):
            pg_port = port_number()
            cfg = root / f'{mode}.toml'
            node_env = dict(env, POLLYTREE_META_DIR=str(root / f'{mode}-meta'))
            named = ('\n[[databases]]\nname="orders"\nengine="pollytree"\n'
                     '[[databases]]\nname="scratch"\nengine="memory"\n') if mode == 'named' else ''
            selection = '["orders"]' if mode == 'named' else '"*"'
            cfg.write_text(f'pg_port={pg_port}\nhttp_addr="127.0.0.1:0"\ntrust_local=true\n'
                           + settings + f'databases={selection}\ncache_dir="{mode}-cache"\n' + named)
            take_reads()
            log, stop = start_node(stack, pollyd, cfg, node_env, pg_port, root / f'{mode}.log')
            try:
                args = connect(psql, pg_port)
                assert run(args + ['-c', 'SELECT id FROM items'], env).stdout.strip() == '42'
                initial_index = verify_cid_reads(f'{mode} cold start', take_reads())
                if not writes:
                    refused = run(args + ['-c', 'INSERT INTO items VALUES (50, 0)'], env, desired=1)
                    assert 'read-only' in refused.stderr, refused.stderr
                if mode == 'named':
                    assert run(connect(psql, pg_port, 'scratch') + ['-c', 'SELECT 7'], env).stdout.strip() == '7'
            except AssertionError as exc:
                log.seek(0)
                raise AssertionError(f'{mode}: {exc}\n{log.read()}') from exc
            ports.append(pg_port)
        print('Import, idempotent retry and cold recovery passed on both nodes.', flush=True)
        if not writes:
            return

        a, b = [open_session(stack, connect(psql, port)) for port in ports]
        assert 'ERROR:' not in a('INSERT INTO items VALUES (41, 0);')
        take_reads()
        assert b('SELECT id FROM items WHERE id = 41;').strip() == '41'
        warm_index = verify_cid_reads('warm refresh', take_reads(), initial_index)
        stop()
        assert 'ERROR:' not in a('INSERT INTO items VALUES (40, 0);')
        take_reads()
        start_node(stack, pollyd, cfg, node_env, pg_port, root / 'meta-restart.log')
        b = open_session(stack, connect(psql, pg_port))
        assert b('SELECT id FROM items WHERE id = 40;').strip() == '40'
        restarted_index = verify_cid_reads('warm restart', take_reads(), warm_index)
        assert 'ERROR:' not in a('CREATE BRANCH cache_probe FROM main;')
        take_reads()
        assert b("SELECT branch_name FROM POLLY_BRANCHES() WHERE branch_name = 'cache_probe';").strip() == 'cache_probe'
        verify_cid_reads('metadata refresh', take_reads(), restarted_index, changed=False)
        assert 'ERROR:' not in a('DROP BRANCH cache_probe;')

        update = 'UPDATE items SET balance = balance + 1 WHERE id = 42;'
        for query in (a, b):
            result = query('BEGIN; ' + update)
            assert 'ERROR:' not in result, result
        barrier = threading.Barrier(2)

        def commit(query):
            barrier.wait(timeout=5)
            return query('COMMIT;')

        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = list(pool.map(commit, (a, b)))
        failed = [idx for idx, outcome in enumerate(outcomes) if '40001' in outcome]
        assert len(failed) == 1, outcomes
        assert 'ERROR:' not in outcomes[1 - failed[0]], outcomes
        retry = (a, b)[failed[0]]
        assert 'ERROR:' not in retry('ROLLBACK; ' + update), outcomes
        for query in (a, b):
            assert query('SELECT balance FROM items WHERE id = 42;').strip() == '2', outcomes
        rolled_back = a('BEGIN; INSERT INTO items VALUES (73, 0); ROLLBACK;')
        assert 'ERROR:' not in rolled_back, rolled_back
        assert b('SELECT count(*) FROM items WHERE id = 73;').strip() == '0'
        assert 'ERROR:' not in a('INSERT INTO items VALUES (74, 0);')
        assert b('SELECT count(*) FROM items WHERE id = 74;').strip() == '1'
        assert 'ERROR:' not in a('CREATE TABLE committed_ddl (id BIGINT PRIMARY KEY); '
                                'INSERT INTO committed_ddl VALUES (9);')
        assert b('SELECT id FROM committed_ddl;').strip() == '9'

        sequence_barrier = threading.Barrier(2)

        def reserve_numbers(query):
            sequence_barrier.wait(timeout=5)
            return [int(query('VALUES NEXT VALUE FOR ticket;').strip()) for _ in range(8)]

        with ThreadPoolExecutor(max_workers=2) as pool:
            allocated = list(pool.map(reserve_numbers, (a, b)))
        assert sorted(allocated[0] + allocated[1]) == list(range(2, 18)), allocated
        assert a('BEGIN; VALUES NEXT VALUE FOR ticket; ROLLBACK;').strip() == '18'
        assert b('VALUES NEXT VALUE FOR ticket;').strip() == '19'
        assert 'ERROR:' not in a('CREATE TABLE numbered (id BIGINT PRIMARY KEY);')
        assert 'ERROR:' not in a('BEGIN; INSERT INTO numbered VALUES (NEXT VALUE FOR ticket);')
        assert b('VALUES NEXT VALUE FOR ticket;').strip() == '21'
        assert 'ERROR:' not in a('COMMIT;')
        assert b('SELECT id FROM numbered;').strip() == '20'
        assert 'ERROR:' not in a('BEGIN; ALTER SEQUENCE ticket RESTART WITH 100;')
        assert b('VALUES NEXT VALUE FOR ticket;').strip() == '22'
        assert '40001' in a('COMMIT;')
        a('ROLLBACK;')
        assert b('VALUES NEXT VALUE FOR ticket;').strip() == '23'
        print('Concurrent sequence reads returned 16 unique values. Rollback consumed its number, and stale ALTER was rejected.')

        assert 'ERROR:' not in a('CREATE BRANCH review FROM main;')
        assert b("SELECT branch_name FROM POLLY_BRANCHES() WHERE branch_name = 'review';").strip() == 'review'
        assert 'ERROR:' not in b('SWITCH BRANCH review; INSERT INTO items VALUES (87, 0); SWITCH BRANCH main;')
        assert a('SELECT count(*) FROM items WHERE id=87;').strip() == '0'
        assert 'ERROR:' not in a('ALTER BRANCH review RENAME TO reviewed;')
        assert b("SELECT branch_name FROM POLLY_BRANCHES() WHERE branch_name = 'review';").strip() == ''
        assert 'ERROR:' not in b('SWITCH BRANCH reviewed;')
        assert b('SELECT id FROM items WHERE id=87;').strip() == '87'
        assert 'ERROR:' not in b('SWITCH BRANCH main;')
        source_head = b("SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = 'reviewed';").strip()
        target_head = b("SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = 'main';").strip()
        assert source_head and target_head
        merged = a(f"MERGE BRANCH reviewed INTO main EXPECT SOURCE '{source_head}' TARGET '{target_head}';")
        assert 'ERROR:' not in merged, merged
        assert b('SELECT id FROM items WHERE id=87;').strip() == '87'
        assert 'ERROR:' not in b('DROP BRANCH reviewed;')
        assert a("SELECT branch_name FROM POLLY_BRANCHES() WHERE branch_name = 'reviewed';").strip() == ''
        assert 'ERROR:' not in a('BEGIN; CREATE BRANCH discarded FROM main; ROLLBACK;')
        assert b("SELECT branch_name FROM POLLY_BRANCHES() WHERE branch_name = 'discarded';").strip() == ''
        print('Both nodes observed branch creation, a branch-local write, rename, merge and drop.')

        recovered_port = port_number()
        recovered_cfg = root / 'recovered.toml'
        recovered_env = dict(env, POLLYTREE_META_DIR=str(root / 'recovered-meta'))
        recovered_cfg.write_text(f'pg_port={recovered_port}\nhttp_addr="127.0.0.1:0"\ntrust_local=true\n'
                                 + settings + 'databases=["orders"]\ncache_dir="recovered-cache"\n')
        take_reads()
        start_node(stack, pollyd, recovered_cfg, recovered_env, recovered_port, root / 'recovered.log')
        assert run(connect(psql, recovered_port) + ['-c', 'SELECT balance FROM items WHERE id = 42'],
                   env).stdout.strip() == '2'
        assert run(connect(psql, recovered_port) + ['-c', 'SELECT id FROM items WHERE id=87'],
                   env).stdout.strip() == '87'
        verify_cid_reads('third node cold start', take_reads())
        assert run(connect(psql, recovered_port) + ['-c', 'VALUES NEXT VALUE FOR ticket'],
                   env).stdout.strip() == '24'
        print('Same-branch race passed: one commit won, one returned 40001, retry preserved both increments.')
        print('Rollback, autocommit, DDL visibility and a third node cold recovery passed.')


if __name__ == '__main__':
    main()
