"""Exercise dual-node multipart recovery on a shared local or MinIO repository."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
from urllib.parse import urlencode
from uuid import uuid4
import xml.etree.ElementTree as ET

from pgwire_s3_api import ACCESS, NS, SECRET, client, daemon_logs, field
from pgwire_s3_seed import port_number, run, start_node, traced_s3_proxy


PASSWORD = 'multipart-fixture-admin'
OBJECT = '/objects/branches/main/archive.bin'


def multipart_path(**params):
    return OBJECT + '?' + urlencode(params)


def completion_body(*etags):
    document = ET.Element('CompleteMultipartUpload', xmlns=NS['s3'])
    for index, etag in enumerate(etags, 1):
        part = ET.SubElement(document, 'Part')
        ET.SubElement(part, 'PartNumber').text = str(index)
        ET.SubElement(part, 'ETag').text = etag
    return ET.tostring(document)


def main():
    endpoint = os.getenv('POLLY_SMOKE_S3_ENDPOINT')
    polly = str(Path(os.getenv('POLLY_SMOKE_POLLY', 'build/polly')).resolve())
    pollyd = str(Path(os.getenv('POLLY_SMOKE_POLLYD', 'build/pollyd')).resolve())
    psql = shutil.which('psql')
    assert psql, 'psql is required to verify PollyTree branch history'

    with (tempfile.TemporaryDirectory(prefix='polly-multipart-') as tmp,
          daemon_logs(Path(tmp)), ExitStack() as stack):
        root = Path(tmp)
        head_writes = []
        lost = []

        def start_proxy(origin, **kwargs):
            server = traced_s3_proxy(origin, capture_reads=False, **kwargs)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            stack.callback(server.server_close)
            stack.callback(server.shutdown)
            return server.server_port

        def record_head(method, key, _request, status, _data):
            if method == 'PUT' and key.endswith('/HEAD'):
                head_writes.append(status)

        repository = root / 'seed'
        env = dict(os.environ, POLLYTREE_META_DIR=str(root / 'import-meta'),
                   POLLY_S3_API_SECRET=SECRET)
        run([polly, 'init', str(repository)], env)
        run([polly, 'sql', str(repository), 'CREATE TABLE seed (id BIGINT PRIMARY KEY); '
             'INSERT INTO seed VALUES (1)'], env)
        if endpoint:
            trace_port = start_proxy(endpoint, observe=record_head)
            bucket = os.environ['POLLY_SMOKE_S3_BUCKET']
            s3 = (f'[s3]\nuri="s3://{bucket}/multipart-{uuid4().hex}"\n'
                  f'endpoint="http://127.0.0.1:{trace_port}"\nregion="us-east-1"\n')
            config = root / 'import.toml'
            config.write_text(s3)
            run([pollyd, 's3-import', '--config', str(config), '--database', 'objects',
                 '--from', str(repository)], env)
            mounts = s3 + 'databases=["objects"]\n'
        else:
            mounts = ''

        def node(label):
            api_port = port_number()
            pg_port = port_number()
            path = root / f'{label}.toml'
            args = dict(env, POLLYTREE_META_DIR=str(root / f'{label}-meta'))
            subprocess.run([pollyd, 'auth-bootstrap', 'admin'], input=f'{PASSWORD}\n',
                           env=args, check=True, capture_output=True, text=True)
            path.write_text(f'pg_port={pg_port}\nhttp_addr="127.0.0.1:{port_number()}"\n'
                            + mounts
                            + (f'cache_dir="{root / f"{label}-cache"}"\n' if endpoint else '')
                            + f'[s3_api]\naddr="127.0.0.1:{api_port}"\naccess_key_id="{ACCESS}"\n'
                            'user="admin"\ndatabases=["objects"]\n')

            def start():
                _, stop = start_node(stack, pollyd, path, args, api_port, root / f'node-{label}.log',
                                     [] if endpoint else ['--db', f'objects=pollytree:{repository}'])
                return stop

            def sql(query):
                uri = (f'postgresql://admin:{PASSWORD}@127.0.0.1:{pg_port}'
                       '/objects?sslmode=disable')
                return run([psql, '-XqAt', '-v', 'ON_ERROR_STOP=1', '-d', uri, '-c', query],
                           env).stdout.strip()

            return api_port, start, sql

        port_a, start_a, sql_a = node('a')
        port_b, start_b, sql_b = node('b')
        stop_a = start_a()
        start_b()
        a, b = client(port_a, timeout=60), client(port_b, timeout=60)
        head_query = "SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = 'main'"
        head0 = sql_a(head_query)
        assert head0 and head0 == sql_b(head_query)

        size = 32 * 1024 * 1024
        first = (b'one\x00' * (size // 4))
        second = (b'two\xff' * (size // 4))
        third = b'end!' * (1024 * 1024 // 4)
        whole = hashlib.sha256()
        for part in (first, second, third):
            whole.update(part)

        upload_id, = field(a('POST', OBJECT + '?uploads', body=b'')[2], 's3:UploadId')
        other_id, = field(a('POST', OBJECT + '?uploads', body=b'')[2], 's3:UploadId')
        listing = '/objects?uploads&prefix=branches%2Fmain%2F'
        first_page = b('GET', listing + '&max-uploads=1')[2]
        first_id, = field(first_page, 's3:Upload/s3:UploadId')
        assert field(first_page, 's3:NextUploadIdMarker') == [first_id]
        marker, = field(first_page, 's3:NextKeyMarker')
        next_page = b('GET', listing + '&' + urlencode({
            'key-marker': marker, 'upload-id-marker': first_id,
        }))[2]
        assert set([first_id] + field(next_page, 's3:Upload/s3:UploadId')) == {upload_id, other_id}
        b('DELETE', multipart_path(uploadId=other_id), 204)
        assert field(b('GET', listing)[2], 's3:Upload/s3:UploadId') == [upload_id]
        grouped = b('GET', '/objects?uploads&prefix=branches%2F&delimiter=%2F')[2]
        assert field(grouped, 's3:CommonPrefixes/s3:Prefix') == ['branches/main/']
        _, put1, _ = a('PUT', multipart_path(partNumber=1, uploadId=upload_id), body=first)
        _, put2, _ = a('PUT', multipart_path(partNumber=2, uploadId=upload_id), body=second)
        stop_a()
        resume = multipart_path(uploadId=upload_id)
        listed = b('GET', resume)[2]
        assert field(listed, 's3:Part/s3:PartNumber') == ['1', '2']
        assert field(listed, 's3:Part/s3:ETag') == [put1['etag'], put2['etag']]
        page = b('GET', resume + '&max-parts=1')[2]
        assert field(page, 's3:NextPartNumberMarker') == ['1']
        assert field(b('GET', resume + '&part-number-marker=1')[2],
                     's3:Part/s3:PartNumber') == ['2']
        _, put3, _ = b('PUT', multipart_path(partNumber=3, uploadId=upload_id), body=third)
        b('HEAD', OBJECT, 404)
        assert sql_b(head_query) == head0
        stop_a = start_a()
        assert field(a('GET', resume)[2], 's3:Part/s3:PartNumber') == ['1', '2', '3']

        complete_xml = completion_body(put1['etag'], put2['etag'], put3['etag'])

        def drop_complete(method, path, response, body):
            if method != 'POST' or path != resume:
                return False
            assert not lost, 'client sent Complete more than once to the fault proxy'
            assert response.status == 200
            assert ET.fromstring(body).tag == f'{{{NS["s3"]}}}CompleteMultipartUploadResult'
            lost.append((response.getheader('x-polly-commit'), field(body, 's3:ETag')[0]))
            return True

        fault = start_proxy(f'http://127.0.0.1:{port_a}', drop_response=drop_complete)
        try:
            client(fault, timeout=60)('POST', resume, body=complete_xml)
        except subprocess.CalledProcessError as exc:
            assert exc.returncode == 52, exc.stderr
        else:
            raise AssertionError('proxy returned the Complete response to the client')

        head1, etag = lost[0]
        assert head1 and head1 != head0
        assert sql_b(head_query) == head1
        b('GET', resume, 404)
        assert field(b('GET', listing)[2], 's3:Upload/s3:UploadId') == []
        stop_a()
        before = list(head_writes)
        _, replay, body = b('POST', resume, body=complete_xml)
        assert replay['x-polly-commit'] == head1 and field(body, 's3:ETag') == [etag]
        assert head_writes == before, 'retry wrote MinIO repository HEAD'
        assert sql_b(head_query) == head1
        assert sql_b("SELECT commit_cid, parent_cid FROM POLLY_LOG('main', 2)").splitlines()[0] == (
            f'{head1}|{head0}')
        assert hashlib.sha256(b('GET', OBJECT)[2]).digest() == whole.digest()
        assert b('GET', OBJECT, 206, headers=(f'Range: bytes={size-7}-{size+8}',))[2] == (
            first[-7:] + second[:9])
        history = f'/objects/commits/{head1}/archive.bin'
        assert b('HEAD', history)[1]['x-polly-commit'] == head1

        # A second upload can be aborted from the other node.
        start_a()
        cancelled, = field(a('POST', OBJECT + '?uploads', body=b'')[2], 's3:UploadId')
        b('DELETE', multipart_path(uploadId=cancelled), 204)
        a('GET', multipart_path(uploadId=cancelled), 404)
        assert sql_b(head_query) == head1

        # A failed conditional Complete must persist its result without a branch commit.
        failed_id, = field(a('POST', OBJECT + '?uploads', body=b'')[2], 's3:UploadId')
        _, failed_part, _ = b('PUT', multipart_path(partNumber=1, uploadId=failed_id), body=b'stale')
        failed_xml = completion_body(failed_part['etag'])
        failed_path = multipart_path(uploadId=failed_id)
        condition = ('If-Match: "stale"',)
        a('POST', failed_path, 412, body=failed_xml, headers=condition)
        before_failure_replay = list(head_writes)
        b('POST', failed_path, 412, body=failed_xml, headers=condition)
        assert sql_b(head_query) == head1 and head_writes == before_failure_replay

        # Delete the three-part object from A and observe the deletion on B.
        removed = a('DELETE', OBJECT, 204, headers=(f'If-Match: {etag}',))[1]['x-polly-commit']
        assert removed != head1 and sql_b(head_query) == removed
        assert sql_b("SELECT parent_cid FROM POLLY_LOG('main', 1)") == head1
        b('GET', OBJECT, 404)
        b('HEAD', OBJECT, 404)
        assert not field(b('GET', '/objects?list-type=2&prefix=branches%2Fmain%2F')[2],
                         's3:Contents/s3:Key')
        assert b('GET', history, 206, headers=(f'Range: bytes={size-7}-{size+8}',))[2] == (
            first[-7:] + second[:9])
        writes_after_delete = list(head_writes)
        assert 'x-polly-commit' not in b('DELETE', OBJECT, 204)[1]
        assert sql_b(head_query) == removed and head_writes == writes_after_delete
        assert b('POST', resume, body=complete_xml)[1]['x-polly-commit'] == head1
        assert sql_b(head_query) == removed
        b('HEAD', OBJECT, 404)


        # A new upload can recreate the deleted key, still with one Complete commit.
        race_id, = field(a('POST', OBJECT + '?uploads', body=b'')[2], 's3:UploadId')
        _, part, _ = b('PUT', multipart_path(partNumber=1, uploadId=race_id), body=b'next')
        race_xml = completion_body(part['etag'])
        with ThreadPoolExecutor(2) as workers:
            calls = [workers.submit(api, 'POST', multipart_path(uploadId=race_id), body=race_xml)
                     for api in (a, b)]
            race_commits = [call.result()[1]['x-polly-commit'] for call in calls]
        assert len(set(race_commits)) == 1 and sql_b(head_query) == race_commits[0]
        assert sql_b("SELECT parent_cid FROM POLLY_LOG('main', 1)") == removed
        assert b('POST', resume, body=complete_xml)[1]['x-polly-commit'] == head1
        backend = 'MinIO' if endpoint else 'shared local repository'
        print(f'Multipart listed and resumed on B ({backend}), lost Complete response replayed one commit, '
              'concurrent Complete published once, and DeleteObject preserved multipart history.', flush=True)


if __name__ == '__main__':
    main()
