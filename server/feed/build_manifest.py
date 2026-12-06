#!/usr/bin/env python3
"""Build and atomically publish the current live Valheim plugin bundle."""

import argparse
import hashlib
import json
import os
import re
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

MAX_FILES = 4000
MAX_MANAGED_PATHS = 8000
MAX_BUNDLE_BYTES = 512 * 1024 * 1024
MAX_EXPANDED_BYTES = 1024 * 1024 * 1024


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def safe_relative(value: str) -> str:
    path = PurePosixPath(value)
    if path.is_absolute() or not path.parts or any(part in ('', '.', '..') for part in path.parts):
        raise ValueError(f'Unsafe plugin path: {value!r}')
    if '\\' in value or ':' in value or '\x00' in value or not re.fullmatch(r'[-A-Za-z0-9._/@# ]+', value):
        raise ValueError(f'Unsafe plugin path: {value!r}')
    return path.as_posix()


def collect_files(bepinex: Path) -> list[tuple[str, Path]]:
    files = []
    expanded_bytes = 0
    for folder in ('plugins', 'patchers'):
        directory = bepinex / folder
        if not directory.is_dir():
            raise FileNotFoundError(f'BepInEx directory does not exist: {directory}')
        for source in sorted(directory.rglob('*')):
            if source.is_symlink():
                raise ValueError(f'Symlinked BepInEx entry is not supported: {source}')
            if not source.is_file():
                continue
            relative = safe_relative(f'{folder}/{source.relative_to(directory).as_posix()}')
            files.append((relative, source))
            expanded_bytes += source.stat().st_size
            if len(files) > MAX_FILES or expanded_bytes > MAX_EXPANDED_BYTES:
                raise ValueError('BepInEx source exceeds feed limits')
    if not files:
        raise ValueError('No BepInEx files found; live feed was not changed')
    return files


def previous_managed_paths(manifest_path: Path) -> set[str]:
    if not manifest_path.exists():
        return set()
    try:
        current = json.loads(manifest_path.read_text(encoding='utf-8'))
        paths = {safe_relative(item['path']) for item in current.get('files', [])}
        paths.update(safe_relative(item) for item in current.get('managed_paths', []))
        return {path for path in paths if path.startswith(('plugins/', 'patchers/'))}
    except (OSError, KeyError, TypeError, ValueError, json.JSONDecodeError) as error:
        raise ValueError(f'Current manifest is invalid; refusing to publish: {error}') from error


def atomic_write(path: Path, content: bytes) -> None:
    descriptor, temporary_name = tempfile.mkstemp(prefix=f'.{path.name}.', dir=path.parent)
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, 'wb') as output:
            output.write(content)
            os.fchmod(output.fileno(), 0o644)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def publish_live(plugins: Path, output: Path) -> dict:
    plugins = plugins.resolve()
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    manifest_path = output / 'manifest.json'
    prior_paths = previous_managed_paths(manifest_path)
    files = collect_files(plugins)
    output_paths = {relative for relative, _ in files}
    managed_paths = prior_paths | output_paths
    if len(managed_paths) > MAX_MANAGED_PATHS:
        raise ValueError(f'Live feed exceeds the {MAX_MANAGED_PATHS}-path management limit')

    with tempfile.TemporaryDirectory(dir=output, prefix='.plugin-feed-live-') as name:
        staging = Path(name)
        staged_bundle = staging / 'plugins-live.zip'
        entries = []
        with zipfile.ZipFile(staged_bundle, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            for relative, source in files:
                info = zipfile.ZipInfo(relative)
                info.compress_type = zipfile.ZIP_DEFLATED
                digest = hashlib.sha256()
                with source.open('rb') as input_file, archive.open(info, 'w') as bundle_file:
                    while chunk := input_file.read(1024 * 1024):
                        digest.update(chunk)
                        bundle_file.write(chunk)
                entries.append({'path': relative, 'sha256': digest.hexdigest()})

        bundle_hash = sha256(staged_bundle)
        bundle_bytes = staged_bundle.stat().st_size
        if bundle_bytes <= 0 or bundle_bytes > MAX_BUNDLE_BYTES:
            raise ValueError('Generated live bundle exceeds the 512 MiB archive size limit')
        with zipfile.ZipFile(staged_bundle) as archive:
            bad_file = archive.testzip()
            if bad_file:
                raise ValueError(f'Generated bundle failed CRC verification: {bad_file}')
        with staged_bundle.open('rb') as bundle_file:
            os.fsync(bundle_file.fileno())

        bundle_name = f'plugins-{bundle_hash}.zip'
        final_bundle = output / bundle_name
        if final_bundle.exists():
            if sha256(final_bundle) != bundle_hash:
                raise ValueError(f'Existing content-addressed bundle is corrupt: {bundle_name}')
            staged_bundle.unlink()
        else:
            os.replace(staged_bundle, final_bundle)

        manifest = {
            'schema': 2,
            'channel': 'live',
            'revision': bundle_hash,
            'bundle': {'filename': bundle_name, 'sha256': bundle_hash, 'bytes': bundle_bytes},
            'files': entries,
            'managed_paths': sorted(managed_paths),
        }
        manifest_bytes = (json.dumps(manifest, indent=2) + '\n').encode('utf-8')
        atomic_write(manifest_path, manifest_bytes)
        for old_bundle in output.glob('plugins-*.zip'):
            if old_bundle != final_bundle:
                old_bundle.unlink(missing_ok=True)
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser(description='Publish the current live client plugin set')
    parser.add_argument('--plugins', type=Path, default=Path('config/bepinex'), help='BepInEx root directory')
    parser.add_argument('--output', type=Path, default=Path('plugin-sync/manifest'), help='Live feed directory')
    args = parser.parse_args()
    manifest = publish_live(args.plugins, args.output)
    print(f"Published live bundle {manifest['bundle']['filename']} with {len(manifest['files'])} files.")


if __name__ == '__main__':
    main()
