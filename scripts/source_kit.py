#!/usr/bin/env python3
"""Export the committed Walnut module and its complete build dependencies, never research snapshots."""
import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[1]
ALLOWED = ('Sources/', 'Tests/', 'ios/', 'Integration/', 'scripts/', 'Licenses/', 'licensing/', 'test-plan/', 'design/', 'docs/')
ROOT_FILES = {'Package.swift', 'Makefile', 'LICENSE', 'LICENSES.md', 'THIRD_PARTY_NOTICES.md', 'README.md', 'README.ru.md', 'sources.lock.json',
              'docs/distribution.md', 'docs/reuse-map.md', 'docs/compatibility.md'}


def generated(name):
    return (name.startswith('Integration/LoopKit/AdapterProject/WalnutLoopKitAdapter.xcodeproj/')
            or any(p in {'.git', '.DS_Store', '__pycache__', 'xcuserdata', '.build'} for p in Path(name).parts))


def input_files(root):
    # Inputs discovered by SwiftPM/Xcode/scripts, including added untracked files.
    for folder in ['Sources', 'Tests', 'ios', 'Integration', 'scripts', 'Licenses', 'licensing', '.sources']:
        for path in (root / folder).rglob('*'):
            name = str(path.relative_to(root))
            if path.is_file() and not generated(name):
                yield name


def git(path, *args):
    return subprocess.check_output(['git', '-c', 'core.hooksPath=/dev/null', '-C', str(path), *args])


def allowed(name):
    parts = Path(name).parts
    excluded = {'.git', '.github', '.githooks', '.claude', '.codex', 'node_modules', 'xcuserdata', 'AGENTS.md'}
    return (not any(x in excluded or x.startswith('.env') for x in parts)
            and Path(name).suffix.lower() not in {'.p12', '.p8', '.pem', '.key', '.mobileprovision', '.sqlite', '.db', '.pcap', '.pcapng', '.btsnoop', '.ipa', '.apk'})


def export(repository, revision, destination, module=False):
    data = git(repository, 'archive', '--format=tar', revision)
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        for member in archive:
            name = member.name
            if not allowed(name) or (module and name not in ROOT_FILES and not name.startswith(ALLOWED)):
                continue
            target = destination / name
            assert target.resolve().is_relative_to(destination.resolve()), name
            if member.isdir(): continue
            if not member.isfile():
                raise RuntimeError(f'Unreviewed non-regular source entry: {name}')
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.extractfile(member).read())
            target.chmod(member.mode & 0o755)


def verify(root):
    manifest = json.loads((root / 'source-manifest.json').read_text())
    extra = set(input_files(root)) - set(manifest['files'])
    assert not extra, f'Unrecorded build inputs: {sorted(extra)}'
    for name, expected in manifest['files'].items():
        path = root / name
        assert allowed(name) and path.resolve().is_relative_to(root.resolve()), name
        assert path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == expected, f'Source hash mismatch: {name}'
    print(f'Verified {len(manifest["files"])} source files for Walnut {manifest["walnutCommit"]}.')
    return manifest


def check_dependencies():
    pins = {x['id']: x for x in json.loads((ROOT / 'sources.lock.json').read_text())['sources']}
    if (ROOT / 'source-manifest.json').is_file():
        manifest = verify(ROOT)
        for name in ['loopkit', 'swiftcharts']:
            assert manifest['dependencies'][name]['commit'] == pins[name]['commit']
        return
    for name in ['loopkit', 'swiftcharts']:
        pin = pins[name]
        source = ROOT / '.sources' / pin.get('directory', name)
        assert Path(git(source, 'rev-parse', '--show-toplevel').decode().strip()).resolve() == source.resolve()
        assert git(source, 'rev-parse', 'HEAD').decode().strip() == pin['commit']
        assert not git(source, 'status', '--porcelain', '--untracked-files=no'), f'Modified dependency: {name}'
        untracked = git(source, 'ls-files', '--others').decode().splitlines()
        assert not [p for p in untracked if not generated(p)], f'Untracked dependency inputs: {name}'
    print('Standalone adapter: exact LoopKit and SwiftCharts sources verified; Trio app is not required.')


def create():
    assert not git(ROOT, 'diff', '--name-only', 'HEAD'), 'Commit tracked changes before creating a source kit'
    untracked = git(ROOT, 'ls-files', '--others', '--', 'Sources', 'Tests', 'ios', 'Integration', 'scripts', 'Licenses', 'licensing').decode().splitlines()
    assert not [p for p in untracked if not generated(p)], 'Commit new module source files before creating a source kit'
    revision = git(ROOT, 'rev-parse', 'HEAD').decode().strip()
    pins = {x['id']: x for x in json.loads((ROOT / 'sources.lock.json').read_text())['sources']}
    check_dependencies()
    output = ROOT / 'build/source-kits'
    output.mkdir(parents=True, exist_ok=True)
    destination = output / ('walnut-' + revision[:12])
    assert not destination.exists(), f'Refusing to replace {destination}'
    destination.mkdir()
    export(ROOT, revision, destination, module=True)
    dependencies = {}
    for name in ['loopkit', 'swiftcharts']:
        pin = pins[name]
        relative = '.sources/' + pin.get('directory', name)
        export(ROOT / relative, pin['commit'], destination / relative)
        dependencies[name] = dict(commit=pin['commit'], url=pin['url'], path=relative)
    manifest = dict(format=1, walnutCommit=revision, scope='Walnut module and standalone LoopKit adapter',
                    dependencies=dependencies, excluded='Research, archives, device data, signing, Git configuration, upstream governance and optional Trio dependency tree',
                    files={str(p.relative_to(destination)): hashlib.sha256(p.read_bytes()).hexdigest()
                           for p in sorted(destination.rglob('*')) if p.is_file()})
    (destination / 'source-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    verify(destination)
    archive_path = destination.with_suffix('.tar.gz')
    with archive_path.open('wb') as raw, gzip.GzipFile(fileobj=raw, mode='wb', mtime=0, filename='') as compressed:
        with tarfile.open(fileobj=compressed, mode='w') as archive:
            for path in sorted(destination.rglob('*')):
                if not path.is_file(): continue
                info = archive.gettarinfo(str(path), arcname=str(Path(destination.name) / path.relative_to(destination)))
                info.uid = info.gid = info.mtime = 0; info.uname = info.gname = ''
                with path.open('rb') as source: archive.addfile(info, source)
    digest = hashlib.sha256(archive_path.read_bytes()).hexdigest()
    archive_path.with_suffix('.gz.sha256').write_text(digest + '  ' + archive_path.name + '\n')
    print(archive_path)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['create', 'verify', 'dependencies'])
    parser.add_argument('path', type=Path, nargs='?', default=ROOT)
    args = parser.parse_args()
    if args.action == 'create': create()
    elif args.action == 'verify': verify(args.path.resolve())
    else: check_dependencies()
