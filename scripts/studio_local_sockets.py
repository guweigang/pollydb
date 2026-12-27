"""Preflight for pollydb-local, run in the project directory before startup."""
import os
from pathlib import Path
import socket
import stat


def recover(path):
    for parent in path.parents:
        if parent.is_symlink():
            raise RuntimeError(f'Unexpected symlink in socket directory: {parent}')
    try:
        before = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISSOCK(before.st_mode) or before.st_uid != os.getuid():
        raise RuntimeError(f'Refusing to replace {path}')
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(1)
        try:
            client.connect(str(path))
        except ConnectionRefusedError:
            if not os.path.samestat(before, path.lstat()):
                raise RuntimeError(f'Changed socket: {path}')
            path.unlink()
        else:
            raise RuntimeError(f'Listener in use: {path}')


if __name__ == '__main__':
    pid_file = Path('runtime.pid')
    if pid_file.is_file():
        pid = int(pid_file.read_text().strip())
        if pid <= 1:
            raise SystemExit('Invalid runtime PID')
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise SystemExit(f'Runtime PID {pid} still in use')
    for name in ('studio.sock', 'guest.sock', '.runtime/pollyhub-native/hub-db.sock',
                 '.runtime/pollyhub-native/overview.sock'):
        recover(Path(name))
