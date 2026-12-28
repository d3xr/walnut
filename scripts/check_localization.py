#!/usr/bin/env python3
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE_ROOTS = (
    ROOT / 'Sources/WalnutProtocol',
    ROOT / 'Sources/WalnutState',
    ROOT / 'ios/WalnutLoopKitAdapter/Sources',
)
RESOURCE_ROOT = ROOT / 'Sources/WalnutProtocol/Resources'


def swift_string(source, start):
    if start >= len(source) or source[start] != '"':
        return None, start
    key = []
    index = start + 1
    while index < len(source):
        char = source[index]
        if char == '"':
            return ''.join(key), index + 1
        if char != '\\':
            key.append(char)
            index += 1
            continue
        index += 1
        if index >= len(source):
            break
        escaped = source[index]
        if escaped == '(':
            key.append('%@')
            depth = 1
            index += 1
            while index < len(source) and depth:
                if source[index] == '"':
                    _, index = swift_string(source, index)
                    continue
                if source[index] == '\\':
                    index += 2
                    continue
                if source[index] == '(':
                    depth += 1
                elif source[index] == ')':
                    depth -= 1
                index += 1
            continue
        key.append({'n': '\n', 'r': '\r', 't': '\t', '0': '\0'}.get(escaped, escaped))
        index += 1
    return None, index


def source_keys(path):
    source = path.read_text()
    keys = []
    offset = 0
    marker = 'WalnutLocalized('
    while True:
        found = source.find(marker, offset)
        if found < 0:
            return keys
        index = found + len(marker)
        while index < len(source) and source[index].isspace():
            index += 1
        key, end = swift_string(source, index)
        offset = max(end, found + len(marker))
        if key is not None:
            keys.append((key, path, source.count('\n', 0, found) + 1))


def resource_values(path):
    values = {}
    for match in re.finditer(r'"(?:\\.|[^"\\])*"\s*=\s*"(?:\\.|[^"\\])*"\s*;', path.read_text()):
        key, value = (json.loads(part) for part in match.group(0).rsplit(';', 1)[0].split('=', 1))
        values[key] = value
    return values


def placeholders(text):
    return re.findall(r'%(?:\d+\$)?[@dDuUxXfFsScCaA]', text)


def check(root=ROOT):
    en = resource_values(root / 'Sources/WalnutProtocol/Resources/en.lproj/Localizable.strings')
    ru = resource_values(root / 'Sources/WalnutProtocol/Resources/ru.lproj/Localizable.strings')
    errors = []
    for key in sorted(set(en) ^ set(ru)):
        errors.append(f'resource key missing in one locale: {key!r}')
    for key in sorted(set(en) & set(ru)):
        if not en[key] or not ru[key]:
            errors.append(f'empty translation: {key!r}')
        if placeholders(en[key]) != placeholders(ru[key]):
            errors.append(f'placeholder mismatch: {key!r}')
        if re.search(r'[А-Яа-яЁё]', en[key]):
            errors.append(f'Russian text in English locale: {key!r}')
    used = []
    for source_root in SOURCE_ROOTS:
        for path in source_root.rglob('*.swift'):
            if 'reviews/' in str(path):
                continue
            used.extend(source_keys(path))
    for key, path, line in used:
        if key not in en or key not in ru:
            errors.append(f'missing localized key at {path.relative_to(root)}:{line}: {key!r}')
    if errors:
        raise ValueError('\n'.join(errors))
    return len(en), len(used)


def main():
    try:
        resources, used = check()
    except ValueError as error:
        sys.exit(str(error))
    print(f'Localization verified: {resources} EN/RU resource keys, {used} Swift references.')


if __name__ == '__main__':
    main()
