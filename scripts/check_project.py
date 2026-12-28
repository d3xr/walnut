#!/usr/bin/env python3
"""Validate the project handoff, not hardware compatibility or test execution."""
import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
REQUIRED = [
    'README.md', 'LICENSE', 'LICENSES.md', 'THIRD_PARTY_NOTICES.md',
    'docs/architecture.md', 'docs/contracts.md', 'docs/reuse-map.md', 'docs/roadmap.md',
    'docs/acceptance.md', 'docs/compatibility.md', 'docs/distribution.md',
    'Integration/LoopKit/AdapterProject/project.yml', 'test-plan/README.md',
    'test-plan/scenarios.json', 'test-plan/fixtures/README.md',
    'design/index.html', 'design/README.md', 'design/check.cjs',
    'design/package.json', 'design/package-lock.json', 'licensing/components.json',
    'ios/WalnutLoopKitAdapter/README.md', 'design/native/README.md'
]
errors = []
for name in REQUIRED:
    if not (ROOT / name).is_file():
        errors.append(f'Missing project file: {name}')

plan_path = ROOT / 'test-plan/scenarios.json'
if plan_path.exists():
    try:
        plan = json.loads(plan_path.read_text())
        assert plan['schemaVersion'] == 1
        scenarios = plan['scenarios']
        assert isinstance(scenarios, list) and scenarios
        ids = set()
        methods = set()
        levels = {'core', 'adapter', 'transport', 'history', 'host',
                  'capabilities', 'storage', 'ui', 'bench'}
        for row in scenarios:
            scenario_id = row['id']
            assert re.fullmatch(r'[A-Z][0-9]{2}', scenario_id)
            assert scenario_id not in ids, f'duplicate {scenario_id}'
            ids.add(scenario_id)
            assert row['level'] in levels, scenario_id
            assert row['state'] in {'implemented', 'planned'}, scenario_id
            assert all(isinstance(row[k], str) and row[k].strip()
                       for k in ('given', 'when', 'expect')), scenario_id
            assert isinstance(row['testRefs'], list), scenario_id
            assert bool(row['testRefs']) == (row['state'] == 'implemented'), scenario_id
            for ref in row['testRefs']:
                name, method = ref.split('#', 1)
                path = (ROOT / name).resolve()
                assert path.is_relative_to(ROOT), scenario_id
                assert not path.is_relative_to(ROOT / 'legacy'), f'Archived test in active plan: {ref}'
                source = path.read_text()
                assert re.search(r'\bfunc\s+' + re.escape(method) + r'\s*\(', source), ref
                methods.add(ref)
        print(f'{len(scenarios)} specified scenarios; '
              f'{sum(r["state"] == "implemented" for r in scenarios)} have existing test code; '
              f'{len(methods)} distinct Swift test methods referenced.')
    except (ValueError, KeyError, AssertionError, TypeError, OSError) as exc:
        errors.append(f'Invalid test plan: {exc}')

# Inspect authored documentation only, never donors, credentials, or device data.
paths = [ROOT / name for name in REQUIRED if name.endswith('.md')]
for path in set(paths):
    if not path.is_file():
        continue
    content = re.sub(r'```.*?```', '', path.read_text(), flags=re.S)
    for raw in re.findall(r'\]\(([^)]+)\)', content):
        target = raw.strip('<>')
        parsed = urlsplit(target)
        if parsed.scheme or not parsed.path or target.startswith('/'):
            continue
        destination = (path.parent / unquote(parsed.path)).resolve()
        if not destination.is_file() and not destination.is_dir():
            errors.append(f'Broken local link in {path.relative_to(ROOT)}: {target}')

if errors:
    print('\n'.join(errors), file=sys.stderr)
    sys.exit(1)
# Permit isolated Trio test fixtures only; no host application code belongs in Walnut.
trio_integration = ROOT / 'Integration/Trio'
if trio_integration.exists():
    allowed = {'Tests/WalnutTrioIntegrationTests.swift'}
    actual = {str(p.relative_to(trio_integration))
              for p in trio_integration.rglob('*') if p.is_file()}
    assert actual == allowed, f'Unexpected Trio host files: {actual - allowed}'
print('Project files, local links, and test references are consistent. '
      'No tests or hardware operations were run by this check.')
