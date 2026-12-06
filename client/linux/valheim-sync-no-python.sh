#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config_file=${VALHEIM_SYNC_CONFIG:-"$script_dir/client-config.sh"}
if [[ ! -f $config_file ]]; then
    printf 'Create %s from client-config.example.sh and set BASE_URL, PLUGINS_PATH, and GAME_EXECUTABLE.\n' "$config_file" >&2
    exit 2
fi
# Config is a shell file owned by the player. Keep it simple and do not source downloaded data.
# shellcheck source=/dev/null
source "$config_file"
: "${BASE_URL:?Set BASE_URL in client-config.sh}"
: "${PLUGINS_PATH:?Set PLUGINS_PATH in client-config.sh}"
: "${GAME_EXECUTABLE:?Set GAME_EXECUTABLE in client-config.sh}"

for command_name in curl unzip pgrep; do
    command -v "$command_name" >/dev/null || { printf 'Missing required command: %s\n' "$command_name" >&2; exit 2; }
done
if command -v sha256sum >/dev/null; then
    hash_file() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null; then
    hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }
else
    printf 'Install sha256sum (coreutils) or shasum (Perl tools).\n' >&2
    exit 2
fi

case "$BASE_URL" in
    http://*|https://*) ;;
    *) printf 'Set BASE_URL to an HTTP or HTTPS URL.\n' >&2; exit 2 ;;
esac
if pgrep -x 'valheim.x86_64' >/dev/null || pgrep -x 'valheim.exe' >/dev/null; then
    printf 'Close Valheim before synchronizing plugins; the running game keeps previously loaded versions in memory.\n' >&2
    exit 1
fi

plugins_parent=$(cd "$(dirname -- "$PLUGINS_PATH")" && pwd)
plugins="$plugins_parent"
printf 'BepInEx plugins directory from client config: %s\n' "$plugins"
state_file="$script_dir/.valheim-sync-state"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/valheim-sync.XXXXXX")
cleanup() { rm -rf -- "$work_dir"; }
handle_signal() {
    trap - INT TERM HUP
    if declare -F rollback >/dev/null; then rollback || true; fi
    cleanup
    exit 130
}
trap cleanup EXIT
trap handle_signal INT TERM HUP

safe_relative() {
    local value=$1
    [[ -n $value && $value != /* && $value != *'..'* && $value != *'\\'* && $value != *:* && $value != *$'\n'* ]] || return 1
    local valid_path_pattern="^[-A-Za-z0-9._/@# ]+$"
    [[ $value =~ $valid_path_pattern ]] || return 1
}

fetch() {
    local url=$1 output=$2 max_bytes=$3
    curl --fail --silent --show-error --location --max-redirs 3 --proto '=https,http' --max-filesize "$max_bytes" --output "$output" "$url"
    [[ $(stat -c %s "$output" 2>/dev/null || stat -f %z "$output") -le $max_bytes ]]
}
fetch_bundle() {
    local url=$1 output=$2 total_bytes=$3
    local start status actual attempt curl_status expected_status
    mkdir -p -- "$(dirname -- "$output")"
    [[ -f $output ]] || : > "$output"
    actual=$(stat -c %s "$output" 2>/dev/null || stat -f %z "$output")
    if ((actual > total_bytes)); then : > "$output"; actual=0; fi
    for attempt in 1 2 3 4 5; do
        start=$(stat -c %s "$output" 2>/dev/null || stat -f %z "$output")
        ((start == total_bytes)) && return 0
        expected_status=200
        ((start > 0)) && expected_status=206
        if status=$(curl --fail --show-error --progress-bar --location --max-redirs 3 --proto '=https,http' \
            --continue-at - --max-filesize "$total_bytes" --output "$output" --write-out '%{http_code}' "$url"); then
            curl_status=0
        else
            curl_status=$?
        fi
        actual=$(stat -c %s "$output" 2>/dev/null || stat -f %z "$output")
        if ((curl_status == 0)) && [[ $status == "$expected_status" ]] && ((actual == total_bytes)); then
            printf '\n'
            return 0
        fi
        if ((attempt == 5)); then
            printf '\nCould not finish bundle download: HTTP %s, received %s of %s bytes.\n' "$status" "$actual" "$total_bytes" >&2
            return 1
        fi
        sleep "$attempt"
    done
    return 1
}

base_url=${BASE_URL%/}
fetch "$base_url/manifest.json?nonce=$(date +%s)-$$-$RANDOM" "$work_dir/manifest.json" 2097152
manifest=$work_dir/manifest.json
schema=$(awk -F: '/"schema"[[:space:]]*:/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$manifest")
[[ $schema == 2 ]] || { printf 'Unsupported manifest schema; update the launcher.\n' >&2; exit 1; }
revision=$(awk -F'"' '/"revision"[[:space:]]*:/ { print $(NF-1); exit }' "$manifest")
bundle_name=$(awk -F'"' '/"filename"[[:space:]]*:/ { for(i=1;i<=NF;i++) if($i=="filename") { print $(i+2); exit } }' "$manifest")
bundle_hash=$(awk -F'"' '/"sha256"[[:space:]]*:/ { for(i=1;i<=NF;i++) if($i=="sha256" && $(i+2) ~ /^[a-f0-9]+$/ && length($(i+2))==64) { print $(i+2); exit } }' "$manifest")
bundle_bytes=$(awk -F: '/"bytes"[[:space:]]*:/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$manifest")
[[ $revision =~ ^[a-f0-9]{64}$ && $revision == "$bundle_hash" && $bundle_name == "plugins-$revision.zip" && $bundle_bytes =~ ^[1-9][0-9]*$ && $bundle_bytes -le 536870912 ]] || { printf 'Invalid live manifest.\n' >&2; exit 1; }
printf 'Live feed: %s (revision %s)\n' "$base_url" "$revision"

parse_files() {
    awk '
      /"path"[[:space:]]*:/ {
        line=$0
        sub(/^.*"path"[[:space:]]*:[[:space:]]*"/, "", line)
        sub(/".*$/, "", line)
        path=line
      }
      /"sha256"[[:space:]]*:/ && path != "" {
        line=$0
        sub(/^.*"sha256"[[:space:]]*:[[:space:]]*"/, "", line)
        sub(/".*$/, "", line)
        print path "\t" line
        path=""
      }
    ' "$manifest"
}

parse_managed_paths() {
    awk '
      /"managed_paths"[[:space:]]*:/ { active=1; next }
      active && /\]/ { active=0; next }
      active {
        line=$0
        sub(/^[[:space:]]*"/, "", line)
        sub(/"[,[:space:]]*$/, "", line)
        if (line != "") print line
      }
    ' "$manifest"
}

file_list=$work_dir/files.tsv
parse_files > "$file_list"
file_count=$(wc -l < "$file_list" | tr -d ' ')
[[ $file_count -gt 0 && $file_count -le 4000 ]] || { printf 'Invalid manifest file list.\n' >&2; exit 1; }
managed_file=$work_dir/managed-paths.txt
parse_managed_paths > "$managed_file"
managed_count=$(wc -l < "$managed_file" | tr -d ' ')
[[ $managed_count -ge $file_count && $managed_count -le 8000 ]] || { printf 'Invalid managed path list.\n' >&2; exit 1; }
while IFS= read -r relative; do safe_relative "$relative" || { printf 'Unsafe managed path.\n' >&2; exit 1; }; done < "$managed_file"
all_match=1
while IFS="$(printf '\t')" read -r relative expected_hash; do
    safe_relative "$relative" && [[ $expected_hash =~ ^[a-f0-9]{64}$ ]] || { printf 'Unsafe or malformed manifest path/checksum.\n' >&2; exit 1; }
    target="$plugins/$relative"
    if [[ ! -f $target ]] || [[ $(hash_file "$target") != "$expected_hash" ]]; then all_match=0; fi
done < "$file_list"
expected_paths=$work_dir/expected-paths.txt
managed_sorted=$work_dir/managed-paths.sorted
cut -f1 "$file_list" | LC_ALL=C sort -u > "$expected_paths"
[[ $(wc -l < "$expected_paths" | tr -d ' ') == "$file_count" ]] || { printf 'Duplicate manifest file paths.\n' >&2; exit 1; }
LC_ALL=C sort -u "$managed_file" > "$managed_sorted"
[[ $(wc -l < "$managed_sorted" | tr -d ' ') == "$managed_count" ]] || { printf 'Duplicate managed paths.\n' >&2; exit 1; }
comm -23 "$expected_paths" "$managed_sorted" > "$work_dir/unmanaged-active.txt"
[[ ! -s $work_dir/unmanaged-active.txt ]] || { printf 'Manifest omits active files from managed paths.\n' >&2; exit 1; }
stale_paths=$work_dir/stale-paths.txt
comm -23 "$managed_sorted" "$expected_paths" | awk '/^(plugins|patchers)\//' > "$stale_paths"
for folder in plugins patchers; do
    if [[ -d $plugins/$folder ]]; then
        (cd "$plugins" && find "$folder" -type f -print) >> "$stale_paths"
    fi
done
LC_ALL=C sort -u "$stale_paths" -o "$stale_paths"
comm -23 "$stale_paths" "$expected_paths" > "$stale_paths.tmp"
mv -- "$stale_paths.tmp" "$stale_paths"
stale_exists=0
while IFS= read -r relative; do
    [[ -e $plugins/$relative ]] && stale_exists=1
done < "$stale_paths"
if [[ $all_match == 1 && $stale_exists == 0 ]]; then
    { printf '%s\n' "$revision"; cat "$expected_paths"; } > "$state_file.tmp"
    mv -f -- "$state_file.tmp" "$state_file"
    printf 'Plugins already match the live server files.\n'
else
    download_cache=${XDG_CACHE_HOME:-"$HOME/.cache"}/valheim-plugin-sync
    mkdir -p -- "$download_cache"
    archive=$download_cache/$bundle_name.part
    fetch_bundle "$base_url/$bundle_name" "$archive" "$bundle_bytes"
    if [[ $(hash_file "$archive") != "$bundle_hash" ]]; then rm -f -- "$archive"; printf 'Bundle checksum mismatch.\n' >&2; exit 1; fi
    mv -- "$archive" "$work_dir/$bundle_name"
    archive=$work_dir/$bundle_name
    extract=$work_dir/extracted
    mkdir -p "$extract"
    unzip -qq "$archive" -d "$extract"
    extracted_list=$work_dir/extracted.tsv
    (cd "$extract" && find . -type f -print | sed 's#^\./##' | LC_ALL=C sort) > "$extracted_list"
    cmp -s "$expected_paths" "$extracted_list" || { printf 'Bundle paths do not match the manifest.\n' >&2; exit 1; }
    while IFS="$(printf '\t')" read -r relative expected_hash; do
        safe_relative "$relative" && [[ $expected_hash =~ ^[a-f0-9]{64}$ ]] || { printf 'Unsafe or malformed manifest path/checksum.\n' >&2; exit 1; }
        [[ $(hash_file "$extract/$relative") == "$expected_hash" ]] || { printf 'File checksum mismatch: %s\n' "$relative" >&2; exit 1; }
    done < "$file_list"
    backup=$work_dir/backup
    mkdir -p "$plugins" "$backup"
    changed=$work_dir/changed.tsv
    : > "$changed"
    rollback() {
        local relative
        while IFS= read -r relative; do
            if [[ -f $backup/$relative ]]; then
                cp -p -- "$backup/$relative" "$plugins/$relative"
            elif [[ -f $plugins/$relative ]]; then
                rm -f -- "$plugins/$relative"
            fi
            rm -f -- "$plugins/$relative.valheimsync-new"
        done < "$changed"
    }
    update_failed() {
        local status=$?
        trap - ERR
        rollback || printf 'Rollback encountered an error; inspect plugin files before launching Valheim.\n' >&2
        exit "$status"
    }
    trap update_failed ERR
    while IFS="$(printf '\t')" read -r relative expected_hash; do
        if ! safe_relative "$relative"; then printf 'Unsafe path in manifest.\n' >&2; rollback; exit 1; fi
        if [[ ! -f $extract/$relative ]]; then printf 'Manifest file missing from archive: %s\n' "$relative" >&2; rollback; exit 1; fi
        if [[ $(hash_file "$extract/$relative") != "$expected_hash" ]]; then printf 'File checksum mismatch: %s\n' "$relative" >&2; rollback; exit 1; fi
        target="$plugins/$relative"
        [[ -f $target && $(hash_file "$target") == "$expected_hash" ]] && continue
        mkdir -p "$(dirname -- "$target")" "$(dirname -- "$backup/$relative")"
        if [[ -f $target ]]; then cp -p -- "$target" "$backup/$relative"; fi
        printf '%s\n' "$relative" >> "$changed"
        cp -p -- "$extract/$relative" "$target.valheimsync-new"
        mv -f -- "$target.valheimsync-new" "$target"
        if [[ $(hash_file "$target") != "$expected_hash" ]]; then printf 'Installed checksum mismatch: %s\n' "$relative" >&2; rollback; exit 1; fi
    done < "$file_list"
    while IFS= read -r relative; do
        [[ -e $plugins/$relative ]] || continue
        target=$plugins/$relative
        if [[ ! -f $target ]]; then printf 'Obsolete managed path is not a regular file: %s\n' "$relative" >&2; rollback; exit 1; fi
        mkdir -p "$(dirname -- "$backup/$relative")"
        cp -p -- "$target" "$backup/$relative"
        printf '%s\n' "$relative" >> "$changed"
        rm -f -- "$target"
    done < "$stale_paths"
    { printf '%s\n' "$revision"; cat "$expected_paths"; } > "$state_file.tmp"
    mv -f -- "$state_file.tmp" "$state_file"
    trap - ERR
    printf 'Synced %s live plugin files and removed obsolete managed files.\n' "$file_count"
fi

plugin_metadata_cache=$plugins/cache/chainloader_typeloader.dat
if [[ -e $plugin_metadata_cache || -L $plugin_metadata_cache ]]; then
    rm -f -- "$plugin_metadata_cache"
    printf 'Cleared BepInEx plugin metadata cache: %s\n' "$plugin_metadata_cache"
fi

report_dlls() {
    local label=$1 name path
    for name in EquipmentAndQuickSlots.dll AdventureBackpacks.dll Jotunn.dll; do
        path=$plugins/plugins/$name
        if [[ -f $path ]]; then
            printf '%s: %s (SHA-256 %s)\n' "$label" "$path" "$(hash_file "$path")"
        fi
    done
}
report_dlls 'Verified live DLL'

if [[ ${1:-} == --sync-only ]]; then exit 0; fi
export SteamAppId=${STEAM_APP_ID:-892970}
game_log=$plugins/LogOutput.log
previous_log_mtime=0
if [[ -f $game_log ]]; then previous_log_mtime=$(stat -c %Y -- "$game_log"); fi
report_game_exit() {
    local current_log_mtime
    report_dlls 'After game exit'
    if [[ -f $game_log ]]; then
        current_log_mtime=$(stat -c %Y -- "$game_log")
        printf 'BepInEx log: %s (written %s)\n' "$game_log" "$(date -u -r "$game_log" '+%Y-%m-%d %H:%M:%S UTC')"
        ((current_log_mtime > previous_log_mtime)) || printf 'Warning: This BepInEx log was not updated by the launched game.\n' >&2
        grep -E 'Loading \[(Jotunn|Equipment and Quick Slots|Adventure Backpacks) ' "$game_log" || true
    else
        printf 'Warning: No BepInEx log was created at %s\n' "$game_log" >&2
    fi
}
if [[ ${1:-} == --steam-wrapper ]]; then
    shift
    (($# > 0)) || { printf 'Steam did not pass the game command to the wrapper. Add %%command%% after the wrapper path.\n' >&2; exit 2; }
    printf 'Launching game command: %s\n' "$1"
    if "$@"; then status=0; else status=$?; fi
    report_game_exit
    exit "$status"
fi
[[ -x $GAME_EXECUTABLE ]] || { printf 'Game executable is missing or not executable: %s\n' "$GAME_EXECUTABLE" >&2; exit 1; }
cd "$(dirname -- "$GAME_EXECUTABLE")"
printf 'Launching game executable: %s\n' "$GAME_EXECUTABLE"
if "$GAME_EXECUTABLE" "$@"; then status=0; else status=$?; fi
report_game_exit
exit "$status"
