#!/usr/bin/env python3
"""Reproduce module legal resources and verify the adaptation map."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
RESOURCE = ROOT / 'Sources/WalnutProtocol/Resources/Legal'


def git(path, *args):
    return subprocess.check_output(['git', '-C', str(path), *args], text=True).strip()


def module(check=False):
    expected = {p.name: p for p in (ROOT / 'Licenses').iterdir() if p.is_file()}
    expected.update({p: ROOT / p for p in ['LICENSE', 'THIRD_PARTY_NOTICES.md', 'LICENSES.md']})
    if not check:
        RESOURCE.mkdir(parents=True, exist_ok=True)
        for name, source in expected.items():
            shutil.copyfile(source, RESOURCE / name)
    assert {p.name for p in RESOURCE.iterdir()} == set(expected), 'Unexpected or missing legal resource'
    for name, source in expected.items():
        assert (RESOURCE / name).read_bytes() == source.read_bytes(), f'Stale legal resource: {name}'
    components = json.loads((ROOT / 'licensing/components.json').read_text())
    adaptations = {x['path'] for x in components['adaptations']}
    actual = {str(p.relative_to(ROOT)) for base in ['Sources', 'ios'] for p in (ROOT / base).rglob('*.swift')
              if 'SPDX-License-Identifier: AGPL-3.0-only' in p.read_text()}
    assert actual == {x['path'] for x in components['adaptations'] if x['license'] == 'AGPL-3.0-only'}
    notices = (ROOT / 'THIRD_PARTY_NOTICES.md').read_text()
    for name in adaptations:
        assert (ROOT / name).is_file() and name in notices, f'Unlisted adaptation: {name}'
    assert 'protocol-research' not in (ROOT / 'Package.swift').read_text()
    print(f'Module: {len(expected)} exact legal texts, {len(adaptations)} mapped adaptations.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true')
    module(parser.parse_args().check)
