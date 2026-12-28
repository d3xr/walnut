import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('source_kit', Path(__file__).resolve().parents[1] / 'source_kit.py')
source_kit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(source_kit)


class SourceKitIntegrityTests(unittest.TestCase):
    def test_added_compiled_dependency_file_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / '.sources/swiftcharts/SwiftCharts/Chart.swift'
            source.parent.mkdir(parents=True)
            source.write_text('struct Chart {}\n')
            manifest = {'walnutCommit': 'fixture', 'files': {
                str(source.relative_to(root)): hashlib.sha256(source.read_bytes()).hexdigest()}}
            (root / 'source-manifest.json').write_text(json.dumps(manifest))
            source_kit.verify(root)
            (source.parent / 'Extra.swift').write_text('struct AddedCode {}\n')
            with self.assertRaisesRegex(AssertionError, 'Unrecorded build inputs'):
                source_kit.verify(root)

    def test_modified_recorded_source_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'Sources/Module/Module.swift'
            source.parent.mkdir(parents=True)
            source.write_text('old')
            (root / 'source-manifest.json').write_text(json.dumps({'walnutCommit': 'fixture', 'files': {
                str(source.relative_to(root)): hashlib.sha256(source.read_bytes()).hexdigest()}}))
            source.write_text('changed')
            with self.assertRaisesRegex(AssertionError, 'Source hash mismatch'):
                source_kit.verify(root)
