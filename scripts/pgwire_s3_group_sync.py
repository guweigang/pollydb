"""Verify cross-group CID transfer and target publication against local MinIO."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import subprocess
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
import tempfile
import threading
import uuid

from pgwire_s3_api import ACCESS, SECRET, client, field
from pgwire_s3_multipart import completion_body
from pgwire_s3_seed import connect, open_session, port_number, run, start_node, traced_s3_proxy


def object_digest(key):
    return key.rsplit('/', 1)[-1]


def verify_transfer(events, source_prefix, target_prefix, expected):
    digests = set(expected)
    source_gets = Counter(object_digest(key) for method, key, _, status, _ in events
                          if method == 'GET' and key.startswith(source_prefix)
                          and '/objects/' in key and status == 200 and object_digest(key) in digests)
    target_puts = Counter(object_digest(key) for method, key, _, status, _ in events
                          if method == 'PUT' and key.startswith(target_prefix)
                          and '/objects/' in key and status == 200 and object_digest(key) in digests)
    wanted = Counter({digest: count for digest, count in expected.items() if count})
    assert source_gets == target_puts == wanted, (source_gets, target_puts, wanted)


def index_for(events, prefix, put=False):
    method = 'PUT' if put else 'GET'
    objects = [(key, request if put else data) for verb, key, request, status, data in events
               if verb == method and key.startswith(prefix) and status == 200]
    manifests = [json.loads(data) for key, data in objects if '/manifests/' in key]
    digest = manifests[-1]['object_index']
    return json.loads(next(data for key, data in objects if key.endswith('/objects/' + digest)))


def main():
    endpoints = {group: os.environ[f'POLLY_SMOKE_{group.upper()}_S3_ENDPOINT'] for group in ('a', 'b')}
    bucket = os.environ.get('POLLY_SMOKE_S3_BUCKET', 'polly-smoke')
    polly = str(Path(os.getenv('POLLY_SMOKE_POLLY', 'build/polly')).resolve())
    pollyd = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    psql = shutil.which('psql')
    assert psql, 'psql is required'
    prefix = 'group-sync-' + uuid.uuid4().hex
    source_key = f'/{bucket}/{prefix}/a/'
    target_key = f'/{bucket}/{prefix}/b/'
    pending = threading.Event()
    release = threading.Event()
    pause = threading.Event()
    abort_candidate = threading.Event()
    lock = threading.Lock()
    events = []
    peer_events = []

    def before_request(method, key):
        if (abort_candidate.is_set() and method == 'PUT' and key.startswith(target_key)
                and '/manifests/' in key):
            abort_candidate.clear()
            return 503
        if pause.is_set() and method == 'PUT' and key.startswith(target_key) and key.endswith('/HEAD'):
            pause.clear()
            pending.set()
            assert release.wait(timeout=12), 'target write did not finish'

    def observe(method, key, request, status, data):
        with lock:
            events.append((method, key, request, status, data))

    def take_events():
        with lock:
            result = list(events)
            events.clear()
            return result

    with tempfile.TemporaryDirectory(prefix='polly-group-sync-') as tmp, ExitStack() as stack:
        root = Path(tmp)
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(('AWS_', 'POLLY_SMOKE_A_AWS_', 'POLLY_SMOKE_B_AWS_'))}
        env['POLLYTREE_META_DIR'] = str(root / 'import-meta')

        def proxy(origin, before, record):
            server = traced_s3_proxy(origin, before, record)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.server_close)
            stack.callback(server.shutdown)
            return f'http://127.0.0.1:{server.server_port}'

        def record_peer(method, key, request, status, data):
            if request and '/v1/sync/s3/' in key:
                payload = json.loads(request)
                with lock:
                    peer_events.append((key.rsplit('/', 1)[-1], payload.get('key', ''), status))

        s3_proxies = {group: proxy(endpoint, before_request, observe)
                      for group, endpoint in endpoints.items()}
        http_ports = {group: port_number() for group in endpoints}
        object_ports = {group: port_number() for group in endpoints}
        peer_urls = {group: proxy(f'http://127.0.0.1:{port}', None, record_peer)
                     for group, port in http_ports.items()}
        settings = root / 'sync.toml'
        configs = ['version=2\n']
        for group, url in peer_urls.items():
            configs.append(f'[repositories.{group}]\nurl="{url}"\ndatabase="orders"\n'
                           f'token_env="POLLY_{group.upper()}_TOKEN"\n')
        configs.append('[routes.orders_main]\nsource="a"\ntarget="b"\n'
                       'source_branch="main"\ntarget_branch="main"\n')
        settings.write_text('\n'.join(configs))

        repo = str(root / 'seed')
        run([polly, 'init', repo], env)
        run([polly, 'create-table', repo, 'main', 'notes', 'id', 'id:i64,body:markdown'], env)
        run([polly, 'sql', repo, 'CREATE TABLE items (id BIGINT PRIMARY KEY, balance BIGINT); '
             'INSERT INTO items VALUES (1, 100)'], env)
        # The client has Polly-Link bearer tokens only. Each daemon gets credentials
        # for its own MinIO process, with different accounts and S3 endpoints.
        credentials = {group: dict(env, **{name: os.environ[f'POLLY_SMOKE_{group.upper()}_{name}']
                                            for name in ('AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY')})
                       for group in endpoints}
        polly_ports = {}
        primary = {}
        password = 'polly-peer-smoke-password'

        def admin_args(port, db='orders'):
            args = connect(psql, port, db)
            args[-1] = args[-1].replace('smoke@', f'admin:{password}@')
            return args

        for group in ('a', 'b'):
            group_env = credentials[group]
            config = (f'[s3]\nuri="s3://{bucket}/{prefix}/{group}"\nregion="us-east-1"\n'
                      f'endpoint="{s3_proxies[group]}"\n')
            import_config = root / f'import-{group}.toml'
            import_config.write_text(config)
            run([pollyd, 's3-import', '--config', str(import_config),
                 '--database', 'orders', '--from', repo], group_env)
            polly_ports[group] = []
            for node in range(2):
                name = f'{group}-{node}'
                port = port_number()
                cfg = root / f'{name}.toml'
                http_port = http_ports[group] if node == 0 else 0
                cfg.write_text(f'pg_port={port}\nhttp_addr="127.0.0.1:{http_port}"\n'
                               + config + f'databases=["orders"]\ncache_dir="{name}-cache"\n'
                               + (f'peer_config="{settings}"\npeer_name="{group}"\n'
                                  f'[s3_api]\naddr="127.0.0.1:{object_ports[group]}"\n'
                                  f'access_key_id="{ACCESS}"\nuser="admin"\ndatabases=["orders"]\n'
                                  if node == 0 else ''))
                daemon_env = dict(group_env, POLLYTREE_META_DIR=str(root / f'{name}-meta'),
                                  POLLY_S3_API_SECRET=SECRET)
                auth = subprocess.run([pollyd, 'auth-bootstrap', 'admin'], env=daemon_env,
                                      input=password + '\n', capture_output=True, text=True, timeout=20)
                assert auth.returncode == 0, auth.stderr
                _, stop = start_node(stack, pollyd, cfg, daemon_env, port, root / f'{name}.log')
                polly_ports[group].append(port)
                if node == 0:
                    expires = (datetime.now(timezone.utc) + timedelta(days=1)).strftime('%Y-%m-%dT%H:%M:%SZ')
                    token = run(admin_args(port, 'postgres') + ['-v', 'ON_ERROR_STOP=1', '-c',
                                f"CREATE TOKEN sync_peer UNTIL '{expires}';"], env).stdout.strip()
                    assert token and '\n' not in token, 'expected one bearer token'
                    env[f'POLLY_{group.upper()}_TOKEN'] = token
                    stop()
                    primary[group] = (cfg, daemon_env)

        for group, (cfg, group_env) in primary.items():
            remote = 'b' if group == 'a' else 'a'
            token_key = f'POLLY_{remote.upper()}_TOKEN'
            start_node(stack, pollyd, cfg, dict(group_env, **{token_key: env[token_key]}),
                       polly_ports[group][0], root / f'{group}-peer.log')

        sessions = {group: [open_session(stack, admin_args(port)) for port in ports]
                    for group, ports in polly_ports.items()}

        def sql(group, statement, node=0):
            output = sessions[group][node](statement.rstrip(';') + ';')
            assert 'ERROR:' not in output, (group, statement, output)
            return output.strip()

        # A accepts reads only from authenticated callers. A token for B cannot read A.
        req = urllib.request.Request(peer_urls['a'] + '/repos/pollytree/orders/v1/sync/s3/read',
                                     data=b'{"route":"orders_main","key":"databases/orders.json"}',
                                     headers={'Authorization': 'Bearer ' + env['POLLY_B_TOKEN']})
        try:
            urllib.request.urlopen(req, timeout=5)
        except urllib.error.HTTPError as exc:
            assert exc.code == 401
        else:
            raise AssertionError('B token was accepted by A')
        reverse_config = root / 'reverse.toml'
        reverse_config.write_text(settings.read_text() + '\n[routes.reverse]\n'
                                  'source="b"\ntarget="a"\nsource_branch="main"\n'
                                  'target_branch="main"\n')
        rejected = run([polly, 'sync', 'push', '--config', str(reverse_config),
                        '--route', 'reverse'], env, desired=1)
        assert 'must be one-way' in rejected.stderr, rejected.stderr
        drifted = root / 'drifted.toml'
        drifted.write_text(settings.read_text().replace('source_branch="main"', 'source_branch="other"'))
        mismatch = run([polly, 'sync', 'push', '--config', str(drifted),
                        '--route', 'orders_main'], env, desired=1)
        assert 'route differs' in mismatch.stderr, mismatch.stderr

        def sync(action, desired=0):
            proc = run([polly, '--json', 'sync', action, '--config', str(settings),
                        '--route', 'orders_main'], env, desired=desired)
            return proc.stderr if desired else json.loads(proc.stdout)['result']

        assert sync('pull')['status'] == 'up_to_date'
        baseline = index_for(take_events(), target_key)
        # Keep a tree node present in B under a different branch.
        sql('b', 'CREATE BRANCH reuse FROM main; SWITCH BRANCH reuse; INSERT INTO items VALUES (2, 200); SWITCH BRANCH main;')
        sql('a', 'INSERT INTO items VALUES (2, 200); INSERT INTO items VALUES (3, 300);')
        sql('a', 'CREATE BRANCH unrelated FROM main; SWITCH BRANCH unrelated; INSERT INTO items VALUES (99, 999);')
        sql('a', "INSERT INTO notes VALUES (99, '# unrelated document'); SWITCH BRANCH main;")
        take_events()
        with lock:
            peer_events.clear()
        first = sync('push')
        assert first['status'] == 'applied', first
        transfer = take_events()
        src = index_for(transfer, source_key)
        before = index_for(transfer, target_key)
        after = index_for(transfer, target_key, put=True)
        expected = {}
        for kind in ('nodes', 'commits'):
            for digest in src[kind].values():
                expected[digest] = 0
            for cid in after[kind].keys() - before[kind].keys():
                expected[after[kind][cid]] = 1
            assert set(after[kind]) - set(before[kind]), kind
        assert (src['nodes'].keys() & before['nodes'].keys()) - baseline['nodes'].keys(), (
            'test did not create a shared node on an unrelated target branch'
        )
        assert src['nodes'].keys() - after['nodes'].keys(), 'unrelated branch tree leaked'
        assert src['commits'].keys() - after['commits'].keys(), 'unrelated branch commit leaked'
        assert any(file['path'].startswith('markdown/sources/') for file in src['files'])
        assert not any(file['path'].startswith('markdown/sources/') for file in after['files'])
        verify_transfer(transfer, source_key, target_key, expected)
        with lock:
            over_link = Counter(object_digest(key) for op, key, status in peer_events
                                if op == 'read' and status == 200 and object_digest(key) in expected)
            assert [event[0] for event in peer_events if event[0] != 'read'] == ['pull', 'push']
        assert over_link == Counter({digest: times for digest, times in expected.items() if times}), over_link
        assert sql('b', 'SELECT sum(balance) FROM items', node=1) == '600'
        take_events()
        repeat = sync('pull')
        assert repeat['status'] == 'up_to_date', repeat
        verify_transfer(take_events(), source_key, target_key, dict.fromkeys(expected, 0))
        print(f"PUSH copied {first['nodes_copied']} nodes and {first['commits_copied']} commits; repeat PULL copied none.", flush=True)

        sql('a', 'INSERT INTO items VALUES (4, 400)')
        sql('a', "INSERT INTO notes VALUES (1, '# synchronized document')")
        take_events()
        pending.clear()
        release.clear()
        pause.set()
        with ThreadPoolExecutor(max_workers=1) as pool:
            result = pool.submit(sync, 'pull')
            try:
                assert pending.wait(timeout=12), 'PULL did not reach target HEAD publication'
                sql('b', 'CREATE BRANCH concurrent FROM main; SWITCH BRANCH concurrent; INSERT INTO items VALUES (55, 550); SWITCH BRANCH main;')
            finally:
                release.set()
            pulled = result.result(timeout=18)
        assert pulled['status'] == 'applied', pulled
        pull_events = take_events()
        pull_source = index_for(pull_events, source_key)
        pull_target = index_for(pull_events, target_key)
        pull_after = index_for(pull_events, target_key, put=True)
        expected_pull = {digest: 0 for kind in ('nodes', 'commits')
                         for digest in pull_source[kind].values()}
        for kind in ('nodes', 'commits'):
            for cid in pull_after[kind].keys() - pull_target[kind].keys():
                expected_pull[pull_after[kind][cid]] = 1
        verify_transfer(pull_events, source_key, target_key, expected_pull)
        assert sql('b', 'SELECT balance FROM items WHERE id=4', node=1) == '400'
        assert sql('b', "SELECT markdown_metric(body, 'headings') FROM notes WHERE id=1", node=1) == '1'
        assert sql('b', 'SWITCH BRANCH concurrent; SELECT balance FROM items WHERE id=55; SWITCH BRANCH main;', node=1) == '550'
        print('PULL retried after a concurrent write to another target branch and retained both changes.', flush=True)

        a_objects, b_objects = (client(object_ports[group]) for group in ('a', 'b'))
        object_path = '/orders/branches/main/synchronized.bin'
        payload = b'PollyTree object\x00\xff'
        put = a_objects('PUT', object_path, body=payload)[1]
        b_objects('GET', object_path, 404)
        assert sync('push')['status'] == 'applied'
        assert b_objects('GET', object_path)[2] == payload
        commit = put['x-polly-commit']
        assert b_objects('GET', f'/orders/commits/{commit}/synchronized.bin')[2] == payload
        print('Polly-Link transferred the object directory and its referenced payload.', flush=True)

        multipart_path = '/orders/branches/main/multipart.bin'
        upload_id, = field(a_objects('POST', multipart_path + '?uploads', body=b'')[2], 's3:UploadId')
        first, last = b'X' * (5 * 1024 * 1024), b'last part'
        suffix = f'uploadId={upload_id}'
        _, part1, _ = a_objects('PUT', multipart_path + '?partNumber=1&' + suffix, body=first)
        _, part2, _ = a_objects('PUT', multipart_path + '?partNumber=2&' + suffix, body=last)
        complete = completion_body(part1['etag'], part2['etag'])
        completed = a_objects('POST', multipart_path + '?' + suffix, body=complete)[1]
        assert sync('push')['status'] == 'applied'
        assert b_objects('GET', multipart_path)[2] == first + last
        b_objects('GET', multipart_path + '?' + suffix, 404)
        a_objects('DELETE', multipart_path, 204, headers=(f'If-Match: {completed["etag"]}',))
        assert sync('push')['status'] == 'applied'
        b_objects('HEAD', multipart_path, 404)
        history_path = f'/orders/commits/{completed["x-polly-commit"]}/multipart.bin'
        assert b_objects('GET', history_path)[2] == first + last
        print('Polly-Link transferred multipart content and its deletion, preserving history.', flush=True)

        sql('a', 'INSERT INTO items VALUES (7, 700)')
        take_events()
        abort_candidate.set()
        assert '503' in sync('push', 1)
        interrupted = take_events()
        staged_source = index_for(interrupted, source_key)
        staged_target = index_for(interrupted, target_key)
        staged_cids = {digest for kind in ('nodes', 'commits')
                       for cid, digest in staged_source[kind].items()
                       if cid not in staged_target[kind]}
        staged_puts = {object_digest(key) for method, key, _, status, _ in interrupted
                       if method == 'PUT' and status == 200 and key.startswith(target_key)
                       and object_digest(key) in staged_cids}
        assert staged_puts
        assert sql('b', 'SELECT id FROM items WHERE id=7', node=1) == ''
        resumed = sync('pull')
        assert resumed['status'] == 'applied' and resumed['nodes_copied'] == resumed['commits_copied'] == 0, resumed
        verify_transfer(take_events(), source_key, target_key, dict.fromkeys(staged_puts, 0))
        assert sql('b', 'SELECT id FROM items WHERE id=7', node=1) == '7'
        print('A failed manifest write left B unchanged; a fresh PULL reused every staged CID.', flush=True)

        sql('a', 'INSERT INTO items VALUES (5, 500)')
        pending.clear()
        release.clear()
        pause.set()
        take_events()
        with ThreadPoolExecutor(max_workers=1) as pool:
            result = pool.submit(sync, 'push', 1)
            try:
                assert pending.wait(timeout=12), 'PUSH did not reach target HEAD publication'
                sql('b', 'INSERT INTO items VALUES (6, 600)')
                b_head = sql('b', "SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name='main'")
            finally:
                release.set()
            error = result.result(timeout=18)
        assert '40001' in error and 'diverged' in error and b_head in error, error
        attempts = take_events()
        assert any(method == 'PUT' and key.startswith(target_key) and key.endswith('/HEAD')
                   and status == 412 for method, key, _, status, _ in attempts), attempts
        assert sql('b', "SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name='main'", node=1) == b_head
        assert sql('b', 'SELECT id FROM items WHERE id IN (5,6)', node=1) == '6'
        assert sql('a', 'SELECT id FROM items WHERE id IN (5,6)', node=1) == '5'
        print('Concurrent target main commit won; Polly-Link PUSH returned 40001 and both groups retained their own commits.')
        sql('b', 'CREATE SEQUENCE test_sequence')
        assert '55000' in sync('pull', 1)


if __name__ == '__main__':
    main()
