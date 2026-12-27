import contextlib
import io
import itertools
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import pollyhub


class Acceptance(unittest.TestCase):
    def test_error_counts_logout_and_redaction(self):
        counter = itertools.count(1)
        body = json.dumps({'rows': [['private-row', 1, 2, 3]]*4})

        def fake(origin, path, payload, cookie='', context=None):
            if path.startswith('/admin/api/login'):
                return 200, 1, None, 'private-cookie', b''
            self.assertEqual(cookie, 'private-cookie')
            if path == '/admin/api/logout':
                return 204, 1, None, '', b''
            index = next(counter)
            if index == 8:
                return 502, 1, None, '', b''
            if index == 9:
                return 200, 1, None, '', body.replace('private-row', 'changed')
            return 200, 5, 2, '', body

        with tempfile.TemporaryDirectory() as tmp:
            report = Path(tmp)/'out.json'
            log = io.StringIO()
            with patch.dict(os.environ, POLLYHUB_USER='test', POLLYHUB_PASSWORD='private-pass',
                            GITHUB_STEP_SUMMARY=str(Path(tmp)/'summary.md')), patch.object(pollyhub, 'request', fake), \
                    patch('sys.argv', ['probe', '--out', str(report), '--rounds', '1']), \
                    contextlib.redirect_stdout(log), self.assertRaisesRegex(SystemExit, 'acceptance failed'):
                pollyhub.main()
            self.assertNotIn('private-', report.read_text()+log.getvalue())
            self.assertIn('|3|3|2|1|0|0|', (Path(tmp)/'summary.md').read_text())
            result = json.loads(report.read_text())
            self.assertEqual(result['logout'], 204)
            self.assertEqual(result['results']['3']['http_502'], 1)
            self.assertEqual(result['results']['3']['status']['wrong_result'], 1)
            self.assertEqual(result['results']['6']['sql_samples'], 6)
