import hashlib
import json
import tempfile
import unittest
import zipfile
from pathlib import Path

from server.feed.build_manifest import publish_live


class LivePublisherTests(unittest.TestCase):
    def test_exact_plugins_and_patchers_mirror(self):
        with tempfile.TemporaryDirectory() as name:
            root = Path(name)
            bepinex = root / 'bepinex'
            plugins = bepinex / 'plugins'
            patchers = bepinex / 'patchers'
            plugins.mkdir(parents=True)
            patchers.mkdir()
            (plugins / 'ServersideQoL.dll').write_bytes(b'plugin')
            (plugins / 'texture#fall.png').write_bytes(b'asset')
            (patchers / 'ServersideQoL.Patchers.dll').write_bytes(b'patcher')
            feed = root / 'feed'
            manifest = publish_live(bepinex, feed)
            expected = {p.relative_to(bepinex).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
                        for directory in (plugins, patchers) for p in directory.rglob('*') if p.is_file()}
            self.assertEqual(manifest['schema'], 2)
            self.assertNotIn('release', manifest)
            self.assertEqual({entry['path']: entry['sha256'] for entry in manifest['files']}, expected)
            with zipfile.ZipFile(feed / manifest['bundle']['filename']) as bundle:
                self.assertEqual(set(bundle.namelist()), set(expected))
            (plugins / 'ServersideQoL.dll').unlink()
            updated = publish_live(bepinex, feed)
            self.assertNotIn('plugins/ServersideQoL.dll', {entry['path'] for entry in updated['files']})
            self.assertIn('plugins/ServersideQoL.dll', updated['managed_paths'])
            self.assertEqual(json.loads((feed / 'manifest.json').read_text())['schema'], 2)
