# Feed protocol

The client requests two paths from the configured base URL:

- `GET /manifest.json` returns the live channel, content revision, bundle filename, byte length, SHA-256 digest, current file paths and digests, and the set of paths previously managed by the feed.
- `GET /<bundle filename>` returns the content-addressed ZIP archive whose path is named by the manifest. Clients may request single byte ranges; the feed returns `206 Partial Content` with `Content-Range` so large bundles can pass through networks that cap individual responses.
- `GET /health` returns `ok` for service checks.

Clients download large bundles in 16 MiB byte ranges, then verify the complete archive size and SHA-256 before extraction. The client validates all paths against absolute paths, traversal, and unsafe characters. It rejects duplicate or unexpected archive paths, oversized archives, mismatched file counts, and digest failures. It stages downloads in a temporary directory, then replaces target files and removes stale paths previously managed by the feed. Existing files are copied to a temporary rollback directory if installation fails. Client state is saved only after synchronization completes.

Feed contents are public and have no login. The host publishes the feed port for remote clients. The feed container should not receive Docker socket access, privileged mode, writable host mounts, or Valheim save/config directories. The publisher mirrors every regular file in BepInEx/plugins and BepInEx/patchers with no exclusions. Manifest schema 2 requires updated clients.


The repository stores the feed handler, builder, and automatic watcher. The watcher detects plugin directory changes, waits for files to settle, and republishes the current live manifest and content-addressed bundle into the server's runtime feed directory, outside source control.
