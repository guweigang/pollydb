import socket
import tempfile
import unittest
from pathlib import Path
from studio_local_sockets import recover


class SocketRecovery(unittest.TestCase):
    def test_only_stale_listener_is_removed(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            path = Path(folder).resolve() / 'studio.sock'
            recover(path)
            with socket.socket(socket.AF_UNIX) as server:
                server.bind(str(path))
                server.listen(2)
                with self.assertRaisesRegex(RuntimeError, 'in use'):
                    recover(path)
                self.assertTrue(path.is_socket())
            recover(path)
            self.assertFalse(path.exists())

    def test_preserve_files_and_symlinks(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder).resolve() / 'studio.sock'
            path.write_text('preserve')
            with self.assertRaises(RuntimeError):
                recover(path)
            self.assertEqual(path.read_text(), 'preserve')
            link = path.with_suffix('.link')
            link.symlink_to('missing')
            with self.assertRaises(RuntimeError):
                recover(link)
            self.assertTrue(link.is_symlink())
