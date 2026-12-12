"""Exercise pollyd S3 requests with curl and an independent presigner."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
import hmac
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import quote, urlencode
from uuid import uuid4
import xml.etree.ElementTree as ET
import zlib

from pgwire_s3_seed import port_number, run, start_node


NS = {'s3': 'http://s3.amazonaws.com/doc/2006-03-01/'}
ACCESS = 'fixture-s3-access'
SECRET = 'fixture-s3-signing-secret'


def client(port, timeout=10, access=ACCESS, secret=SECRET):
    def request(method, path, expected=200, body=None, signed=True, headers=()):
        args = ['curl', '--noproxy', '*', '-sS', '--max-time', str(timeout),
                '--dump-header', '/dev/stderr', '--write-out', '%{http_code}']
        if signed:
            args += ['--aws-sigv4', 'aws:amz:us-east-1:s3', '--user', f'{access}:{secret}']
        args += ['--head'] if method == 'HEAD' else ['--request', method]
        if body is not None:
            args += ['--data-binary', '@-']
        for header in headers:
            args += ['--header', header]
        result = subprocess.run(args + [f'http://127.0.0.1:{port}{path}'],
                                input=body, capture_output=True, check=True)
        status = int(result.stdout[-3:])
        assert status in (expected if isinstance(expected, tuple) else (expected,)), (
            method, path, status, result.stdout[:-3], result.stderr)
        metadata = {}
        for line in result.stderr.decode().splitlines():
            name, sep, value = line.partition(':')
            if sep:
                metadata[name.lower()] = value.strip()
        return status, metadata, b'' if method == 'HEAD' else result.stdout[:-3]
    return request



def presign(port, method, path, *, expires=900, age=0, headers=None):
    date = (datetime.now(timezone.utc) - timedelta(seconds=age)).strftime('%Y%m%dT%H%M%SZ')
    scope = f'{date[:8]}/us-east-1/s3/aws4_request'
    signed = dict(headers or {}, host=f'127.0.0.1:{port}')
    names = ';'.join(sorted(signed))
    canonical_headers = ''.join(f'{name}:{signed[name]}\n' for name in sorted(signed))
    query = urlencode(sorted({
        'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
        'X-Amz-Credential': f'{ACCESS}/{scope}',
        'X-Amz-Date': date,
        'X-Amz-Expires': expires,
        'X-Amz-SignedHeaders': names,
    }.items()), quote_via=quote)
    canonical = f'{method}\n{path}\n{query}\n{canonical_headers}\n{names}\nUNSIGNED-PAYLOAD'
    message = f'AWS4-HMAC-SHA256\n{date}\n{scope}\n{hashlib.sha256(canonical.encode()).hexdigest()}'
    key = ('AWS4' + SECRET).encode()
    for component in scope.split('/'):
        key = hmac.digest(key, component.encode(), 'sha256')
    return f'{path}?{query}&X-Amz-Signature={hmac.digest(key, message.encode(), "sha256").hex()}'


def delete_objects(api, objects, quiet=False):
    document = ET.Element('Delete', xmlns=NS['s3'])
    for key, etag in objects:
        obj = ET.SubElement(document, 'Object')
        ET.SubElement(obj, 'Key').text = key
        if etag:
            ET.SubElement(obj, 'ETag').text = etag
    if quiet:
        ET.SubElement(document, 'Quiet').text = 'true'
    payload = ET.tostring(document)
    checksum = base64.b64encode(hashlib.md5(payload).digest()).decode()
    return api('POST', '/objects?delete', body=payload, headers=(f'Content-MD5: {checksum}',))[2]

def list_query(**kwargs):
    return '/objects?' + urlencode({'list-type': 2, **kwargs}, quote_via=quote)


def field(body, path):
    return [node.text for node in ET.fromstring(body).findall(path, NS)]


@contextmanager
def daemon_logs(root):
    try:
        yield
    except Exception:
        for path in root.glob('node-*.log'):
            print(f'{path.name}:\n{path.read_text()}', file=sys.stderr)
        raise


def main():
    polly = str(Path(os.getenv('POLLY_SMOKE_POLLY', 'build/polly')).resolve())
    pollyd = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    endpoint = os.getenv('POLLY_SMOKE_S3_ENDPOINT')
    with (tempfile.TemporaryDirectory(prefix='polly-s3-api-') as tmp,
          daemon_logs(Path(tmp)), ExitStack() as stack):
        root = Path(tmp)
        repo = root / 'repository'
        env = dict(os.environ, POLLYTREE_META_DIR=str(root / 'meta'), POLLY_S3_API_SECRET=SECRET)
        run([polly, 'init', str(repo)], env)
        subprocess.run([pollyd, 'auth-bootstrap', 'admin'], input=b'fixture-admin-password\n',
                       env=env, check=True, capture_output=True)
        s3 = ''
        if endpoint:
            bucket = os.environ['POLLY_SMOKE_S3_BUCKET']
            s3 = (f'[s3]\nuri="s3://{bucket}/endpoint-{uuid4().hex}"\n'
                  f'endpoint="{endpoint}"\nregion="us-east-1"\n')
            config = root / 'import.toml'
            config.write_text(s3)
            run([pollyd, 's3-import', '--config', str(config), '--database', 'objects',
                 '--from', str(repo)], env)

        def node(index):
            port = port_number()
            pg_port = port_number()
            config = root / f'node-{index}.toml'
            config.write_text(
                f'pg_port={pg_port}\nhttp_addr="127.0.0.1:{port_number()}"\n'
                f'[[databases]]\nname="objects"\nengine="pollytree"\npath="{repo}"\n'
                '[[databases]]\nname="ram"\nengine="memory"\n'
                f'[s3_api]\naddr="127.0.0.1:{port}"\naccess_key_id="{ACCESS}"\n'
                'user="admin"\ndatabases="*"\n'
                + (s3 + f'databases=["objects"]\ncache_dir="{root / f"cache-{index}"}"\n'
                   if endpoint else ''))
            _, stop = start_node(stack, pollyd, config, env, port, root / f'node-{index}.log')
            return client(port), stop, pg_port, port

        api, stop, pg_port, api_port = node(1)
        api('GET', '/', 403, signed=False)
        assert field(api('GET', '/')[2], 's3:Buckets/s3:Bucket/s3:Name') == ['objects']
        assert api('HEAD', '/objects')[1]['x-amz-bucket-region'] == 'us-east-1'
        api('HEAD', '/ram', 404)
        api('PUT', '/objects/branches/main/too-big', 413, b'x' * (8 * 1024 * 1024 + 1))
        api('HEAD', '/objects/branches/main/too-big', 404)

        location = '/objects/branches/main/a%20file.bin'
        payload = b'hello\x00\xffworld'
        checksum = base64.b64encode(zlib.crc32(payload).to_bytes(4, 'big')).decode()
        api('PUT', location, 400, payload, headers=('x-amz-checksum-crc32: AAAAAA==',))
        api('HEAD', location, 404)
        _, put, _ = api('PUT', location, body=payload, headers=(
            'If-None-Match: *', 'Content-Type: application/x-example',
            'x-amz-sdk-checksum-algorithm: CRC32', f'x-amz-checksum-crc32: {checksum}'))
        assert put['x-amz-checksum-crc32'] == checksum
        assert put['etag'] == f'"{hashlib.md5(payload).hexdigest()}"'
        commit = put['x-polly-commit']
        historical = f'/objects/commits/{commit}/a%20file.bin'
        _, head, _ = api('HEAD', location)
        assert (head['content-length'], head['content-type'], head['x-polly-commit']) == (
            str(len(payload)), 'application/x-example', commit)
        assert api('GET', location)[2] == payload
        _, partial, contents = api('GET', location, 206, headers=('Range: bytes=5-7',))
        assert partial['content-range'] == 'bytes 5-7/12'
        assert contents == payload[5:8]
        assert api('HEAD', location, headers=('Range: bytes=5-7',))[1]['content-length'] == '3'
        assert api('GET', location, 206, headers=('Range: bytes=-5',))[2] == b'world'
        assert api('GET', location, 416, headers=('Range: bytes=100-',))[1]['content-range'] == 'bytes */12'
        api('GET', location, 304, headers=(f'If-None-Match: {put["etag"]}',))
        api('PUT', location, 412, b'rejected', headers=('If-None-Match: *',))
        api('PUT', location, 412, b'rejected', headers=('If-Match: "wrong"',))
        api('PUT', historical, 405, b'rejected')

        api('PUT', '/objects/branches/main/z/nested', body=b'')
        first_page = api('GET', list_query(prefix='branches/main/', **{'max-keys': 1}))[2]
        assert field(first_page, 's3:Contents/s3:Key') == ['branches/main/a file.bin']
        token, = field(first_page, 's3:NextContinuationToken')
        api('PUT', '/objects/branches/main/b-new', body=b'new')
        second_page = api('GET', list_query(prefix='branches/main/', **{'continuation-token': token}))[2]
        assert field(second_page, 's3:Contents/s3:Key') == ['branches/main/z/nested']
        api('GET', list_query(prefix='branches/main/', **{'continuation-token': token + 'x'}), 400)
        groups = api('GET', list_query(prefix='branches/main/', delimiter='/'))[2]
        assert field(groups, 's3:CommonPrefixes/s3:Prefix') == ['branches/main/z/']
        api('PUT', location, body=b'replaced', headers=(f'If-Match: {put["etag"]}',))
        assert api('GET', historical)[2] == payload
        assert api('GET', location)[2] == b'replaced'

        # A distinct daemon with a fresh cache sees the same committed directory.
        peer, _, _, _ = node(2)
        assert peer('GET', historical)[2] == payload
        assert peer('GET', '/objects/branches/main/z/nested')[2] == b''
        contested = '/objects/branches/main/contested'
        create = ('If-None-Match: *',)
        with ThreadPoolExecutor(2) as pool:
            writes = [pool.submit(node_api, 'PUT', contested, (200, 409, 412),
                                  str(index).encode(), True, create)
                      for index, node_api in enumerate((api, peer))]
            assert [job.result()[0] for job in writes].count(200) == 1
        assert api('GET', contested)[2] in (b'0', b'1')
        assert peer('GET', contested)[2] == api('GET', contested)[2]

        # Delete a regular PutObject entry and keep its historical bytes.
        regular_key = '/objects/branches/main/remove.bin'
        original = api('PUT', regular_key, body=b'regular object')[1]
        api('DELETE', regular_key, 412, headers=('If-Match: "other-etag"',))
        assert peer('GET', regular_key)[2] == b'regular object'
        removed = peer('DELETE', regular_key, 204, headers=(f'If-Match: {original["etag"]}',))[1]
        assert removed['x-polly-commit'] != original['x-polly-commit']
        api('HEAD', regular_key, 404)
        history = f'/objects/commits/{original["x-polly-commit"]}/remove.bin'
        api('DELETE', history, 405)
        assert api('GET', history)[2] == b'regular object'
        assert 'x-polly-commit' not in api('DELETE', regular_key, 204)[1]
        api('DELETE', regular_key, 404, headers=('If-Match: *',))


        presigned_key = '/objects/branches/main/presigned%20file'
        presigned_get = presign(api_port, 'GET', presigned_key)
        presigned_put = presign(api_port, 'PUT', presigned_key, headers={'if-none-match': '*'})
        api('PUT', presigned_put, 403, body=b'payload', signed=False)
        assert api('PUT', presigned_put, body=b'payload', signed=False,
                   headers=('If-None-Match: *',))[0] == 200
        assert api('GET', presigned_get, signed=False)[2] == b'payload'
        api('HEAD', presigned_get, 403, signed=False)
        api('HEAD', presign(api_port, 'HEAD', presigned_key), signed=False)
        api('GET', presigned_get.replace('presigned%20file', 'another'), 403, signed=False)
        api('GET', presign(api_port, 'GET', presigned_key, expires=1, age=120), 403, signed=False)
        api('GET', presigned_get + '&prefix=another', 403, signed=False)
        api('GET', presigned_get, 403)  # Mixing authentication mechanisms is rejected.

        api('PUT', '/objects/branches/main/batch-two', body=b'second deletion')
        latest = api('PUT', '/objects/branches/main/batch', body=b'batch')[1]
        result = delete_objects(api, [
            ('branches/main/presigned file', ''),
            ('branches/main/batch-two', ''),
            ('branches/main/batch', '"wrong"'),
            ('branches/main/absent', ''),
            (f'commits/{latest["x-polly-commit"]}/batch', ''),
        ])
        assert field(result, 's3:Deleted/s3:Key') == [
            'branches/main/presigned file', 'branches/main/batch-two', 'branches/main/absent']
        assert field(result, 's3:Error/s3:Code') == ['PreconditionFailed', 'NotImplemented']
        peer('HEAD', presigned_key, 404)
        peer('HEAD', '/objects/branches/main/batch-two', 404)
        if psql := shutil.which('psql'):
            uri = f'postgresql://admin:fixture-admin-password@127.0.0.1:{pg_port}/objects?sslmode=disable'
            result = run([psql, '-XqAt', '-d', uri, '-c',
                          "SELECT parent_cid FROM POLLY_LOG('main', 1)"], env)
            assert result.stdout.strip() == latest['x-polly-commit']
        assert peer('GET', '/objects/branches/main/batch')[2] == b'batch'
        body = delete_objects(peer, [('branches/main/batch', latest['etag'])], quiet=True)
        assert not list(ET.fromstring(body))
        api('HEAD', '/objects/branches/main/batch', 404)

        if not endpoint:
            run([polly, 'sql', str(repo), 'CREATE TABLE after_put (id BIGINT PRIMARY KEY); '
                 'INSERT INTO after_put VALUES (1)'], env)
            run([polly, 'create-branch', str(repo), 'feature/copy', 'main'], env)
            branch = '/objects/branches/feature%252Fcopy/a%20file.bin'
            assert peer('GET', branch)[2] == b'replaced'
            api('PUT', branch, body=b'copy')
            feature_list = api('GET', list_query(prefix='branches/feature%2Fcopy/'))[2]
            assert field(feature_list, 's3:Contents/s3:Key')[0] == 'branches/feature%2Fcopy/a file.bin'
            assert api('GET', location)[2] == b'replaced'
            if psql := shutil.which('psql'):
                uri = f'postgresql://admin:fixture-admin-password@127.0.0.1:{pg_port}/objects?sslmode=disable'
                run([psql, '-X', '-v', 'ON_ERROR_STOP=1', '-d', uri, '-c',
                     "ALTER BRANCH main SET WRITE_MODE = 'merge_only'"], env)
                api('PUT', location, 403, b'protected branch')
                api('DELETE', location, 403)
                result = delete_objects(api, [('branches/main/a file.bin', '')])
                assert field(result, 's3:Error/s3:Code') == ['AccessDenied']
                assert api('GET', location)[2] == b'replaced'
        stop()
        backend = 'MinIO' if endpoint else 'local'
        print(f'S3 object operations, presigned requests, bulk deletes and conditional writes passed ({backend}).')


if __name__ == '__main__':
    main()
