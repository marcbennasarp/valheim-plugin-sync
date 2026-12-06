#!/usr/bin/env bash
set -Eeuo pipefail

server_root=${1:-"$HOME/valheim-server"}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
python3 "$script_dir/build_manifest.py" \
  --plugins "$server_root/config/bepinex" \
  --output "$server_root/plugin-sync/manifest"
