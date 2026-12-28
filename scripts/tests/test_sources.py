import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'sources.py'
spec = importlib.util.spec_from_file_location('source_loader', SCRIPT)
loader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loader)


class SourceVerificationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.old_root, self.old_base = loader.ROOT, loader.BASE
        self.addCleanup(self.restore_paths)
        loader.ROOT = Path(self.temp.name)
        loader.BASE = loader.ROOT / '.sources'
        self.folder = loader.BASE / 'fixture'
        self.folder.mkdir(parents=True)
        loader.git(None, 'init', '--quiet', str(self.folder))
        loader.git(self.folder, 'config', 'remote.origin.url', 'https://github.com/example/fixture.git')
        (self.folder / 'LICENSE').write_text('Synthetic license fixture')
        (self.folder / 'Sources').mkdir()
        (self.folder / 'Sources/example.txt').write_text('Synthetic source fixture')
        loader.git(self.folder, 'add', 'LICENSE', 'Sources')
        loader.git(self.folder, '-c', 'user.name=Synthetic Fixture', '-c', 'user.email=fixture@example.org',
                   'commit', '--quiet', '-m', 'Synthetic fixture')
        self.source = dict(id='fixture', url='https://github.com/example/fixture.git',
                           commit=loader.git(self.folder, 'rev-parse', 'HEAD'), license='fixture',
                           licensePath='LICENSE', paths=['/LICENSE', '/Sources/'])
        loader.git(self.folder, 'sparse-checkout', 'init', '--no-cone')
        self.patterns(self.source['paths'])

    def restore_paths(self):
        loader.ROOT, loader.BASE = self.old_root, self.old_base

    def patterns(self, paths):
        loader.git(self.folder, 'sparse-checkout', 'set', '--no-cone', '--stdin', input='\n'.join(paths)+'\n')

    def test_matching_pin_and_materialized_source(self):
        self.assertEqual(loader.inspect(self.source)['commit'], self.source['commit'])

    def test_changed_manifest_does_not_verify_old_sparse_checkout(self):
        changed = dict(self.source, paths=['/definitely-missing-review-path'])
        with self.assertRaisesRegex(RuntimeError, 'sparse paths differ'):
            loader.inspect(changed)

    def test_configured_but_nonexistent_source_path_is_rejected(self):
        changed = dict(self.source, paths=['/LICENSE', '/missing/'])
        self.patterns(changed['paths'])
        with self.assertRaisesRegex(RuntimeError, 'absent from pinned tree'):
            loader.inspect(changed)

    def test_dirty_source_is_not_overwritten_or_accepted(self):
        (self.folder / 'Sources/example.txt').write_text('Local modification')
        with self.assertRaisesRegex(RuntimeError, 'has edits'):
            loader.fetch(self.source)
        self.assertEqual((self.folder / 'Sources/example.txt').read_text(), 'Local modification')

    def test_wrong_origin_is_rejected(self):
        loader.git(self.folder, 'config', 'remote.origin.url', 'https://github.com/example/other.git')
        with self.assertRaisesRegex(RuntimeError, 'origin differs'):
            loader.inspect(self.source)
