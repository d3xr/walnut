#!/usr/bin/env python3
"""Generate the standalone adapter using local, pinned LoopKit and SwiftCharts source only."""
from pathlib import Path
import hashlib
import json
import re
import shutil
import subprocess
import sys


def main():
    project_dir = Path(__file__).resolve().parent
    root = project_dir.parents[2]
    subprocess.run([sys.executable, str(root / 'scripts/source_kit.py'), 'dependencies'], check=True)
    adapter = project_dir / 'WalnutLoopKitAdapter.xcodeproj'
    adapter_receipt = root / '.work/adapter-project.json'
    if adapter_receipt.exists():
        for name, digest in json.loads(adapter_receipt.read_text()).items():
            path = adapter / name
            if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
                raise SystemExit(f'Generated adapter project edited: {path}; preserve and update project.yml.')
    elif adapter.exists():
        raise SystemExit(f'Refusing unreceipted adapter project: {adapter}')
    destination = root / '.work/AdapterLoopKit'
    receipt_path = root / '.work/adapter-loopkit.json'
    if receipt_path.exists():
        for name, digest in json.loads(receipt_path.read_text()).items():
            path = destination / name
            if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
                raise SystemExit(f'Generated adapter dependency edited: {path}; preserve and update the generator.')
    elif destination.exists():
        raise SystemExit(f'Refusing unreceipted directory: {destination}')
    source = root / '.sources/loopkit'
    shutil.copytree(source, destination, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('.git', '.github', 'AGENTS.md', '.env*', 'xcuserdata'))
    project = destination / 'LoopKit.xcodeproj/project.pbxproj'
    text = project.read_text()
    # This is the sole SwiftPM dependency in the pinned LoopKit project.
    pattern = r'isa = XCRemoteSwiftPackageReference;\s*repositoryURL = "https://github.com/ivanschuetz/SwiftCharts";\s*requirement = \{.*?\};'
    text, count = re.subn(pattern, 'isa = XCLocalSwiftPackageReference;\n\t\t\trelativePath = ../../.sources/swiftcharts;', text, flags=re.S)
    assert count == 1, 'Pinned LoopKit package anchor changed'
    text = text.replace('XCRemoteSwiftPackageReference', 'XCLocalSwiftPackageReference')
    for script in re.findall(r'shellScript = "(?:\\.|[^"\\])*";', text):
        if 'capture-build-details.sh' not in script and script != 'shellScript = "exit 0";':
            raise SystemExit('Unreviewed LoopKit build script')
    text = re.sub(r'shellScript = "(?:\\.|[^"\\])*";', 'shellScript = "exit 0";', text)
    project.write_text(text)
    lock = destination / 'LoopKit.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
    lock.unlink(missing_ok=True)  # Generated copy uses a local source package, not a remote branch.
    receipt_path.write_text(json.dumps({str(p.relative_to(destination)): hashlib.sha256(p.read_bytes()).hexdigest()
                                       for p in destination.rglob('*') if p.is_file()}, indent=2) + '\n')
    subprocess.run(['xcodegen', 'generate', '--no-env', '--spec', str(project_dir / 'project.yml'),
                    '--project', str(project_dir)], cwd=project_dir, check=True)
    adapter_receipt.write_text(json.dumps({str(p.relative_to(adapter)): hashlib.sha256(p.read_bytes()).hexdigest()
                                          for p in adapter.rglob('*') if p.is_file() and 'xcuserdata' not in p.parts}, indent=2) + '\n')
    print('Generated WalnutLoopKitAdapter with standalone pinned dependencies.')


if __name__ == '__main__': main()
