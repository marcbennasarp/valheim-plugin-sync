# Server infrastructure

This guide covers the Docker feed service and its automatic live publisher. Publishing runs automatically.

## Deploy the feed and watcher

Merge `compose/compose.fragment.yaml` into the Valheim Compose project. Keep the feed files under `~/valheim-server/plugin-sync`:

```text
plugin-sync/
  build_manifest.py
  feed_server.py
  watch_publish.py
  manifest/                 # generated manifest and ZIPs; runtime data, not Git
```

Copy `feed/build_manifest.py`, `feed/feed_server.py`, `feed/watch_publish.py`, from this repository into that directory. The Compose service mounts the plugin source read-only and writes only the manifest directory. The publisher uses UID/GID `0:0` by default, which maps to the host account under rootless Docker. With rootful Docker, set `PLUGIN_SYNC_UID` and `PLUGIN_SYNC_GID` to the host owner of the feed directory.

Start the feed and publisher:

```sh
docker compose up -d plugin-sync plugin-sync-publisher
```

This does not restart Valheim. The publisher scans every five seconds and publishes after the plugin directory has remained unchanged for ten seconds. Additions, updates, and removals are reflected in the live manifest. If a build fails or the directory is temporarily empty, the current manifest remains active and the publisher retries.

Check the feed from the host:

```sh
curl http://127.0.0.1:8088/health
curl http://127.0.0.1:8088/manifest.json
```

The host TCP port is published on all host interfaces. `PLUGIN_SYNC_PORT` is optional and defaults to `8088`. Set it in the Compose project `.env` or export it in the shell before running Compose; values in a service `env_file` do not control Compose port interpolation. Forward the selected TCP port in the router if clients connect from outside the LAN.

## Which mod files get synchronized

The publisher includes every regular file under `config/bepinex/plugins` and `config/bepinex/patchers`, with no exclusions. Clients mirror both directories and remove extra files.

## Live feed format

There is one `live` channel. The publisher creates a content-addressed ZIP, then atomically replaces `manifest.json` to point to it. The manifest contains the current revision hash, active file checksums, and the set of paths previously managed by this feed. Clients use that list to remove plugins that have been deleted from the server. Only the current live ZIP is retained after publication.

The manifest uses schema 2 and the `live` channel, with no release field. Older launchers reject schema 2; clients must update before syncing the new folder layout. The feed supports single byte-range requests; current Windows and Linux clients download each bundle in one continuous transfer, display live progress, and resume from the saved byte offset after an interrupted connection. They verify the complete ZIP against the manifest. Existing clients should be updated to the current launchers so they can sync non-code assets and remove retired files.

Update existing Windows launchers before enabling the watcher: the older PowerShell script rejects assets such as PNGs. The launcher scripts do not self-update, so players must replace them once; plugin synchronization is automatic after that.

## Docker configuration

| Compose setting | Value | Purpose |
|---|---|---|
| Image | `python:3.14-alpine@sha256:5862d971d1f0ae26b258cefa4e893556b1d3aba81bd2ff30888704ad378bab67` | Pins the base image to an immutable digest. Refresh deliberately by selecting a new trusted image digest. |
| `PLUGIN_SYNC_PORT` | `8088` by default | Host port published to remote clients; container port remains `8088`. |
| `PLUGIN_SYNC_UID` / `PLUGIN_SYNC_GID` | `0` / `0` | Publisher process identity inside the container. Rootless Docker maps container UID 0 to the host user; with rootful Docker, set these to the host owner of `plugin-sync/manifest`. |
| `container_name` | `valheim-plugin-sync`, `valheim-plugin-sync-publisher` | Stable service container names. |
| `/feed` mounts | Feed: read-only; publisher: read-write | The handler can only read published data; the publisher writes bundles and the manifest. |
| `/plugins` mount | publisher only, read-only | Allows scanning the server plugin directory without modifying it. |
| Network | Feed: dedicated `feed-isolated` bridge; publisher: `none` | Separates the feed from Valheim. The publisher has no network access; the feed bridge permits outbound connections. |

## Container configuration

The feed runs as UID/GID `65534:65534`; the publisher runs as UID/GID `0:0` inside its container by default to write to the feed directory on this rootless Docker host. Under rootless Docker, container UID 0 maps to the unprivileged host account. With rootful Docker, configure the publisher UID/GID to match the feed directory owner. Both containers drop all Linux capabilities, enable `no-new-privileges`, use read-only root filesystems, and have resource limits (`128 MiB` memory, `0.25` CPU, `32` PIDs, and `64` open files). The publisher has no published port and mounts only the plugin folder read-only plus its code, exclusion list, and feed output directory. The feed serves only `GET` and `HEAD` for `/health`, `/manifest.json`, and current or retained content-addressed ZIPs. It caps responses at `512 MiB` and concurrent requests at 12.

The feed has no login. Anyone who can reach the published port can download plugins and attempt resource-exhaustion attacks; container limits reduce but do not eliminate that risk. The publisher has no network access; the feed can make outbound connections on its dedicated bridge. Neither service should receive the Docker socket, privileged mode, Valheim save/config mounts, or writable host mounts other than the publisher's feed output directory. Host firewall rules are outside this Compose setup.
