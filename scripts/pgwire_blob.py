"""Round-trip SQL BLOB through PostgreSQL text and binary protocols."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from pgwire_compare import Libpq, port, server


def main(exe):
    lib = Path(subprocess.check_output(['pg_config', '--libdir'], text=True).strip())
    pq = Libpq(next(lib / name for name in ('libpq.dylib', 'libpq.so') if (lib / name).exists()))
    with tempfile.TemporaryDirectory(prefix='polly-blob-') as tmp:
        work = Path(tmp)
        pg_port = port()
        args = [exe.resolve(), '--trust-local', '--pg-port', str(pg_port),
                '--http-addr', f'127.0.0.1:{port()}']
        with server(args, work, work / 'pollyd.log',
                    dict(os.environ, POLLYTREE_META_DIR=str(work / 'meta'))) as daemon:
            with pq.connection(pg_port, 'postgres', daemon) as client:
                client.sql('CREATE DATABASE assets ENGINE pollytree')
            with pq.connection(pg_port, 'assets', daemon) as client:
                client.sql('CREATE TABLE files (id INTEGER PRIMARY KEY, payload BLOB)')
                assert client.prepare(b'put', 'INSERT INTO files VALUES (1, $1)', (17,)) == (17,)
                payload = bytes(range(256))
                client.execute(b'put', [(payload, 1)])
                client.prepare(b'get', 'SELECT payload FROM files WHERE id=1')
                assert client.execute(b'get', [], True) == (((17, 1, -1),), [(payload,)])
                assert client.sql('SELECT payload FROM files') == [(b'\\x' + payload.hex().encode(),)]
                assert client.prepare(b'update', 'UPDATE files SET payload=$1 WHERE id=1') == (17,)
                for value, expected in [(b'\\x00Fe', b'\x00\xfe'), (b'\\x', b''), (None, None)]:
                    client.execute(b'update', [(value, 0)])
                    assert client.execute(b'get', [], True)[1] == [(expected,)]
    print('BLOB bytea round-trip passed')


if __name__ == '__main__':
    main(Path(sys.argv[1] if len(sys.argv) > 1 else 'build/pollyd'))
