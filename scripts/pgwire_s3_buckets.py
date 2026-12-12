"""Exercise the S3-managed PollyTree bucket lifecycle via real SigV4 requests."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from uuid import uuid4
import xml.etree.ElementTree as ET

from pgwire_s3_api import ACCESS, SECRET, NS, client, daemon_logs, field
from pgwire_s3_seed import open_session, port_number, run, start_node


def main():
    endpoint = os.getenv('POLLY_SMOKE_S3_ENDPOINT')
    bucket = '/bucket-fixture'
    object_path = bucket + '/branches/main/key'
    pollyd = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    with (tempfile.TemporaryDirectory(prefix='polly-buckets-') as tmp,
          daemon_logs(Path(tmp)), ExitStack() as stack):
        root = Path(tmp)
        meta = root / 'meta'
        env = dict(os.environ, POLLYTREE_META_DIR=str(meta), POLLY_S3_API_SECRET=SECRET)
        subprocess.run([pollyd, 'auth-bootstrap', 'admin'], input=b'fixture-bucket-password\n',
                       env=env, check=True, capture_output=True)
        api_port, pg_port, http_port = (port_number() for _ in range(3))
        (root / 'admin.key').write_text(SECRET)
        (root / 'ordinary.key').write_text('ordinary-test-secret')
        (root / 'credentials.toml').write_text(
            f'[[credentials]]\naccess_key_id="{ACCESS}"\nuser="admin"\nsecret_file="admin.key"\n'
            '[[credentials]]\naccess_key_id="ordinary-access"\nuser="ordinary"\nsecret_file="ordinary.key"\n')
        config = root / 'endpoint.toml'
        config.write_text(f'pg_port={pg_port}\nhttp_addr="127.0.0.1:{http_port}"\n'
                          f'[s3_api]\naddr="127.0.0.1:{api_port}"\ncredentials_file="credentials.toml"\n'
                          'databases="*"\n')
        if endpoint:
            backend = os.environ['POLLY_SMOKE_S3_BUCKET']
            with config.open('a') as file:
                file.write(f'[s3]\nuri="s3://{backend}/bucket-test-{uuid4().hex}"\n'
                           f'endpoint="{endpoint}"\nregion="us-east-1"\n'
                           f'cache_dir="{root / "cache"}"\ndatabases=["bucket-fixture","sql-guard"]\n')

        _, stop = start_node(stack, pollyd, config, env, api_port, root / 'node-first.log')
        api = client(api_port, timeout=30)
        api('HEAD', bucket, 404)
        api('PUT', '/InvalidName', 400, body=b'')
        wrong_region = (b'<CreateBucketConfiguration><LocationConstraint>eu-west-1'
                        b'</LocationConstraint></CreateBucketConfiguration>')
        api('PUT', bucket, 400, body=wrong_region)
        with ThreadPoolExecutor(2) as pool:
            calls = [pool.submit(api, 'PUT', bucket, (200, 409), b'') for _ in range(2)]
        results = [call.result() for call in calls]
        assert sorted(item[0] for item in results) == [200, 409]
        created = next(item[1] for item in results if item[0] == 200)
        assert created['location'] == bucket
        conflict = next(item[2] for item in results if item[0] == 409)
        assert ET.fromstring(conflict).findtext('Code') == 'BucketAlreadyOwnedByYou'
        assert api('HEAD', bucket)[1]['x-amz-bucket-region'] == 'us-east-1'
        region = ET.fromstring(api('GET', bucket + '?location')[2])
        assert region.tag == f'{{{NS["s3"]}}}LocationConstraint' and not region.text
        assert field(api('GET', '/')[2], 's3:Buckets/s3:Bucket/s3:Name') == ['bucket-fixture']

        original = api('PUT', object_path, body=b'historical object')[1]['x-polly-commit']
        assert ET.fromstring(api('DELETE', bucket, 409)[2]).findtext('Code') == 'BucketNotEmpty'
        api('DELETE', object_path, 204)
        upload, = field(api('POST', object_path + '?uploads', body=b'')[2], 's3:UploadId')
        api('DELETE', bucket, 409)
        api('DELETE', object_path + '?uploadId=' + upload, 204)
        assert api('GET', bucket + f'/commits/{original}/key')[2] == b'historical object'

        prefix = f'postgresql://admin:fixture-bucket-password@127.0.0.1:{pg_port}'
        if psql := shutil.which('psql'):
            create_user = subprocess.run(
                [psql, '-X', '-v', 'ON_ERROR_STOP=1', '-d', prefix + '/postgres?sslmode=disable'],
                input="CREATE USER ordinary WITH PASSWORD $1\n\\bind ordinary-db-password \\g\n",
                env=env, text=True, capture_output=True, timeout=20)
            assert create_user.returncode == 0, create_user.stderr
            ordinary = client(api_port, access='ordinary-access', secret='ordinary-test-secret')
            assert field(ordinary('GET', '/')[2], 's3:Buckets/s3:Bucket/s3:Name') == []
            ordinary('PUT', '/member-bucket', 403, body=b'')
            ordinary('DELETE', bucket, 403)
            api('PUT', '/sql-guard', body=b'')
            uri = prefix + '/sql-guard?sslmode=disable'
            run([psql, '-X', '-v', 'ON_ERROR_STOP=1', '-d', uri, '-c',
                 'CREATE TABLE tracked (id INTEGER PRIMARY KEY)'], env)
            api('DELETE', '/sql-guard', 409)

        stop()
        start_node(stack, pollyd, config, env, api_port, root / 'node-restarted.log')
        api('HEAD', bucket)
        existing_sql = (open_session(stack, [psql, '-XqAt', '-d',
                        prefix + '/bucket-fixture?sslmode=disable']) if psql else None)
        if existing_sql:
            assert 'ERROR:' not in existing_sql('SELECT 1;')
        api('DELETE', bucket, 204)
        if existing_sql:
            assert 'bucket is archived' in existing_sql('CREATE TABLE stale (id INTEGER);')
        api('HEAD', bucket, 404)
        api('DELETE', bucket, 404)
        assert 'bucket-fixture' not in field(api('GET', '/')[2], 's3:Buckets/s3:Bucket/s3:Name')
        if not endpoint:
            assert len(list((meta / 'managed-buckets').glob('*/bucket-fixture/.pollydb/repo.meta'))) == 1
        api('PUT', bucket, body=b'')
        api('HEAD', bucket)
        api('GET', bucket + f'/commits/{original}/key', 404)
        backend = 'MinIO' if endpoint else 'local'
        print(f'Bucket lifecycle passed ({backend}): concurrent create, location, non-empty '
              'and multipart protection, restart, archive, and name reuse.', flush=True)


if __name__ == '__main__':
    main()
