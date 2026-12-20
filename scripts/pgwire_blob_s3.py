"""Local repository, S3-backed objects and SQL BLOBs. No cloud credentials needed."""
from contextlib import ExitStack
from hashlib import sha256
from http.server import ThreadingHTTPServer
import os
import json
from concurrent.futures import ThreadPoolExecutor
import time
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit
from xml.etree import ElementTree

from pgwire_s3_api import ACCESS, SECRET, client, daemon_logs, field
from pgwire_s3_multipart import completion_body
from pgwire_s3_seed import S3Fixture, objects, port_number, run, start_node, take_reads


class Bucket(S3Fixture):
    fail = False
    reject_delete = False
    delay_key = None
    deleting = threading.Event()
    proceed = threading.Event()
    racing_put = threading.Event()

    def do_GET(self):
        query = parse_qs(urlsplit(self.path).query)
        if 'list-type' not in query:
            return super().do_GET()
        prefix = '/hybrid-test/' + query['prefix'][0]
        names = sorted(k for k in objects if k.startswith(prefix))
        start = int(query.get('continuation-token', ['0'])[0])
        end = start + 3
        more = end < len(names)
        xml = f'<ListBucketResult><IsTruncated>{str(more).lower()}</IsTruncated>'
        if more:
            xml += f'<NextContinuationToken>{end}</NextContinuationToken>'
        for key in names[start:end]:
            data, tag = objects[key]
            year = 2099 if data == b'young' else 2000
            xml += (f'<Contents><Key>{key.removeprefix("/hybrid-test/")}</Key>'
                    f'<LastModified>{year}-01-01T00:00:00.000Z</LastModified>'
                    f'<ETag>{tag}</ETag><Size>{len(data)}</Size></Contents>')
        self.response(200, (xml+'</ListBucketResult>').encode())

    def do_DELETE(self):
        if self.reject_delete or self.headers.get('If-Match') != objects[self.path][1]:
            return self.response(412)
        if self.path == self.delay_key:
            self.deleting.set()
            assert self.proceed.wait(10)
        del objects[self.path]
        self.response(204)

    def do_PUT(self):
        if self.path == self.delay_key:
            self.racing_put.set()
        if self.fail:
            self.rfile.read(int(self.headers['Content-Length']))
            return self.response(503)
        assert self.headers['If-None-Match'] == '*'
        super().do_PUT()


def main():
    exe = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    polly = str(Path(os.getenv('POLLY_SMOKE_POLLY', 'build/polly')).resolve())
    with tempfile.TemporaryDirectory(prefix='hybrid-') as tmp, daemon_logs(Path(tmp)), ExitStack() as stack:
        work = Path(tmp)
        bucket = ThreadingHTTPServer(('127.0.0.1', 0), Bucket)
        threading.Thread(target=bucket.serve_forever, daemon=True).start()
        stack.callback(bucket.server_close)
        stack.callback(bucket.shutdown)
        env = dict(os.environ, POLLYTREE_META_DIR=str(work/'meta'), POLLY_S3_API_SECRET=SECRET,
                   AWS_ACCESS_KEY_ID='fixture-key', AWS_SECRET_ACCESS_KEY='fixture-secret',
                   AWS_SESSION_TOKEN='', PGPASSWORD='fixture-admin-password')
        run([polly, 'init', str(work/'repo')], env)
        subprocess.run([exe, 'auth-bootstrap', 'admin'], input=(env['PGPASSWORD']+'\n').encode(),
                       env=env, check=True, capture_output=True)
        pg, port = port_number(), port_number()
        cfg = work/'pollyd.toml'
        cfg.write_text(f'''pg_port={pg}
http_addr="127.0.0.1:{port_number()}"
[s3_api]
addr="127.0.0.1:{port}"
access_key_id="{ACCESS}"
user="admin"
databases=["objects"]
''')
        mounts = ['--db', 'objects=pollytree:' + str(work/'repo')]

        def start():
            return start_node(stack, exe, cfg, env, port, work/'node.log', mounts)[1]

        def sql(query, fail=False):
            return run(['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-d',
                        f'postgresql://admin@127.0.0.1:{pg}/objects?sslmode=disable', '-c', query],
                       env, int(fail)).stdout.strip()

        api = client(port, timeout=60)
        path = '/objects/branches/main/sample.bin'
        stop = start()
        def status():
            return json.loads(api('GET', '/objects/_storage?history=0&offset=0')[2])

        def control(action, expected=204):
            api('POST', '/objects/_storage?action='+action, expected, body=b'')

        assert status()['mode'] == 'local'
        control('gc',409)
        old = api('PUT', path, body=b'local')[1]['x-polly-commit']
        stop()
        cfg.write_text(cfg.read_text()+f'''[blob_store]
backend="s3"
bucket="hybrid-test"
prefix="assets/"
region="us-east-1"
endpoint="http://127.0.0.1:{bucket.server_port}"
cache_dir="cache"
databases=["objects"]
''')
        stop = start()
        sql('CREATE TABLE assets (id INTEGER PRIMARY KEY, payload BLOB)')
        head = "SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name='main'"
        historical = api('PUT', path, body=b'hello')[1]['x-polly-commit']
        sql("INSERT INTO assets VALUES (1, X'68656c6c6f')")
        assert len(objects) == 1, list(objects)
        print('Single PUT and inline SQL share one block')
        first = b'X'*(5*1024*1024)
        second = b'Y\x00Z'
        data = first+second
        def upload():
            uid, = field(api('POST', path+'?uploads', body=b'')[2], 's3:UploadId')
            tag = api('PUT', path+f'?partNumber=1&uploadId={uid}', body=first)[1]['etag']
            return uid, tag

        def finish(uid, tag, blob=False):
            tag2 = api('PUT', path+f'?partNumber=2&uploadId={uid}', body=second)[1]['etag']
            suffix = '&polly-blob=stage' if blob else ''
            return api('POST', path+'?uploadId='+uid+suffix, body=completion_body(tag, tag2))

        uid, tag = upload()
        stop()
        hybrid = cfg.read_text()
        cfg.write_text(hybrid.replace('prefix="assets/"', 'prefix="another/"'))
        stop = start()
        api('GET', path+'?uploadId='+uid, 409)
        stop()
        cfg.write_text(hybrid)
        stop = start()
        finish(uid, tag)
        before = sql(head)
        sealed = ElementTree.fromstring(finish(*upload(), blob=True)[2])
        assert sealed.findtext('Digest') == sha256(data).hexdigest()
        assert sql(head) == before
        ticket = sealed.findtext('Ticket')
        insert = f"INSERT INTO assets VALUES (2, POLLY_BLOB_UPLOAD(CAST('{ticket}' AS VARCHAR(96))))"
        Bucket.fail = True
        sql(insert, fail=True)
        assert sql(head) == before
        Bucket.fail = False
        sql(insert)
        assert len(objects) == 5, list(objects)
        for key, (payload, _) in objects.items():
            assert key == '/hybrid-test/assets/object-blobs/'+sha256(payload).hexdigest(), key
        assert len(list((work/'repo').rglob('object-blobs/*'))) == 1
        stop()
        shutil.rmtree(work/'cache')
        stop = start()
        assert api('GET', f'/objects/commits/{old}/sample.bin')[2] == b'local'
        take_reads()
        assert api('GET', path, 206, headers=('Range: bytes=5242879-5242881',))[2] == b'XY\x00'
        assert len(take_reads()) == 3
        assert api('GET', path)[2] == data
        assert not take_reads()
        # Corrupt a cache block. Only that block should be fetched again.
        cached, = (work/'cache').rglob(sha256(second).hexdigest())
        cached.write_bytes(b'bad')
        assert api('GET', path, 206, headers=('Range: bytes=-3',))[2] == second
        assert cached.read_bytes() == second and len(take_reads()) == 1
        assert api('GET', f'/objects/commits/{historical}/sample.bin')[2] == b'hello'
        cid = sql(head)
        token = sql(f"SELECT POLLY_BLOB_DOWNLOAD(payload, CAST('{cid}' AS VARCHAR(64))) FROM assets WHERE id=2")
        assert api('GET', f'/objects/_download?blob={token}&commit={cid}', 206,
                   headers=('Range: bytes=5242879-5242881',))[2] == b'XY\x00'
        assert sql('SELECT POLLY_BLOB_SHA256(payload) FROM assets WHERE id=2') == sha256(data).hexdigest()
        assert sql('SELECT payload FROM assets WHERE id=1') == r'\x68656c6c6f'
        assert sql('SELECT POLLY_BLOB_HEX(payload, CAST(5242879 AS BIGINT), CAST(3 AS INTEGER)) FROM assets WHERE id=2').lower() == '585900'
        print('Multipart, ticket, restart, local history, cold Range and cache OK')
        before = sql(head)
        # An existing key with the wrong bytes must not be mistaken for a successful duplicate.
        bad = b'colliding-key'
        key = '/hybrid-test/assets/object-blobs/'+sha256(bad).hexdigest()
        objects[key] = b'corrupt', '"bad"'
        api('PUT', path, 500, body=bad)
        assert sql(head) == before
        Bucket.fail = True
        api('PUT', path, 500, body=b'unpublished')
        sql("INSERT INTO assets VALUES (3, X'11')", fail=True)
        assert sql(head) == before and sql('SELECT COUNT(*) FROM assets') == '2'
        assert api('GET', path)[2] == data
        print('Failed writes preserve HEAD and existing data')
        Bucket.fail = False
        objects.pop(key)
        prefix = '/hybrid-test/assets/object-blobs/'

        def remote(data):
            return prefix + sha256(data).hexdigest()

        def maintain(command, *flags, fail=False):
            return run([exe, 'blob-'+command, '--config', str(cfg), *mounts, *flags], env, int(fail)).stdout

        sql("INSERT INTO assets VALUES (3, X'1234')")
        sql("UPDATE assets SET payload=X'5678' WHERE id=3")
        for part in (b'active', b'aborted'):
            uid, = field(api('POST', path+'?uploads', body=b'')[2], 's3:UploadId')
            api('PUT', path+f'?partNumber=1&uploadId={uid}', body=part)
            if part == b'aborted':
                api('DELETE', path+'?uploadId='+uid, 204)
        objects[remote(b'young')] = b'young', '"young"'
        objects[prefix+'keep.txt'] = b'other', '"other"'
        maintain('migrate', '--apply', fail=True)
        assert 'files=1' in maintain('migrate')
        assert remote(b'local') not in objects
        stop()
        local, = (work/'repo').rglob('object-blobs/*')
        Bucket.fail = True
        maintain('migrate', '--apply', '--prune-local', fail=True)
        assert local.read_bytes() == b'local'
        Bucket.fail = False
        maintain('migrate', '--apply')
        assert objects[remote(b'local')][0] == local.read_bytes()
        saved = objects[remote(b'local')]
        objects[remote(b'local')] = b'wrong', '"wrong"'
        maintain('migrate', '--apply', '--prune-local', fail=True)
        assert local.read_bytes() == b'local'
        objects[remote(b'local')] = saved
        Bucket.fail = True  # already uploaded, no further PUT needed
        maintain('migrate', '--apply', '--prune-local')
        Bucket.fail = False
        assert not local.exists()
        print('Offline migration, retry and verified pruning OK')
        flags = ('--apply', '--exclusive-prefix')
        maintain('gc', '--apply', fail=True)
        previous = set(objects)
        preview = maintain('gc')
        assert 'candidates=1 ' in preview and sha256(b'aborted').hexdigest() in preview, preview
        assert previous == set(objects)
        manifest = next(k for k, (v, _) in objects.items() if v.startswith(b'{'))
        saved = objects.pop(manifest)
        maintain('gc', *flags, fail=True)
        objects[manifest] = saved
        assert previous == set(objects)
        Bucket.reject_delete = True
        maintain('gc', *flags, fail=True)
        assert previous == set(objects)
        Bucket.reject_delete = False
        maintain('gc', *flags)
        assert previous - set(objects) == {remote(b'aborted')}
        assert 'candidates=0 ' in maintain('gc')
        print('Paginated GC protects SQL history, active parts, manifests and young objects')
        cfg.write_text(hybrid.replace('cache_dir="cache"', 'cache_dir="cache"\ncache_max_bytes=5'))
        stop = start()

        def cached_bytes():
            return sum(f.stat().st_size for f in (work/'cache').rglob('*') if len(f.name) == 64 and f.is_file())

        assert cached_bytes() <= 5
        assert api('GET', path)[2] == data
        assert cached_bytes() <= 5
        assert api('GET', f'/objects/commits/{old}/sample.bin')[2] == b'local'
        assert cached_bytes() == 5
        report = status()
        assert report['mode'] == 'hybrid' and report['cache_bytes'] == report['cache_limit'] == 5
        assert [entry['result'] for entry in report['history']] == ['deleted', 'failed'], report
        assert api('GET', f'/objects/commits/{historical}/sample.bin')[2] == b'hello'
        assert cached_bytes() == 5 and not list((work/'cache').rglob(sha256(b'local').hexdigest()))
        assert sql('SELECT payload FROM assets WHERE id=3') == r'\x5678'
        cache_lock, = (work/'cache').rglob('.cache.lock')
        keep = cache_lock.parent/'keep.txt'
        keep.write_text('not a cache block')
        before_clear = set(objects)
        control('clear-cache')
        assert status()['cache_bytes'] == 0 and keep.exists() and before_clear == set(objects)
        control('gc',409)
        control('bad-action',400)
        assert api('GET', f'/objects/commits/{historical}/sample.bin')[2] == b'hello'
        print('Startup trim, oversized block bypass and capacity eviction OK')
        stop()
        # Restore two referenced blocks to their pre-migration local layout.
        legacy = [b'hello', bytes.fromhex('5678')]
        for data in legacy:
            (local.parent / sha256(data).hexdigest()).write_bytes(objects.pop(remote(data))[0])
        cfg.write_text(hybrid + '''
[blob_store.migration]
enabled=false
concurrency=1
max_bytes_per_second=1
prune_local=true
prune_after_seconds=2
[blob_store.gc]
enabled=true
exclusive_prefix=true
interval_seconds=1
grace_seconds=1
quarantine_seconds=2
batch_size=1
''')
        jobs = local.parent.parent / 'blob-jobs'
        jobs.mkdir(exist_ok=True)
        pause = jobs/'pause'


        def eventually(check):
            for _ in range(180):
                if check():
                    return
                time.sleep(0.1)
            raise AssertionError((work/'node.log').read_text()[-1800:])

        def state(name):
            return next((json.loads(p.read_text()) for p in jobs.rglob(name+'.json')), {})

        stop = start()
        assert sql('SELECT payload FROM assets WHERE id=3') == r'\x5678'
        assert all(remote(x) not in objects for x in legacy)
        control('start')
        control('start',409)
        control('pause')
        assert status()['migration'] == 'paused' and pause.exists()
        stop()
        stop = start()
        assert status()['migration'] == 'paused'
        control('resume')
        assert not pause.exists()
        eventually(lambda: state('migration').get('files') == 1)
        stop()
        assert sum(remote(x) in objects for x in legacy) == 1
        cfg.write_text(cfg.read_text().replace('max_bytes_per_second=1', 'max_bytes_per_second=10000').replace('enabled=false','enabled=true'))
        resurrect = b'transaction'
        orphan = b'abandoned'
        for data in (resurrect, orphan):
            objects[remote(data)] = data, '"fixture"'
        stop = start()
        eventually(lambda: sha256(resurrect).hexdigest() in state('quarantine'))
        report = status()
        assert report['gc_enabled'] and sha256(orphan).hexdigest() in [b['digest'] for b in report['quarantine']]
        assert remote(orphan) in objects
        conn = subprocess.Popen(['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-d',
                                 f'postgresql://admin@127.0.0.1:{pg}/objects?sslmode=disable'],
                                env=env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        stack.callback(conn.terminate)
        conn.stdin.write(f"BEGIN;\nINSERT INTO assets VALUES (4, X'{resurrect.hex()}');\n\\echo pending\n")
        conn.stdin.flush()
        assert select.select([conn.stdout], [], [], 10)[0]
        assert conn.stdout.readline().strip() == 'pending'
        eventually(lambda: remote(orphan) not in objects)
        eventually(lambda: sha256(resurrect).hexdigest() not in state('quarantine'))
        assert remote(resurrect) in objects
        assert remote(b'active') in objects
        conn.communicate('COMMIT;\n', timeout=10)
        assert conn.returncode == 0
        eventually(lambda: state('migration').get('pruned'))
        assert state('migration')['files'] == 2
        assert not list(local.parent.glob('?'*64))
        assert sql('SELECT payload FROM assets WHERE id=4') == r'\x'+resurrect.hex()
        assert sql('SELECT payload FROM assets WHERE id=3') == r'\x5678'
        assert api('GET', f'/objects/commits/{historical}/sample.bin')[2] == b'hello'
        print('Online pause, restart, verified prune, quarantine and pending SQL pins OK')
        race = b'reuse-after-delete'
        Bucket.delay_key = remote(race)
        objects[remote(race)] = race, '"race"'
        assert Bucket.deleting.wait(12)
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(api, 'PUT', path, body=race)
            try:
                assert not Bucket.racing_put.wait(0.4)
                assert not future.done()
            finally:
                Bucket.proceed.set()
            future.result(timeout=10)
        assert Bucket.racing_put.is_set()
        assert objects[remote(race)][0] == api('GET', path)[2] == race
        run(['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-d',
             f'postgresql://admin@127.0.0.1:{pg}/objects?sslmode=disable',
             '-c', 'BEGIN', '-c', "INSERT INTO assets VALUES (5, X'cafe')", '-c', 'ROLLBACK'], env)
        assert remote(bytes.fromhex('cafe')) in objects
        eventually(lambda: remote(bytes.fromhex('cafe')) not in objects)
        assert remote(race) in objects and remote(resurrect) in objects
        report = status()
        assert report['migration'] == 'pruned' and report['verified_files'] == report['total_files'] == 2
        assert report['history'][0]['source'] == 'auto' and report['history'][0]['bytes'] == 2
        stop()
        cfg.write_text(cfg.read_text().replace('[blob_store.gc]\nenabled=true','[blob_store.gc]\nenabled=false'))
        manual = b'manual-gc'
        objects[remote(manual)] = manual, '"manual"'
        stop = start()
        assert not status()['gc_enabled'] and status()['gc_available']
        control('gc')
        eventually(lambda: status()['gc_result'] == 'completed')
        assert remote(manual) in objects and sha256(manual).hexdigest() in state('quarantine')
        time.sleep(2.1)
        control('gc')
        eventually(lambda: not status()['gc_running'])
        assert remote(manual) not in objects and status()['history'][0]['source'] == 'manual'
        print('Manual migration controls, cache clearing and two-pass GC OK')
        print('Storage status, cache, migration, quarantine and GC history OK')
        print('Concurrent DELETE and duplicate PUT serialized, rollback pins released')


if __name__ == '__main__':
    main()
