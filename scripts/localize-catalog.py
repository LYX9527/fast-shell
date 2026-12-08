#!/usr/bin/env python3
"""Export a feature's FastShell strings for translation, or import one translated file."""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re
import sys


CATALOG = Path(__file__).resolve().parents[1] / 'app/FastShell/Localizable.xcstrings'
# First match wins. Match source files, not the wording of a translated key.
AREAS = {
    'settings': r'TerminalSettings|WorkbenchPreferences',
    'sftp': r'SFTP|LocalSFTP|RemoteFilesSession|RemotePanels|Transfer|SSHTransferProgress|WorkspaceRemoteOperations',
    'ssh-terminal': r'Terminal|SSH|Forwarding|ServerFacts|ServerResources|RemoteResourceSampler|CoreBridge|WorkbenchTerminal|WorkbenchInspector|WorkspaceCoreSession|WorkspaceSSHAuthentication|WorkspaceSessionTypes',
    'drivers': r'DriverCenter|JDBCDrivers',
    'database': r'Database|JDBC|SQL',
    'vector': r'VectorDB|Elasticsearch|Milvus|PGSCRAM|PGVector|PGWire|Qdrant|Weaviate',
    'api': r'API|HTTP',
    'desktop': r'RDP',
    'services': r'Service|Redis|Kafka|MQTT|Docker',
    'connections': r'Connection|ProfileStore|OpenSSHConfigImport|NavicatConfigImport|PasswordVault|ServerIconPicker|SavedPasswordClipboard|WorkbenchConnectionEditors|WorkbenchConnectionRows|WorkbenchSidebar',
    'workspaces': r'SavedWorkspaces|WorkspaceLayout|WorkbenchTabs|WorkbenchSplit',
    'shared': r'.*',
}
FORMAT = re.compile(r'%%|%(?:(\d+)\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(@|(?:hh|h|ll|l|z|t|j)?[diuoxX]|[fFeEgGaAcsp])')
AREA_COMMENT = 'Feature areas: '


def format_arguments(value):
    next_arg = 1
    arguments = Counter()
    for match in FORMAT.finditer(value):
        if match[0] == '%%':
            continue
        position, kind = match.groups()
        if not position:
            position = next_arg
            next_arg += 1
        arguments[int(position), kind] += 1
    return arguments


def read_json(path):
    with open(path, encoding='utf-8') as stream:
        return json.load(stream)


def encode(data):
    return json.dumps(data, ensure_ascii=False, indent=2) + '\n'


def extracted_sources(build_dirs):
    sources = defaultdict(set)
    for folder in build_dirs:
        paths = list(folder.rglob('*.stringsdata'))
        if not paths:
            raise ValueError(f'No .stringsdata in {folder}; build FastShell in Xcode first.')
        for path in paths:
            data = read_json(path)
            source = Path(data.get('source') or path.stem).stem
            area = next(area for area, pattern in AREAS.items() if re.match(pattern, source))
            for entry in data.get('tables', {}).get('Localizable', []):
                sources[entry['key']].add(area)
    return sources


def display_value(entry, language):
    unit = entry.get('localizations', {}).get(language, {}).get('stringUnit', {})
    return unit.get('value', '')


def feature_areas(entry):
    for line in entry.get('comment', '').splitlines():
        if line.startswith(AREA_COMMENT):
            return set(line.removeprefix(AREA_COMMENT).split(', '))
    return set()


def index_areas(data, build_dirs):
    sources = extracted_sources(build_dirs)
    for key, entry in data['strings'].items():
        if entry.get('shouldTranslate') is False or key not in sources:
            continue
        areas = sources[key]
        if entry.get('extractionState') == 'manual':
            areas = areas | feature_areas(entry)
        comments = [line for line in entry.get('comment', '').splitlines() if not line.startswith(AREA_COMMENT)]
        comments.append(AREA_COMMENT + ', '.join(sorted(areas)))
        entry['comment'] = '\n'.join(comments)


def export(args, data):
    if args.build_dir:
        index_areas(data, args.build_dir)
    strings = {}
    for key, entry in sorted(data['strings'].items()):
        if not key or entry.get('shouldTranslate') is False or entry.get('extractionState') == 'stale':
            continue
        if args.area != 'all' and args.area not in feature_areas(entry):
            continue
        loc = entry.get('localizations', {}).get(args.language, {})
        if 'variations' in loc or 'substitutions' in loc:
            continue  # Preserve plural/substitution rules; edit those entries in Xcode.
        strings[key] = display_value(entry, args.language)
    if not strings:
        raise ValueError(f'No translatable entries found for {args.area}.')
    return {'sourceLanguage': data['sourceLanguage'], 'language': args.language,
            'area': args.area, 'strings': strings}


def import_translations(args, data):
    document = read_json(args.file)
    language = document['language']
    if not isinstance(language, str) or language == data['sourceLanguage'] or not re.fullmatch(r'[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*', language):
        raise ValueError('Use a valid target language tag different from the source language.')
    if document['sourceLanguage'] != data['sourceLanguage']:
        raise ValueError('The translation file and catalog have different source languages.')
    changes = 0
    for key, value in document['strings'].items():
        entry = data['strings'].get(key)
        if entry is None or entry.get('shouldTranslate') is False or entry.get('extractionState') == 'stale':
            raise ValueError(f'Unknown or non-translatable key: {key!r}')
        if not isinstance(value, str):
            raise ValueError(f'Translation must be a string: {key!r}')
        if not value.strip() or value == display_value(entry, language):
            continue
        if format_arguments(key) != format_arguments(value):
            raise ValueError(f'Format arguments differ for {key!r}.')
        localizations = entry.setdefault('localizations', {})
        localization = localizations.setdefault(language, {})
        if 'variations' in localization or 'substitutions' in localization:
            raise ValueError(f'Edit plural/substitution entry {key!r} in Xcode.')
        localization['stringUnit'] = {'state': 'translated', 'value': value}
        changes += 1
    if changes and args.apply:
        CATALOG.write_text(encode(data), encoding='utf-8')
    print(f'{changes} translation(s) {"updated" if args.apply else "validated (use --apply to update the catalog)"}.')


def check(args, data):
    strings = data['strings']
    discovered = extracted_sources(args.build_dir) if args.build_dir else {}
    required = {key for key, entry in strings.items() if entry.get('extractionState') != 'stale'} | set(discovered)
    issues = []
    checked = 0
    for key in sorted(required):
        if not key:  # Empty labels and placeholders don't contain copy to translate.
            continue
        entry = strings.get(key)
        if entry is None:
            issues.append(f'Missing catalog key: {key!r} ({", ".join(sorted(discovered[key]))})')
            continue
        if entry.get('shouldTranslate') is False:
            continue
        checked += 1
        for language in args.language or ['en']:
            unit = entry.get('localizations', {}).get(language, {}).get('stringUnit', {})
            value = unit.get('value')
            if unit.get('state') != 'translated' or not isinstance(value, str) or not value.strip():
                issues.append(f'{language}: missing or incomplete translation for {key!r}')
            elif format_arguments(key) != format_arguments(value):
                issues.append(f'{language}: format arguments differ for {key!r}')
    if issues:
        raise ValueError('\n'.join(issues))
    scope = 'catalog and Xcode extraction' if args.build_dir else 'catalog only (without Xcode extraction)'
    print(f'{checked} translated keys verified: {scope}.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='action', required=True)
    outgoing = commands.add_parser('export', help='Write a single editable translation file to stdout.')
    outgoing.add_argument('--area', choices=['all', *AREAS], default='all')
    outgoing.add_argument('--language', required=True, help='Target language tag, e.g. ja.')
    outgoing.add_argument('--build-dir', action='append', type=Path, default=[],
                          help='Folder of .stringsdata from an Xcode build; repeat for other targets.')
    incoming = commands.add_parser('import', help='Validate translations without writing unless --apply is supplied.')
    incoming.add_argument('file', type=Path)
    incoming.add_argument('--apply', action='store_true')
    index = commands.add_parser('index', help='Refresh feature annotations from an Xcode build.')
    index.add_argument('--build-dir', action='append', type=Path, required=True,
                       help='Folder of .stringsdata; repeat for other targets.')
    audit = commands.add_parser('check', help='Fail on missing or incomplete translations and format drift.')
    audit.add_argument('--build-dir', action='append', type=Path, default=[], help='Folder of app .stringsdata from Xcode.')
    audit.add_argument('--language', action='append', help='Required target language; repeat as needed (default en).')
    args = parser.parse_args()
    data = read_json(CATALOG)
    if args.action == 'check':
        check(args, data)
    elif args.action == 'import':
        import_translations(args, data)
    elif args.action == 'index':
        index_areas(data, args.build_dir)
        CATALOG.write_text(encode(data), encoding='utf-8')
    else:
        sys.stdout.write(encode(export(args, data)))


if __name__ == '__main__':
    try:
        main()
    except (KeyError, TypeError, OSError, ValueError) as error:
        sys.exit(str(error))
