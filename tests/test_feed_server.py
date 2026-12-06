import importlib.util
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path


REPOSITORY = Path(__file__).resolve().parents[1]
SERVER_PATH = REPOSITORY / 'server' / 'feed' / 'feed_server.py'
SPEC = importlib.util.spec_from_file_location('valheim_feed_server', SERVER_PATH)
FEED_SERVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(FEED_SERVER)


class FeedServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        FEED_SERVER.ROOT = Path(cls.temporary.name).resolve()
        (FEED_SERVER.ROOT / 'manifest.json').write_text('{}', encoding='utf-8')
        (FEED_SERVER.ROOT / 'server.env').write_text('PRIVATE=fixture', encoding='utf-8')
        (FEED_SERVER.ROOT / ('plugins-' + 'a' * 64 + '.zip')).write_bytes(b'zip fixture')
        cls.server = FEED_SERVER.BoundedThreadingHTTPServer(('127.0.0.1', 0), FEED_SERVER.FeedHandler)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.base_url = f'http://127.0.0.1:{cls.server.server_port}'

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.temporary.cleanup()

    def test_health_and_manifest_are_readable(self):
        self.assertEqual(urllib.request.urlopen(self.base_url + '/health').read(), b'ok\n')
        self.assertEqual(urllib.request.urlopen(self.base_url + '/manifest.json').read(), b'{}')
        response = urllib.request.urlopen(self.base_url + '/plugins-' + 'a' * 64 + '.zip')
        self.assertEqual(response.read(), b'zip fixture')

    def test_hidden_and_missing_paths_are_rejected(self):
        for path in ('/.git/config', '/missing', '/server.env', '/subdir/plugins-1.zip', '/plugins-0.zip'):
            with self.assertRaises(urllib.error.HTTPError) as response:
                urllib.request.urlopen(self.base_url + path)
            self.assertEqual(response.exception.code, 404)

    def test_write_method_is_rejected(self):
        request = urllib.request.Request(self.base_url + '/manifest.json', method='POST')
        with self.assertRaises(urllib.error.HTTPError) as response:
            urllib.request.urlopen(request)
        self.assertEqual(response.exception.code, 405)


if __name__ == '__main__':
    unittest.main()
