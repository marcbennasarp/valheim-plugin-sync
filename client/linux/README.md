
## Linux with no Python runtime

Use `valheim-sync-no-python.sh` with `client-config.example.sh` renamed to `client-config.sh`. It requires Bash, curl, unzip, pgrep, and either `sha256sum` or `shasum -a 256`. On most Linux desktop distributions, these tools are available or installable from the standard package manager.

Both Linux launchers show download progress and save partial bundles in the local cache so an interrupted download resumes from its last byte. The Python launcher stores data under `${XDG_CACHE_HOME:-~/.cache}/valheim-plugin-sync`; the shell-only launcher uses the same location.

## Launch through Steam on Linux

For the shell-only launcher, set Steam's Valheim launch options to:

```text
"/absolute/path/to/valheim-sync-no-python.sh" --steam-wrapper %command%
```

Use the same form with `valheim-sync.sh --steam-wrapper %command%` for the Python launcher. Steam passes its actual Valheim launch command in `%command%`. The script synchronizes first and then executes the command Steam provided.

Close Valheim before synchronizing. Both Linux launchers fetch a fresh live manifest, verify the plugin hashes, and clear BepInEx's plugin metadata cache before starting the game. After the game exits, they print the DLL hashes and the versions recorded in `BepInEx/LogOutput.log` to help diagnose version mismatches.
