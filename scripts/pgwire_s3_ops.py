"""S3 streaming, credential reload, and staging GC against a shared repository."""
import base64
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from uuid import uuid4
from urllib.parse import urlencode
import zlib

from pgwire_s3_api import ACCESS, SECRET, client, daemon_logs, field, presign
from pgwire_s3_multipart import completion_body
from pgwire_s3_seed import port_number, run, start_node, traced_s3_proxy


def overwrite(path, data):
    staging = path.with_suffix('.new')
    staging.write_text(data)
    staging.replace(path)


def wait_until(predicate, deadline=12):
    start = time.monotonic()
    while time.monotonic() - start < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError('condition did not become true before the deadline')


def sign_curl(port, path, access=ACCESS, secret=SECRET):
    return ['curl', '--noproxy', '*', '-fsS', '--max-time', '180',
            '--aws-sigv4', 'aws:amz:us-east-1:s3', '--user', f'{access}:{secret}',
            f'http://127.0.0.1:{port}{path}']


def hash_file(path):
    with path.open('rb') as input_file:
        return hashlib.file_digest(input_file, 'sha256').hexdigest()


def main():
    endpoint = os.getenv('POLLY_SMOKE_S3_ENDPOINT')
    polly = str(Path(os.getenv('POLLY_SMOKE_POLLY', 'build/polly')).resolve())
    pollyd = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    with (tempfile.TemporaryDirectory(prefix='polly-s3-ops-') as tmp,
          daemon_logs(Path(tmp)), ExitStack() as cleanup):
        root = Path(tmp)
        deletes = set()
        uploaded = set()
        if endpoint:
            bucket = os.environ['POLLY_SMOKE_S3_BUCKET']

            def trace(method, key, _request, status, _data):
                if '/multipart/parts/' in key and status in (200, 204):
                    if method == 'DELETE':
                        deletes.add(key)
                    elif method == 'PUT':
                        uploaded.add(key)

            proxy = traced_s3_proxy(endpoint, observe=trace, capture_reads=False)
            threading.Thread(target=proxy.serve_forever, daemon=True).start()
            cleanup.callback(proxy.server_close)
            cleanup.callback(proxy.shutdown)
            s3 = (f'[s3]\nuri="s3://{bucket}/ops-{uuid4().hex}"\n'
                  f'endpoint="http://127.0.0.1:{proxy.server_port}"\nregion="us-east-1"\n')
        env = dict(os.environ, POLLYTREE_META_DIR=str(root / 'seed-meta'))
        repo = root / 'repository'
        run([polly, 'init', str(repo)], env)
        if endpoint:
            import_config = root / 'import.toml'
            import_config.write_text(s3)
            run([pollyd, 's3-import', '--config', str(import_config), '--database', 'objects',
                 '--from', str(repo)], env)
        else:
            s3 = ''

        credentials = root / 'credentials.toml'
        primary_secret = root / 'primary.key'
        backup_secret = root / 'backup.key'
        primary_secret.write_text(SECRET)
        backup_secret.write_text('another-client-secret')
        admin_credential = (f'[[credentials]]\naccess_key_id="{ACCESS}"\n'
                            'user="admin"\nsecret_file="primary.key"\n')
        backup_credential = ('[[credentials]]\naccess_key_id="other-client"\n'
                             'user="admin"\nsecret_file="backup.key"\n')
        credentials.write_text(admin_credential + backup_credential)

        def node(name, ttl):
            port = port_number()
            config = root / f'{name}.toml'
            config.write_text(f'pg_port={port_number()}\nhttp_addr="127.0.0.1:{port_number()}"\n'
                              + s3 + (f'databases=["objects"]\ncache_dir="{root / name}"\n' if endpoint else '')
                              + f'[s3_api]\naddr="127.0.0.1:{port}"\ncredentials_file="{credentials}"\n'
                              f'databases=["objects"]\nmultipart_ttl_seconds={ttl}\n'
                              'multipart_gc_interval_seconds=1\n')
            node_env = dict(env, POLLYTREE_META_DIR=str(root / f'{name}-meta'))
            subprocess.run([pollyd, 'auth-bootstrap', 'admin'], input=b'fixture-admin-password\n',
                           env=node_env, check=True, capture_output=True)
            start_node(cleanup, pollyd, config, node_env, port, root / f'node-{name}.log',
                       [] if endpoint else ['--db', f'objects=pollytree:{repo}'])
            return port

        port_a, port_b = node('a', 180), node('b', 4)
        a, b = client(port_a, timeout=180), client(port_b, timeout=180)
        other = client(port_b, access='other-client', secret='another-client-secret')
        a('GET', '/')
        other('GET', '/')

        key = '/objects/branches/main/huge.bin'
        upload_id, = field(a('POST', key + '?uploads', body=b'')[2], 's3:UploadId')
        # Each part exceeds the previous 32 MiB limit, and the object exceeds 256 MiB.
        part_size = 96 * 1024 * 1024
        part_path = root / 'part.bin'
        with part_path.open('wb') as output:
            output.write(b'polly-stream')
            output.truncate(part_size)
        part_digest = hash_file(part_path)
        expected = hashlib.sha256()
        for _ in range(3):
            with part_path.open('rb') as source:
                while data := source.read(256 * 1024):
                    expected.update(data)
        etags = []
        for part, port in enumerate((port_a, port_b, port_b), 1):
            query = urlencode({'uploadId': upload_id, 'partNumber': part})
            result = subprocess.run(sign_curl(port, f'{key}?{query}') + [
                '--upload-file', str(part_path), '--dump-header', '/dev/stderr',
                '--header', f'x-amz-content-sha256: {part_digest}',
            ], check=True, capture_output=True, text=True)
            etag, = [line.partition(':')[2].strip() for line in result.stderr.splitlines()
                     if line.lower().startswith('etag:')]
            etags.append(etag)
        completed = b('POST', key + '?' + urlencode({'uploadId': upload_id}),
                      body=completion_body(*etags))[1]
        assert int(a('HEAD', key)[1]['content-length']) == 3 * part_size
        downloaded = root / 'download.bin'
        subprocess.run(sign_curl(port_a, key) + ['--output', str(downloaded)], check=True)
        assert hash_file(downloaded) == expected.hexdigest()
        assert a('GET', key, 206, headers=(f'Range: bytes={part_size-4}-{part_size+4}',))[2] == (
            b'\0' * 4 + b'polly')
        print('Streamed three 96 MiB uploads and verified the 288 MiB download and Range.', flush=True)

        old_url = presign(port_a, 'HEAD', key, expires=300)
        assert a('HEAD', old_url, signed=False)[0] == 200
        overwrite(primary_secret, 'replacement-client-secret\n')
        a('GET', '/', 403)
        a('HEAD', old_url, 403, signed=False)
        rotated = client(port_a, timeout=180, secret='replacement-client-secret')
        rotated('GET', '/')
        other('GET', '/')
        overwrite(credentials, admin_credential)
        other('GET', '/', 403)
        rotated('GET', '/')
        b_rotated = client(port_b, secret='replacement-client-secret')
        b_rotated('GET', '/')
        print('Rotated one credential and revoked another without restarting either daemon.', flush=True)

        active, = field(rotated('POST', key + '?uploads', body=b'')[2], 's3:UploadId')
        rotated('PUT', key + '?' + urlencode({'uploadId': active, 'partNumber': 1}),
                body=b'expiring stage')
        expired, = field(b_rotated('POST', key + '?uploads', body=b'')[2], 's3:UploadId')
        expired_part = key + '?' + urlencode({'uploadId': expired, 'partNumber': 1})
        b_rotated('PUT', expired_part, 400, body=b'expiring stage',
                  headers=('x-amz-checksum-crc32: AAAAAA==',))
        checksum = base64.b64encode(zlib.crc32(b'expiring stage').to_bytes(4, 'big')).decode()
        _, verified, _ = b_rotated('PUT', expired_part, body=b'expiring stage',
                                   headers=(f'x-amz-checksum-crc32: {checksum}',))
        assert verified['x-amz-checksum-crc32'] == checksum
        if endpoint:
            staged = {path for path in uploaded if f'/{expired}/' in path}
            assert staged
            wait_until(lambda: staged <= deletes)
            completed_staging = {path for path in uploaded if f'/{upload_id}/' in path}
            assert completed_staging
            wait_until(lambda: completed_staging <= deletes)
        else:
            staged_root = repo / '.pollydb' / 'multipart' / 'parts'
            assert (staged_root / expired).is_dir()
            wait_until(lambda: not (staged_root / expired).exists())
            wait_until(lambda: not (staged_root / upload_id).exists())
        rotated('GET', key + '?' + urlencode({'uploadId': expired}), 404)
        assert field(rotated('GET', key + '?' + urlencode({'uploadId': active}))[2],
                     's3:Part/s3:PartNumber') == ['1']
        rotated('DELETE', key + '?' + urlencode({'uploadId': active}), 204)
        rotated('DELETE', key, 204)
        rotated('HEAD', key, 404)
        old_key = f'/objects/commits/{completed["x-polly-commit"]}/huge.bin'
        assert rotated('GET', old_key, 206, headers=('Range: bytes=0-11',))[2] == b'polly-stream'
        print('Collected expired and completed session staging while preserving historical blocks.',
              flush=True)


if __name__ == '__main__':
    main()
