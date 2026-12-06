#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config_file=${VALHEIM_SYNC_CONFIG:-"$script_dir/client-config.json"}
if [[ ! -f $config_file ]]; then
    printf 'Create %s from client-config.example.json and set base_url and plugins_path.\n' "$config_file" >&2
    exit 2
fi

python3 "$script_dir/valheim_sync.py" "$config_file" "$@"
