#!/usr/bin/env python3
"""Sync the live Valheim plugin feed before launching the game."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid
import zipfile
from pathlib import Path, PurePosixPath

MAX_BUNDLE_BYTES = 512 * 1024 * 1024
MAX_FILES = 4000
MAX_EXPANDED_BYTES = 1024 * 1024 * 1024
USER_AGENT = "ValheimPluginSync/1.0"


def digest_file(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def fetch(url: str, destination: Path, limit: int) -> None:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=60) as response, destination.open("wb") as output:
        length = response.headers.get("Content-Length")
        if length is not None and int(length) > limit:
            raise ValueError(f"Download exceeds the {limit}-byte limit")
        total = 0
        while chunk := response.read(1024 * 1024):
            total += len(chunk)
            if total > limit:
                raise ValueError(f"Download exceeds the {limit}-byte limit")
            output.write(chunk)


def fetch_bundle(url: str, destination: Path, total_bytes: int) -> None:
    attempt = 0
    while True:
        start = destination.stat().st_size if destination.exists() else 0
        if start > total_bytes:
            destination.unlink()
            start = 0
        if start == total_bytes:
            break
        attempt += 1
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        if start:
            request.add_header("Range", f"bytes={start}-")
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                expected_status = 206 if start else 200
                if response.status != expected_status:
                    raise ValueError(f"Download returned HTTP {response.status}, expected {expected_status}")
                if start and response.headers.get("Content-Range") != f"bytes {start}-{total_bytes - 1}/{total_bytes}":
                    raise ValueError("Resume response Content-Range does not match the saved offset")
                with destination.open("ab" if start else "wb") as output:
                    received = start
                    while chunk := response.read(1024 * 1024):
                        received += len(chunk)
                        if received > total_bytes:
                            raise ValueError("Download exceeds the expected bundle size")
                        output.write(chunk)
                        percent = min(100, received * 100 // total_bytes)
                        print(f"\rDownloading plugins: {received / 1048576:.1f} / {total_bytes / 1048576:.1f} MiB ({percent}%)", end="", file=sys.stderr, flush=True)
                    if received != total_bytes:
                        raise OSError(f"Download interrupted at {received} of {total_bytes} bytes")
            break
        except (OSError, ValueError, urllib.error.URLError) as error:
            if attempt >= 5:
                print(file=sys.stderr)
                raise ValueError(f"Could not finish bundle download after {attempt} attempts: {error}") from error
            time.sleep(min(attempt, 5))
    print(file=sys.stderr)
    if destination.stat().st_size != total_bytes:
        raise ValueError("Downloaded bundle size does not match the manifest")


def safe_relative(path_text: str) -> Path:
    path = PurePosixPath(path_text)
    if path.is_absolute() or not path.parts or any(part in ("", ".", "..") for part in path.parts):
        raise ValueError(f"Unsafe path in manifest: {path_text!r}")
    if "\\" in path_text or ":" in path_text or "\x00" in path_text:
        raise ValueError(f"Unsafe path in manifest: {path_text!r}")
    return Path(*path.parts)


def verify_archive(archive: Path, manifest: dict) -> list[tuple[str, str]]:
    if manifest.get("schema") != 2 or manifest.get("channel") != "live":
        raise ValueError("Unsupported or invalid live manifest")
    revision = manifest.get("revision", "")
    if revision and (len(revision) != 64 or any(c not in "0123456789abcdef" for c in revision)):
        raise ValueError("Manifest live revision is invalid")
    bundle = manifest.get("bundle")
    if not isinstance(bundle, dict):
        raise ValueError("Manifest is missing bundle metadata")
    if not isinstance(bundle.get("bytes"), int) or not 0 < bundle["bytes"] <= MAX_BUNDLE_BYTES:
        raise ValueError("Bundle size is invalid")
    if manifest.get("revision") and manifest["revision"] != bundle.get("sha256"):
        raise ValueError("Live revision does not match the bundle checksum")
    if manifest.get("channel") == "live" and bundle.get("filename") != f"plugins-{manifest['revision']}.zip":
        raise ValueError("Live bundle filename does not match its revision")
    if digest_file(archive) != bundle.get("sha256"):
        archive.unlink(missing_ok=True)
        raise ValueError("Bundle checksum does not match the manifest")

    files = manifest.get("files")
    if not isinstance(files, list) or not files or len(files) > MAX_FILES:
        raise ValueError("Manifest file list is empty or too large")
    expected: dict[str, str] = {}
    for item in files:
        relative = safe_relative(item["path"]).as_posix()
        checksum = item.get("sha256", "")
        if len(checksum) != 64 or any(character not in "0123456789abcdef" for character in checksum):
            raise ValueError(f"Invalid file checksum for {relative}")
        if relative in expected:
            raise ValueError(f"Duplicate file path in manifest: {relative}")
        expected[relative] = checksum

    actual: list[tuple[str, str]] = []
    expanded_size = 0
    with zipfile.ZipFile(archive) as source:
        entries = [item for item in source.infolist() if not item.is_dir()]
        if len(entries) != len(expected):
            raise ValueError("Bundle file count does not match the manifest")
        for item in entries:
            relative = safe_relative(item.filename).as_posix()
            if relative not in expected or item.file_size < 0:
                raise ValueError(f"Unexpected file in plugin bundle: {relative}")
            expanded_size += item.file_size
            if expanded_size > MAX_EXPANDED_BYTES:
                raise ValueError("Expanded plugin bundle exceeds the size limit")
            hasher = hashlib.sha256()
            with source.open(item) as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    hasher.update(chunk)
            checksum = hasher.hexdigest()
            if checksum != expected[relative]:
                raise ValueError(f"File checksum does not match the manifest: {relative}")
            actual.append((relative, checksum))
    return actual


def sync_plugins(config: dict, plugins: Path, state_path: Path) -> None:
    base_url = config.get("base_url", "").rstrip("/")
    if not base_url.startswith(("https://", "http://")):
        raise ValueError("Set base_url to an HTTP or HTTPS URL")

    cache = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "valheim-plugin-sync"
    cache.mkdir(parents=True, exist_ok=True)
    plugins = plugins.parent
    with tempfile.TemporaryDirectory(prefix="valheim-plugin-sync-") as temporary:
        temp = Path(temporary)
        manifest_path = temp / "manifest.json"
        fetch(f"{base_url}/manifest.json?nonce={uuid.uuid4().hex}", manifest_path, 2 * 1024 * 1024)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        if manifest.get("schema") != 2 or manifest.get("channel") != "live":
            raise ValueError("Unsupported or invalid live manifest")
        bundle_metadata = manifest.get("bundle")
        manifest_files = manifest.get("files")
        if not isinstance(bundle_metadata, dict) or not isinstance(manifest_files, list) or not manifest_files or len(manifest_files) > MAX_FILES:
            raise ValueError("Manifest bundle or file list is invalid")
        revision = manifest.get("revision") or manifest.get("bundle", {}).get("sha256", "")
        if not isinstance(revision, str) or len(revision) != 64 or any(c not in "0123456789abcdef" for c in revision):
            raise ValueError("Manifest live revision is invalid")
        if revision != bundle_metadata.get("sha256"):
            raise ValueError("Live revision does not match the bundle checksum")
        print(f"Live feed: {base_url} (revision {revision})")
        if manifest.get("channel") == "live" and bundle_metadata.get("filename") != f"plugins-{revision}.zip":
            raise ValueError("Live bundle filename does not match its revision")
        expected: dict[str, str] = {}
        for item in manifest_files:
            if not isinstance(item, dict):
                raise ValueError("Manifest file entry is invalid")
            relative = safe_relative(item["path"]).as_posix()
            if relative in expected:
                raise ValueError(f"Duplicate file path in manifest: {relative}")
            checksum = item.get("sha256", "")
            if len(checksum) != 64 or any(character not in "0123456789abcdef" for character in checksum):
                raise ValueError(f"Invalid file checksum for {relative}")
            expected[relative] = checksum
        managed_paths = manifest.get("managed_paths", list(expected))
        if not isinstance(managed_paths, list) or len(managed_paths) > 8000:
            raise ValueError("Manifest managed path list is invalid")
        managed = {safe_relative(path).as_posix() for path in managed_paths}
        if not set(expected).issubset(managed):
            raise ValueError("Manifest managed path list omits active files")
        stale = {path for path in managed - set(expected) if path.startswith(('plugins/', 'patchers/'))}
        for folder in ('plugins', 'patchers'):
            directory = plugins / folder
            if directory.is_dir():
                stale.update(path.relative_to(plugins).as_posix() for path in directory.rglob('*')
                             if path.is_file() and path.relative_to(plugins).as_posix() not in expected)
        all_match = all((plugins / Path(relative)).is_file() and
                        digest_file(plugins / Path(relative)) == checksum
                        for relative, checksum in expected.items())
        stale_exists = any((plugins / Path(relative)).exists() for relative in stale)
        if all_match and not stale_exists:
            state_path.parent.mkdir(parents=True, exist_ok=True)
            state_temp = state_path.with_suffix(".tmp")
            state_temp.write_text(json.dumps({"revision": revision}, indent=2) + "\n", encoding="utf-8")
            state_temp.replace(state_path)
            print("Plugins already match the live server files.")
            return

        bundle_name = bundle_metadata.get("filename")
        if not isinstance(bundle_name, str) or Path(bundle_name).name != bundle_name or bundle_name in ("", ".", ".."):
            raise ValueError("Unsafe bundle filename in manifest")
        archive = cache / f"{bundle_name}.part"
        bundle_bytes = bundle_metadata.get("bytes")
        if not isinstance(bundle_bytes, int) or not 0 < bundle_bytes <= MAX_BUNDLE_BYTES:
            raise ValueError("Bundle size is invalid")
        fetch_bundle(f"{base_url}/{bundle_name}", archive, bundle_bytes)
        if archive.stat().st_size != bundle_metadata.get("bytes"):
            raise ValueError("Bundle size does not match the manifest")
        files = verify_archive(archive, manifest)
        verified_archive = temp / bundle_name
        archive.replace(verified_archive)
        archive = verified_archive
        extracted = temp / "extracted"
        extracted.mkdir()
        with zipfile.ZipFile(archive) as source:
            for relative, _ in files:
                target = extracted / safe_relative(relative)
                target.parent.mkdir(parents=True, exist_ok=True)
                with source.open(relative) as input_file, target.open("wb") as output_file:
                    shutil.copyfileobj(input_file, output_file)

        plugins.mkdir(parents=True, exist_ok=True)
        backup = temp / "backup"
        backup.mkdir()
        changed: list[Path] = []
        try:
            for relative_text, checksum in files:
                relative = safe_relative(relative_text)
                target = plugins / relative
                if target.is_file() and digest_file(target) == checksum:
                    continue
                if target.exists() and not target.is_file():
                    raise ValueError(f"Plugin target is not a regular file: {target}")
                source = extracted / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                previous = backup / relative
                if target.exists():
                    previous.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(target, previous)
                changed.append(relative)
                temporary_target = target.with_name(target.name + ".valheimsync-new")
                shutil.copy2(source, temporary_target)
                temporary_target.replace(target)
                if digest_file(target) != checksum:
                    raise ValueError(f"Installed file failed checksum verification: {relative_text}")
            for relative_text in sorted(stale):
                relative = Path(relative_text)
                target = plugins / relative
                if not target.exists():
                    continue
                if not target.is_file():
                    raise ValueError(f"Stale plugin target is not a regular file: {target}")
                previous = backup / relative
                previous.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(target, previous)
                changed.append(relative)
                target.unlink()
            state_path.parent.mkdir(parents=True, exist_ok=True)
            state_temp = state_path.with_suffix(".tmp")
            state_temp.write_text(json.dumps({"revision": revision}, indent=2) + "\n", encoding="utf-8")
            state_temp.replace(state_path)
        except Exception:
            for relative in reversed(changed):
                previous = backup / relative
                target = plugins / relative
                if previous.is_file():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(previous, target)
                else:
                    target.unlink(missing_ok=True)
                target.with_name(target.name + ".valheimsync-new").unlink(missing_ok=True)
            raise
        print(f"Synced {len(files)} live plugin files and removed {len(stale)} obsolete managed paths.")


def find_game(config: dict) -> Path:
    configured = config.get("game_executable")
    if configured:
        candidate = Path(configured).expanduser()
        if candidate.is_file():
            return candidate
        raise FileNotFoundError(f"Configured game_executable does not exist: {candidate}")
    candidates = (
        Path.home() / ".steam/steam/steamapps/common/Valheim/valheim.x86_64",
        Path.home() / ".local/share/Steam/steamapps/common/Valheim/valheim.x86_64",
        Path.home() / ".steam/debian-installation/steamapps/common/Valheim/valheim.x86_64",
    )
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise FileNotFoundError("Set game_executable in client-config.json to Valheim's Linux executable")


def ensure_game_stopped() -> None:
    proc = Path("/proc")
    if not proc.is_dir():
        return
    for comm in proc.glob("[0-9]*/comm"):
        try:
            if comm.read_text(encoding="utf-8").strip() in {"valheim.x86_64", "valheim.exe"}:
                raise RuntimeError("Close Valheim before synchronizing plugins; the running game keeps previously loaded versions in memory")
        except OSError:
            continue


def report_dlls(bepinex: Path, label: str) -> None:
    for name in ("EquipmentAndQuickSlots.dll", "AdventureBackpacks.dll", "Jotunn.dll"):
        dll = bepinex / "plugins" / name
        if dll.is_file():
            print(f"{label}: {dll} (SHA-256 {digest_file(dll)})")


def report_game_log(bepinex: Path, previous_mtime: float) -> None:
    log = bepinex / "LogOutput.log"
    if not log.is_file():
        print(f"Warning: No BepInEx log was created at {log}", file=sys.stderr)
        return
    mtime = log.stat().st_mtime
    print(f"BepInEx log: {log} (written {time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime(mtime))})")
    if mtime <= previous_mtime:
        print("Warning: This BepInEx log was not updated by the launched game.", file=sys.stderr)
    with log.open(encoding="utf-8", errors="replace") as source:
        for line in source:
            if "Loading [" in line and any(name in line for name in ("Jotunn ", "Equipment and Quick Slots ", "Adventure Backpacks ")):
                print(line.rstrip())


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync Valheim client plugins and launch the game")
    parser.add_argument("config", type=Path)
    parser.add_argument("--sync-only", action="store_true", help="Download and verify plugins without launching")
    parser.add_argument("--steam-wrapper", action="store_true", help="Sync, then run the command passed by Steam")
    arguments, game_arguments = parser.parse_known_args()
    config = json.loads(arguments.config.read_text(encoding="utf-8"))
    plugins_text = config.get("plugins_path", "")
    if not plugins_text:
        raise ValueError("Set plugins_path in client-config.json")
    plugins = Path(os.path.expandvars(plugins_text)).expanduser().resolve()
    ensure_game_stopped()
    print(f"BepInEx plugins directory from client config: {plugins.parent}")
    state_path = arguments.config.with_name(".valheim-sync-state.json")
    sync_plugins(config, plugins, state_path)
    report_dlls(plugins.parent, "Verified live DLL")
    plugin_metadata_cache = plugins.parent / "cache" / "chainloader_typeloader.dat"
    if plugin_metadata_cache.exists() or plugin_metadata_cache.is_symlink():
        plugin_metadata_cache.unlink()
        print(f"Cleared BepInEx plugin metadata cache: {plugin_metadata_cache}")
    if arguments.sync_only:
        return 0
    game_log = plugins.parent / "LogOutput.log"
    previous_log_mtime = game_log.stat().st_mtime if game_log.is_file() else -1.0
    environment = os.environ.copy()
    environment["SteamAppId"] = config.get("steam_app_id", "892970")
    if arguments.steam_wrapper:
        if not game_arguments:
            raise ValueError("Steam supplied no game command. Add %command% after the wrapper path.")
        command = game_arguments[1:] if game_arguments[0] == "--" else game_arguments
        if not command:
            raise ValueError("Steam supplied an empty game command after %command%.")
        print(f"Launching game command: {command[0]}")
        status = subprocess.call(command, env=environment)
    else:
        game = find_game(config)
        print(f"Launching game executable: {game}")
        status = subprocess.call([str(game), *game_arguments], cwd=game.parent, env=environment)
    report_dlls(plugins.parent, "After game exit")
    report_game_log(plugins.parent, previous_log_mtime)
    return status


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, ValueError, TypeError, KeyError, json.JSONDecodeError, urllib.error.URLError, zipfile.BadZipFile) as error:
        print(f"Valheim plugin sync failed: {error}", file=sys.stderr)
        raise SystemExit(1)
