#!/usr/bin/env python3
"""Keep pure targets and archived experiments separate from the native BLE owner."""
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
errors = []
bluetooth_owner = ROOT / 'ios/WalnutLoopKitAdapter/Sources/WalnutBluetoothSession.swift'
for folder in [ROOT / 'Sources', ROOT / 'ios']:
    for path in folder.rglob('*.swift'):
        source = path.read_text()
        forbidden_tokens = ['HKHealthStore(', 'ApexPumpTreatmentTransport(', 'ApexPumpCommandBuilder.']
        if path != bluetooth_owner:
            forbidden_tokens += ['import CoreBluetooth', 'CBCentralManager(', 'CBPeripheral', '.writeValue(']
        for forbidden in forbidden_tokens:
            if forbidden in source:
                errors.append(f'{path.relative_to(ROOT)} contains {forbidden}')

manifest = json.loads((ROOT / 'sources.lock.json').read_text())
sources = manifest['sources']
ids = [s['id'] for s in sources]
if len(ids) != len(set(ids)):
    errors.append('Duplicate source IDs')
by_id = {s['id']: s for s in sources}
for source in sources:
    if not re.fullmatch(r'[0-9a-f]{40}', source['commit']):
        errors.append(f'Unpinned source: {source["id"]}')
    if not source['url'].startswith('https://github.com/'):
        errors.append(f'Unexpected source host: {source["id"]}')
    mirror = source.get('sameRevisionAs')
    if mirror and source['commit'] != by_id[mirror]['commit']:
        errors.append(f'Mirror mismatch: {source["id"]}')
    if any('..' in Path(p).parts for p in source['paths']):
        errors.append(f'Escaping sparse path: {source["id"]}')
package = (ROOT / 'Package.swift').read_text()
if '.package(url:' in package or '.sources/' in package:
    errors.append('Default Swift package must not link upstream repositories')
for archived_name in ['ApexLabSupport', 'ApexReplay', 'OperationJournal', 'legacy/']:
    if archived_name in package:
        errors.append(f'Archived component linked by the active package: {archived_name}')
for folder in [ROOT / 'Sources', ROOT / 'Tests', ROOT / 'ios/WalnutLoopKitAdapter']:
    for path in folder.rglob('*.swift'):
        if path.name.startswith(('ApexLab', 'OperationJournal')):
            errors.append(f'Archived file is still in an active target: {path.relative_to(ROOT)}')
if errors:
    print('\n'.join(errors), file=sys.stderr)
    sys.exit(1)
print('BLE is confined to WalnutBluetoothSession; active targets exclude archived Lab; source pins are isolated.')
