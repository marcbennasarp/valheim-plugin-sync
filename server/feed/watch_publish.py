#!/usr/bin/env python3
"""Poll the server plugin folder and publish a new live feed when it settles."""

import argparse
import time
from pathlib import Path

from build_manifest import collect_files, publish_live


def signature(plugins: Path) -> tuple:
    entries = []
    for relative, path in collect_files(plugins):
        stat = path.stat()
        entries.append((relative, stat.st_size, stat.st_mtime_ns))
    return tuple(entries)


def watch(plugins: Path, output: Path,
          interval: float = 5, stable_for: float = 10, retry_after: float = 30) -> None:
    candidate = None
    last_published = None
    stable_since = time.monotonic()
    last_attempt = 0.0
    while True:
        try:
            current = signature(plugins)
            now = time.monotonic()
            if current != candidate:
                candidate = current
                stable_since = now
            elif current != last_published and now - stable_since >= stable_for and (
                    last_published is not None or now - last_attempt >= retry_after):
                last_attempt = now
                manifest = publish_live(plugins, output)
                last_published = signature(plugins)
                candidate = last_published
                stable_since = time.monotonic()
                print(f"Published live revision {manifest['revision']} with {len(manifest['files'])} files.", flush=True)
        except Exception as error:
            print(f'Live feed publish check failed; keeping the previous manifest: {error}', flush=True)
        time.sleep(interval)


def main() -> None:
    parser = argparse.ArgumentParser(description='Watch BepInEx plugins and publish the live client bundle')
    parser.add_argument('--plugins', type=Path, default=Path('/plugins'))
    parser.add_argument('--output', type=Path, default=Path('/feed'))
    parser.add_argument('--interval', type=float, default=5)
    parser.add_argument('--stable-for', type=float, default=10)
    args = parser.parse_args()
    if args.interval <= 0 or args.stable_for < 0:
        parser.error('--interval must be positive and --stable-for cannot be negative')
    watch(args.plugins, args.output, args.interval, args.stable_for)


if __name__ == '__main__':
    main()
