#!/usr/bin/env python3
"""Fetch immutable public references. Never runs upstream code or submodule hooks."""
import argparse
import concurrent.futures
import hashlib
import fnmatch
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
BASE = ROOT / '.sources'
LOCK = ROOT / 'sources.lock.json'


def git(folder, *args, input=None):
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0', GIT_LFS_SKIP_SMUDGE='1')
    cmd = ['git', '-c', 'core.hooksPath=/dev/null', '-c', 'credential.interactive=false']
    if folder:
        cmd += ['-C', str(folder)]
    result = subprocess.run(cmd + list(args), input=input, text=True, capture_output=True, env=env)
    if result.returncode:
        raise RuntimeError(result.stderr.strip()[-2500:])
    return result.stdout.strip()


def directory(source):
    path = (BASE / source.get('directory', source['id'])).resolve()
    if not path.is_relative_to(BASE.resolve()):
        raise ValueError('Source path escapes .sources')
    return path


def inspect(source):
    folder = directory(source)
    head = git(folder, 'rev-parse', 'HEAD')
    if head != source['commit']:
        raise RuntimeError(f'{source["id"]}: expected {source["commit"]}, found {head}')
    if git(folder, 'status', '--porcelain', '--untracked-files=no'):
        raise RuntimeError(f'{source["id"]}: source checkout has edits')
    if git(folder, 'config', '--get', 'remote.origin.url') != source['url']:
        raise RuntimeError(f'{source["id"]}: origin differs from lock')
    patterns = git(folder, 'sparse-checkout', 'list').splitlines()
    if patterns != source['paths']:
        raise RuntimeError(f'{source["id"]}: sparse paths differ from lock; checkout left unchanged')
    # Match only the simple anchored patterns accepted by this manifest, including root /*.
    tracked = git(folder, 'ls-tree', '-r', '--name-only', '-z', 'HEAD').split('\0')
    tracked = [p for p in tracked if p]
    selected = set()
    for pattern in patterns:
        negative = pattern.startswith('!')
        item = pattern[1:] if negative else pattern
        item = item.lstrip('/')
        matches = {p for p in tracked if (p.startswith(item) if item.endswith('/') else fnmatch.fnmatchcase(p, item))}
        if not negative and not matches:
            raise RuntimeError(f'{source["id"]}: locked path absent from pinned tree: {pattern}')
        selected.difference_update(matches) if negative else selected.update(matches)
    for name in selected:
        target = folder / name
        if not target.exists() and not target.is_symlink():
            raise RuntimeError(f'{source["id"]}: selected path not materialized: {name}')
    license_path = source.get('licensePath')
    license_hash = None
    if license_path:
        target = folder / license_path
        if not target.is_file():
            raise RuntimeError(f'{source["id"]}: license file missing: {license_path}')
        license_hash = hashlib.sha256(target.read_bytes()).hexdigest()
    # Reading the tree also establishes that the pinned commit and its root are available.
    return dict(id=source['id'], commit=head, tree=git(folder, 'rev-parse', 'HEAD^{tree}'),
                license=source['license'], licenseSHA256=license_hash,
                directory=str(folder.relative_to(ROOT.resolve())), sparse=True)


def fetch(source):
    folder = directory(source)
    if (folder / '.git').exists():
        return inspect(source)
    if folder.exists() and any(folder.iterdir()):
        raise RuntimeError(f'Refusing to replace nonempty directory: {folder}')
    folder.mkdir(parents=True, exist_ok=True)
    git(None, 'init', '--quiet', str(folder))
    git(folder, 'config', 'core.hooksPath', '/dev/null')
    git(folder, 'config', 'remote.origin.url', source['url'])
    git(folder, 'config', 'remote.origin.promisor', 'true')
    git(folder, 'config', 'remote.origin.partialclonefilter', 'blob:none')
    # Fetch the immutable commit, not whatever the named branch happens to contain today.
    git(folder, 'fetch', '--quiet', '--no-tags', '--depth=1', '--filter=blob:none', 'origin', source['commit'])
    if git(folder, 'rev-parse', 'FETCH_HEAD') != source['commit']:
        raise RuntimeError('Fetch did not resolve to locked commit')
    git(folder, 'sparse-checkout', 'init', '--no-cone')
    git(folder, 'sparse-checkout', 'set', '--no-cone', '--stdin', input='\n'.join(source['paths']) + '\n')
    git(folder, 'checkout', '--quiet', '--detach', source['commit'])
    return inspect(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['fetch', 'verify'])
    parser.add_argument('--only', nargs='*', help='Source IDs; default: every source')
    args = parser.parse_args()
    sources = json.loads(LOCK.read_text())['sources']
    if args.only:
        wanted = set(args.only)
        unknown = wanted - {s['id'] for s in sources}
        if unknown:
            parser.error(f'Unknown sources: {sorted(unknown)}')
        sources = [s for s in sources if s['id'] in wanted]
    BASE.mkdir(exist_ok=True)
    reports, errors = [], []
    operation = fetch if args.action == 'fetch' else inspect
    # Parent repository must be checked out before its pinned LoopKit submodule clone.
    for dependent in (False, True):
        group = [s for s in sources if bool(s.get('parent')) == dependent]
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            futures = {pool.submit(operation, source): source for source in group}
            for future in concurrent.futures.as_completed(futures):
                source = futures[future]
                try:
                    report = future.result()
                    reports.append(report)
                    print(f'{source["id"]}: {report["commit"][:12]}', flush=True)
                except Exception as error:
                    errors.append(f'{source["id"]}: {error}')
    output = ROOT / '.work'
    output.mkdir(exist_ok=True)
    (output / 'sources-report.json').write_text(json.dumps(dict(sources=reports, errors=errors), indent=2) + '\n')
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print(f'{len(reports)} locked source checkouts verified.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
