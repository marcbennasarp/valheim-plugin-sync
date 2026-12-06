# Valheim Plugin Sync

Cross-platform client updater and read-only HTTP feed for a BepInEx Valheim server. Before launching the game, the client launcher checks the server manifest, downloads the current plugin bundle when needed, verifies SHA-256 checksums, and updates the configured BepInEx profile. Clients are available for Windows and Linux, including a Linux shell-only option that does not require Python.

## Repository map

```text
client/windows/       PowerShell launcher and configuration example
client/linux/         Bash and Python launchers, shell-only launcher, examples
server/feed/          Read-only feed, automatic live publisher, and watcher
server/README.md      Docker and container infrastructure guide
server/compose/       Docker Compose and environment fragments
server/runtime-feed/  Empty mount point for generated live feed data
 docs/                Feed protocol
```

Generated plugin archives and manifests are runtime deployment data. Git ignores them, and this repository contains no plugin snapshot.

## How synchronization works

1. Players launch Valheim using the sync launcher.
2. The launcher downloads `manifest.json` from the configured feed URL.
3. If all listed files already match their SHA-256 checksums, the launcher proceeds without downloading the archive.
4. Otherwise, Windows and Linux launchers download the bundle as one continuous transfer, show live progress, and resume from the saved byte offset if the connection drops. They verify the complete bundle and file checksums, then update only listed files.
5. After a successful sync, it starts Valheim.

Both BepInEx/plugins and BepInEx/patchers are mirrored exactly, including files removed from the server.

## Server setup

The feed is a read-only Python HTTP service in a separate container. A companion publisher watches the server's `BepInEx/plugins` and `BepInEx/patchers` directories and publishes the current live bundle automatically after files stop changing. For Docker and container deployment details, see [the server infrastructure guide](server/README.md). The feed exposes `/health`, `/manifest.json`, and the current plugin bundle.

### Server configuration reference

The watcher detects added, changed, and removed plugin files, waits for the installation to settle, and republishes the live manifest. No files are excluded from plugins or patchers. Generated manifests and bundles remain in the server's runtime feed directory, outside Git.

## Client configuration reference

### Values in the client configuration file

| Parameter | Windows PowerShell | Linux Python JSON | Linux shell config | Meaning |
|---|---|---|---|---|
| Feed URL | `BaseUrl` | `base_url` | `BASE_URL` | Feed base address without a file name. HTTP and HTTPS are both accepted. |
| Plugin directory | `PluginsPath` | `plugins_path` | `PLUGINS_PATH` | The selected profile's `BepInEx/plugins` directory. |
| Game executable | `GameExecutable` | `game_executable` | `GAME_EXECUTABLE` | Full path to `valheim.exe` on Windows or `valheim.x86_64` on Linux. |
| Steam app ID | `SteamAppId` | `steam_app_id` | `STEAM_APP_ID` | Steam application ID exported when the game starts. Use `892970` for Valheim. |

### Launcher arguments and environment variables

| Option | Windows PowerShell | Linux Python launcher | Linux shell launcher | Meaning |
|---|---|---|---|---|
| Config file path | `-ConfigPath` command argument | positional config file argument | `VALHEIM_SYNC_CONFIG` environment variable | Optional way to select a config file outside the launcher's default directory. |
| Sync only | `-SyncOnly` | `--sync-only` | `--sync-only` | Downloads and verifies plugins, then exits without starting the game. |
| Steam wrapper | — | `--steam-wrapper %command%` | `--steam-wrapper %command%` | Runs the game command supplied by Steam after synchronization. |

For r2modman or Gale, point the plugin directory to the active profile. Keep the client config beside the launcher and do not commit personal paths or private feed URLs.

Before switching an existing group of players to the live feed, replace their launcher scripts once with the current versions in this repository. Older Windows launchers only accept DLL/XML/JSON files and do not remove retired synced files; current launchers support mod assets and live cleanup. After that one-time launcher update, plugin changes are downloaded automatically when players launch Valheim.

## Windows setup

1. Copy `client/windows/ValheimSync.ps1` and `client/windows/client-config.example.psd1` to a launcher folder.
2. Rename the example to `client-config.psd1`. Set `BaseUrl` to your live feed's base URL (for example, `http://SERVER_ADDRESS:PORT`; include a path prefix only if your feed uses one, and omit `/manifest.json`), `PluginsPath` to the `BepInEx\plugins` directory used by this Valheim installation, and `GameExecutable` to its `valheim.exe` path. Keep `SteamAppId = '892970'` for Valheim.
3. Run the saved script from PowerShell, or make a shortcut whose target is `powershell.exe` and whose arguments are:

   ```text
   -NoProfile -ExecutionPolicy Bypass -File "C:\path\to\ValheimSync.ps1"
   ```

   Keep `client-config.psd1` beside `ValheimSync.ps1`. The launcher finds its own folder, so the shortcut's **Start in** value does not need to be set.
4. If the config is stored elsewhere, pass its full path with `-ConfigPath "C:\path\to\client-config.psd1"` after the script path.
5. Start this PowerShell entry from Steam whenever you want to play. Keep the normal Valheim Steam entry for game updates.

Windows Steam launch options are arguments passed to the game's executable. They cannot directly replace Valheim with a PowerShell wrapper, so the separate PowerShell Steam shortcut is the automatic-sync entry.

Do not paste the launcher's `param(...)` declaration into an interactive PowerShell prompt. `$PSScriptRoot` is a script variable; run `ValheimSync.ps1` with `-File` (or invoke the saved script with `&`) so PowerShell has a script path.

The Windows launcher shows live download progress, resumes interrupted downloads, and checks the bundle's advertised size and SHA-256 before installation.

## Linux setup with Python

1. Copy `valheim-sync.sh`, `valheim_sync.py`, and `client-config.example.json` from `client/linux/` to a launcher folder.
2. Rename the example to `client-config.json`. Set `base_url` to the live feed's base URL, `plugins_path` to the active profile's `BepInEx/plugins` directory, and `game_executable` to Valheim's `valheim.x86_64` path. Keep `steam_app_id` set to `892970`.
3. Run `chmod +x valheim-sync.sh`, then launch with `./valheim-sync.sh`.

Python 3 is required for this launcher. To invoke it from Steam on Linux, open Valheim Properties → Launch Options and enter:

```text
"/absolute/path/to/valheim-sync.sh" --steam-wrapper %command%
```

Steam replaces `%command%` with its normal Valheim launch command. The wrapper syncs the configured profile, then hands that command back to Steam to start the game.

## Linux setup without Python

1. Copy `valheim-sync-no-python.sh` and `client-config.example.sh` from `client/linux/` to a launcher folder.
2. Rename the example to `client-config.sh` and set `BASE_URL`, `PLUGINS_PATH`, `GAME_EXECUTABLE`, and optionally `STEAM_APP_ID`.
3. Run `chmod +x valheim-sync-no-python.sh`, then launch with `./valheim-sync-no-python.sh`.

This launcher requires Bash, curl, unzip, pgrep, and either `sha256sum` or `shasum -a 256`. These tools are available from standard packages on common Linux distributions. In Steam → Valheim → Properties → Launch Options, enter:

```text
"/absolute/path/to/valheim-sync-no-python.sh" --steam-wrapper %command%
```

Steam replaces `%command%` with its normal Valheim launch command. The wrapper syncs the configured profile, then hands that command back to Steam to start the game.

## Regression checks

Run the saved server-side checks with:

```sh
python3 -m unittest discover -s tests -v
```

The tests cover live bundle publication, automatic additions/removals in the manifest, preservation of the current manifest when publishing an empty set fails, read-only feed paths, and rejection of HTTP write methods.

## Verification and security limits

Earlier Linux and server checks passed for the previous protocol. The live watcher and client reconciliation changes have not been run through the regression suite in this edit. The Windows launcher cannot be executed in this macOS environment because PowerShell is unavailable.

For host compromise risk, the feed container runs as UID/GID 65534 with no Linux capabilities, no-new-privileges, a read-only root filesystem, read-only mounts, and CPU/memory/process/file-descriptor limits. It uses a dedicated Docker bridge separate from Valheim, and the base image is pinned by digest. The publisher has no network access and mounts the plugin tree read-only; only its feed output directory is writable. The handler exposes only GET/HEAD, rejects write methods, serves only the manifest and content-addressed ZIPs, bounds downloads and concurrent requests, and streams files. The feed port is public for remote clients; clients can download published files and can attempt resource-exhaustion attacks, although container limits constrain impact. The feed can make outbound connections on its bridge network. Do not give either container the Docker socket, privileged mode, Valheim paths, or other writable host mounts. These controls reduce the impact of a feed bug; they do not prove the host is invulnerable. Keep Docker and the host OS updated, refresh the pinned image digest deliberately, restrict who can edit feed files or run the publisher, and apply this Compose configuration on the server.
