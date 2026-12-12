"""Verify cross-group CID transfer and target publication against local MinIO."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import tempfile
import threading
import uuid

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
    endpoint = os.environ['POLLY_SMOKE_S3_ENDPOINT']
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
        env = dict(os.environ, POLLYTREE_META_DIR=str(root / 'import-meta'))
        for group in ('A', 'B'):
            for name in ('AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY', 'AWS_SESSION_TOKEN'):
                if name in env:
                    env[f'POLLY_{group}_{name}'] = env[name]
        proxy = traced_s3_proxy(endpoint, before_request, observe)
        threading.Thread(target=proxy.serve_forever, daemon=True).start()
        stack.callback(proxy.server_close)
        stack.callback(proxy.shutdown)
        proxy_endpoint = f'http://127.0.0.1:{proxy.server_port}'
        repo = str(root / 'seed')
        run([polly, 'init', repo], env)
        run([polly, 'create-table', repo, 'main', 'notes', 'id', 'id:i64,body:markdown'], env)
        run([polly, 'sql', repo, 'CREATE TABLE items (id BIGINT PRIMARY KEY, balance BIGINT); '
             'INSERT INTO items VALUES (1, 100)'], env)
        polly_ports = {}
        for group in ('a', 'b'):
            settings = (f'[s3]\nuri="s3://{bucket}/{prefix}/{group}"\nregion="us-east-1"\n'
                        f'endpoint="{endpoint}"\n')
            import_config = root / f'import-{group}.toml'
            import_config.write_text(settings)
            run([pollyd, 's3-import', '--config', str(import_config),
                 '--database', 'orders', '--from', repo], env)
            polly_ports[group] = []
            for node in range(2):
                name = f'{group}-{node}'
                port = port_number()
                cfg = root / f'{name}.toml'
                cfg.write_text(f'pg_port={port}\nhttp_addr="127.0.0.1:0"\ntrust_local=true\n'
                               + settings + f'databases=["orders"]\ncache_dir="{name}-cache"\n')
                daemon_env = dict(env, POLLYTREE_META_DIR=str(root / f'{name}-meta'))
                start_node(stack, pollyd, cfg, daemon_env, port, root / f'{name}.log')
                polly_ports[group].append(port)

        sessions = {group: [open_session(stack, connect(psql, port)) for port in ports]
                    for group, ports in polly_ports.items()}

        def sql(group, statement, node=0):
            output = sessions[group][node](statement.rstrip(';') + ';')
            assert 'ERROR:' not in output, (group, statement, output)
            return output.strip()

        settings = root / 'sync.toml'
        configs = ['version=1\n']
        for group in ('a', 'b'):
            configs.append(f'[repositories.{group}]\nuri="s3://{bucket}/{prefix}/{group}"\n'
                           f'region="us-east-1"\nendpoint="{proxy_endpoint}"\ndatabase="orders"\n'
                           f'credential_env_prefix="POLLY_{group.upper()}"\n')
        configs.append('[routes.orders_main]\nsource="a"\ntarget="b"\n'
                       'source_branch="main"\ntarget_branch="main"\n')
        settings.write_text('\n'.join(configs))
        reverse_config = root / 'reverse.toml'
        reverse_config.write_text(settings.read_text() + '\n[routes.reverse]\n'
                                  'source="b"\ntarget="a"\nsource_branch="main"\n'
                                  'target_branch="main"\n')
        rejected = run([polly, 'sync', 'push', '--config', str(reverse_config),
                        '--route', 'reverse'], env, desired=1)
        assert 'must be one-way' in rejected.stderr, rejected.stderr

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
        print('Concurrent target main commit won; PUSH returned 40001 and both groups retained their own commits.')
        sql('b', 'CREATE SEQUENCE test_sequence')
        assert '55000' in sync('pull', 1)


if __name__ == '__main__':
    main()
