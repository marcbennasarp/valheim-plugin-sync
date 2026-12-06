[CmdletBinding()]
param(
    [switch]$SyncOnly,
    [string]$ConfigPath
)
$ErrorActionPreference = 'Stop'
if (Get-Process -Name 'valheim' -ErrorAction SilentlyContinue) {
    throw 'Close all Valheim processes before synchronizing plugins. A running game keeps previously loaded mod versions in memory.'
}

# $PSScriptRoot is set when PowerShell executes a script file, but is empty in
# an interactive command or when parts of this script are pasted into a shell.
# Resolve the script directory once and use it for all files stored beside the
# launcher. The current directory is a final fallback for interactive use.
$scriptDirectory = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDirectory)) {
    $scriptFile = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($scriptFile)) {
        $scriptFile = $MyInvocation.MyCommand.Path
    }
    if (-not [string]::IsNullOrWhiteSpace($scriptFile)) {
        $scriptDirectory = [IO.Path]::GetDirectoryName($scriptFile)
    }
}
if ([string]::IsNullOrWhiteSpace($scriptDirectory)) {
    $scriptDirectory = (Get-Location).Path
}
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $scriptDirectory 'client-config.psd1'
}

function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Get-SafeRelativePath([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value) -or [IO.Path]::IsPathRooted($Value) -or $Value.Contains('..') -or $Value.Contains(':') -or $Value.Contains('\\') -or $Value.Contains([char]0)) {
        throw "Unsafe path in manifest: $Value"
    }
    $Value.Replace('/', [IO.Path]::DirectorySeparatorChar)
}
function Invoke-Download([string]$Url, [string]$Path, [long]$MaximumBytes) {
    Invoke-WebRequest -Uri $Url -OutFile $Path -MaximumRedirection 5
    if ((Get-Item -LiteralPath $Path).Length -gt $MaximumBytes) {
        Remove-Item -LiteralPath $Path -Force
        throw 'Download exceeds the size limit'
    }
}
function Invoke-DownloadResumable([string]$Url, [string]$Path, [long]$TotalBytes, [string]$Activity) {
    $buffer = New-Object byte[] (1024 * 1024)
    $attempt = 0
    while ($true) {
        $start = if (Test-Path -LiteralPath $Path) { (Get-Item -LiteralPath $Path).Length } else { 0L }
        if ($start -ge $TotalBytes) { break }
        $attempt++
        $percent = [Math]::Min(100, [int][Math]::Floor((100.0 * $start) / $TotalBytes))
        $status = "Descargando: {0:N1} MiB de {1:N1} MiB ({2}%)" -f ($start / 1MB), ($TotalBytes / 1MB), $percent
        Write-Progress -Id 1 -Activity $Activity -Status $status -PercentComplete $percent
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'GET'
        if ($start -gt 0) { $request.AddRange([int]$start) }
        $request.Timeout = 120000
        $request.ReadWriteTimeout = 120000
        $response = $null
        $inputStream = $null
        $outputStream = $null
        try {
            $response = $request.GetResponse()
            $expectedStatus = if ($start -gt 0) { 206 } else { 200 }
            if ([int]$response.StatusCode -ne $expectedStatus) { throw "Download returned HTTP $([int]$response.StatusCode), expected $expectedStatus." }
            if ($start -gt 0 -and [string]$response.Headers['Content-Range'] -notmatch "^bytes $start-\d+/$TotalBytes$") { throw 'Resume response Content-Range does not match the requested offset.' }
            if ($response.ContentLength -ge 0 -and ($start + $response.ContentLength) -gt $TotalBytes) { throw 'Download exceeds the expected size.' }
            $inputStream = $response.GetResponseStream()
            $fileMode = if ($start -gt 0) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
            $outputStream = [IO.File]::Open($Path, $fileMode, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $received = $start
            while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $received += $read
                if ($received -gt $TotalBytes) { throw 'Download exceeds the expected size.' }
                $outputStream.Write($buffer, 0, $read)
                $percent = [Math]::Min(100, [int][Math]::Floor((100.0 * $received) / $TotalBytes))
                $status = "Descargando: {0:N1} MiB de {1:N1} MiB ({2}%)" -f ($received / 1MB), ($TotalBytes / 1MB), $percent
                Write-Progress -Id 1 -Activity $Activity -Status $status -PercentComplete $percent
            }
            $outputStream.Flush()
            if ($received -eq $TotalBytes) { return }
            throw "Download was interrupted: expected $TotalBytes bytes, received $received."
        } catch {
            if ($attempt -ge 5) { throw "Download failed after $attempt attempts: $($_.Exception.Message)" }
            Start-Sleep -Seconds ([Math]::Min($attempt, 5))
        } finally {
            if ($outputStream) { $outputStream.Dispose() }
            if ($inputStream) { $inputStream.Dispose() }
            if ($response) { $response.Close() }
        }
    }
    if (-not (Test-Path -LiteralPath $Path) -or (Get-Item -LiteralPath $Path).Length -ne $TotalBytes) { throw 'Resumed download has an unexpected length.' }
}
$config = Import-PowerShellDataFile -Path $ConfigPath
$baseUrl = [string]$config.BaseUrl
if ($baseUrl -notmatch '^https?://') {
    throw 'Set BaseUrl to an HTTP or HTTPS URL.'
}
if ([string]::IsNullOrWhiteSpace([string]$config.PluginsPath)) {
    throw 'Set PluginsPath to the BepInEx/plugins directory for the profile you use.'
}
$pluginsPath = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$config.PluginsPath))
$plugins = Split-Path -Parent $pluginsPath
Write-Host "BepInEx plugins directory from client-config.psd1: $plugins"
$statePath = Join-Path $scriptDirectory '.valheim-sync-state.json'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot | Out-Null
try {
    $manifestPath = Join-Path $tempRoot 'manifest.json'
    $manifestUrl = "$($baseUrl.TrimEnd('/'))/manifest.json?nonce=$([Guid]::NewGuid().ToString('N'))"
    Invoke-Download $manifestUrl $manifestPath 2097152
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($manifest.schema -ne 2) { throw 'Unsupported live manifest schema. Update ValheimSync.ps1.' }
    if ($manifest.channel -ne 'live' -or $manifest.files.Count -lt 1 -or $manifest.files.Count -gt 4000) { throw 'Invalid live manifest.' }
    if ([string]$manifest.bundle.sha256 -notmatch '^[a-f0-9]{64}$' -or [long]$manifest.bundle.bytes -le 0 -or [long]$manifest.bundle.bytes -gt 536870912) { throw 'Invalid bundle metadata.' }
    $revision = [string]$manifest.revision
    if ([string]::IsNullOrWhiteSpace($revision)) { $revision = [string]$manifest.bundle.sha256 }
    if ($revision -notmatch '^[a-f0-9]{64}$' -or $revision -ne [string]$manifest.bundle.sha256) { throw 'Invalid live revision.' }
    Write-Host "Live feed: $($baseUrl.TrimEnd('/')) (revision $revision)"
    if ($manifest.channel -eq 'live' -and [string]$manifest.bundle.filename -ne "plugins-$revision.zip") { throw 'Live bundle filename does not match its revision.' }
    $allMatch = $true
    $expected = @{}
    foreach ($file in $manifest.files) {
        $relative = Get-SafeRelativePath ([string]$file.path)
        if ([string]$file.sha256 -notmatch '^[a-f0-9]{64}$' -or $expected.ContainsKey($relative)) { throw "Invalid or duplicate manifest file: $relative" }
        $expected[$relative] = [string]$file.sha256
        $target = Join-Path $plugins $relative
        if (-not (Test-Path -LiteralPath $target -PathType Leaf) -or (Get-Sha256 $target) -ne [string]$file.sha256) { $allMatch = $false }
    }
    $managed = @{}
    $managedPaths = @($manifest.managed_paths)
    if ($managedPaths.Count -eq 0) { $managedPaths = @($expected.Keys) }
    if ($managedPaths.Count -gt 8000) { throw 'Manifest managed path list is too large.' }
    foreach ($path in $managedPaths) { $managed[(Get-SafeRelativePath ([string]$path))] = $true }
    foreach ($path in $expected.Keys) { if (-not $managed.ContainsKey($path)) { throw "Manifest omits an active managed path: $path" } }
    $stale = @($managed.Keys | Where-Object { ($_ -like 'plugins\*' -or $_ -like 'patchers\*') -and -not $expected.ContainsKey($_) })
    foreach ($folder in @('plugins', 'patchers')) {
        $directory = Join-Path $plugins $folder
        if (Test-Path -LiteralPath $directory -PathType Container) {
            foreach ($entry in @(Get-ChildItem -LiteralPath $directory -File -Recurse)) {
                $relative = $entry.FullName.Substring($plugins.Length + 1)
                if (-not $expected.ContainsKey($relative)) { $stale += $relative }
            }
        }
    }
    $stale = @($stale | Sort-Object -Unique)
    $staleExists = $false
    foreach ($relative in $stale) { if (Test-Path -LiteralPath (Join-Path $plugins $relative)) { $staleExists = $true } }
    if ($allMatch -and -not $staleExists) {
        @{ revision = $revision } | ConvertTo-Json | Set-Content -LiteralPath ($statePath + '.tmp') -Encoding UTF8
        Move-Item -LiteralPath ($statePath + '.tmp') -Destination $statePath -Force
        Write-Host "Plugins already match the live server files in: $plugins"
    } else {
        $bundleName = [IO.Path]::GetFileName([string]$manifest.bundle.filename)
        if ($bundleName -ne [string]$manifest.bundle.filename -or $bundleName -notmatch '^plugins-([a-f0-9]{64}|[1-9][0-9]*)\.zip$') { throw 'Unsafe bundle filename in manifest.' }
        $downloadCache = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ValheimPluginSync'
        New-Item -ItemType Directory -Path $downloadCache -Force | Out-Null
        $archive = Join-Path $downloadCache "$bundleName.part"
        $expectedBundleHash = [string]$manifest.bundle.sha256
        $expectedBundleBytes = [long]$manifest.bundle.bytes
        $bundleUrl = "$($baseUrl.TrimEnd('/'))/$bundleName"
        $progressActivity = 'Sincronizando mods de Valheim'
        try {
            if ((Test-Path -LiteralPath $archive) -and (Get-Item -LiteralPath $archive).Length -gt $expectedBundleBytes) { Remove-Item -LiteralPath $archive -Force }
            Write-Progress -Id 1 -Activity $progressActivity -Status ("Descargando: {0:N1} MiB de {1:N1} MiB (0%)" -f 0, ($expectedBundleBytes / 1MB)) -PercentComplete 0
            Invoke-DownloadResumable $bundleUrl $archive $expectedBundleBytes $progressActivity
            Write-Progress -Id 1 -Activity $progressActivity -Status 'Descarga completa; verificando SHA-256...' -PercentComplete 100
            $actualBundleBytes = (Get-Item -LiteralPath $archive).Length
            $actualBundleHash = Get-Sha256 $archive
            if ($actualBundleBytes -ne $expectedBundleBytes -or $actualBundleHash -ne $expectedBundleHash) {
                Remove-Item -LiteralPath $archive -Force
                throw ("Bundle verification failed. Expected {0} bytes / SHA-256 {1}; received {2} bytes / SHA-256 {3}." -f $expectedBundleBytes, $expectedBundleHash, $actualBundleBytes, $actualBundleHash)
            }
            $verifiedArchive = Join-Path $tempRoot $bundleName
            Move-Item -LiteralPath $archive -Destination $verifiedArchive -Force
            $archive = $verifiedArchive
        } finally {
            Write-Progress -Id 1 -Activity $progressActivity -Completed
        }
        $extract = Join-Path $tempRoot 'extracted'
        Expand-Archive -LiteralPath $archive -DestinationPath $extract
        $expected = @{}
        foreach ($file in $manifest.files) {
            $relative = Get-SafeRelativePath ([string]$file.path)
            if ([string]$file.sha256 -notmatch '^[a-f0-9]{64}$') { throw "Invalid file checksum: $relative" }
            if ($expected.ContainsKey($relative)) { throw "Duplicate file in manifest: $relative" }
            $expected[$relative] = [string]$file.sha256
        }
        $actual = @(Get-ChildItem -LiteralPath $extract -File -Recurse)
        if ($actual.Count -ne $expected.Count) { throw 'Bundle file count does not match the manifest.' }
        $expandedBytes = ($actual | Measure-Object -Property Length -Sum).Sum
        if ($expandedBytes -gt 1073741824) { throw 'Expanded bundle exceeds the size limit.' }
        foreach ($entry in $actual) {
            $relative = $entry.FullName.Substring($extract.Length + 1)
            if (-not $expected.ContainsKey($relative) -or (Get-Sha256 $entry.FullName) -ne $expected[$relative]) { throw "Unexpected file or checksum mismatch: $relative" }
        }
        $backup = Join-Path $tempRoot 'backup'
        New-Item -ItemType Directory -Path $backup | Out-Null
        New-Item -ItemType Directory -Path $plugins -Force | Out-Null
        $changed = [Collections.Generic.List[string]]::new()
        try {
            foreach ($relative in $expected.Keys) {
                $target = Join-Path $plugins $relative
                if ((Test-Path -LiteralPath $target -PathType Leaf) -and (Get-Sha256 $target) -eq $expected[$relative]) { continue }
                $source = Join-Path $extract $relative
                New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    $saved = Join-Path $backup $relative
                    New-Item -ItemType Directory -Path (Split-Path -Parent $saved) -Force | Out-Null
                    Copy-Item -LiteralPath $target -Destination $saved
                }
                $changed.Add($relative)
                Copy-Item -LiteralPath $source -Destination ($target + '.valheimsync-new') -Force
                Move-Item -LiteralPath ($target + '.valheimsync-new') -Destination $target -Force
                if ((Get-Sha256 $target) -ne $expected[$relative]) { throw "Installed file failed checksum verification: $relative" }
            }
            $stateTemp = $statePath + '.tmp'
            foreach ($relative in $stale) {
                $target = Join-Path $plugins $relative
                if (-not (Test-Path -LiteralPath $target)) { continue }
                if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { throw "Obsolete managed path is not a regular file: $relative" }
                $saved = Join-Path $backup $relative
                New-Item -ItemType Directory -Path (Split-Path -Parent $saved) -Force | Out-Null
                Copy-Item -LiteralPath $target -Destination $saved
                $changed.Add($relative)
                Remove-Item -LiteralPath $target -Force
            }
            @{ revision = $revision } | ConvertTo-Json | Set-Content -LiteralPath $stateTemp -Encoding UTF8
            Move-Item -LiteralPath $stateTemp -Destination $statePath -Force
        } catch {
            for ($i = $changed.Count - 1; $i -ge 0; $i--) {
                $relative = $changed[$i]
                $saved = Join-Path $backup $relative
                $target = Join-Path $plugins $relative
                if (Test-Path -LiteralPath $saved -PathType Leaf) {
                    New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                    Copy-Item -LiteralPath $saved -Destination $target -Force
                } elseif (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
                Remove-Item -LiteralPath ($target + '.valheimsync-new') -Force -ErrorAction SilentlyContinue
            }
            throw
        }
        Write-Host "Synced $($expected.Count) live files into: $plugins"
    }
    foreach ($dllName in @('EquipmentAndQuickSlots.dll', 'AdventureBackpacks.dll')) {
        $expectedPath = Get-SafeRelativePath "plugins/$dllName"
        if (-not $expected.ContainsKey($expectedPath)) { continue }
        $copies = @(Get-ChildItem -LiteralPath $plugins -File -Recurse -Filter $dllName -ErrorAction SilentlyContinue)
        foreach ($copy in $copies) {
            $relativePath = Get-SafeRelativePath ($copy.FullName.Substring($plugins.Length).TrimStart([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)))
            $actualHash = Get-Sha256 $copy.FullName
            if ($relativePath -eq $expectedPath -and $actualHash -eq $expected[$expectedPath]) {
                Write-Host "Verified live DLL: $($copy.FullName) (SHA-256 $actualHash)"
            } elseif ($relativePath -ne $expectedPath) {
                Write-Warning "Additional copy may override the live DLL: $($copy.FullName) (SHA-256 $actualHash)"
            } else {
                Write-Warning "DLL does not match the live manifest: $($copy.FullName) (SHA-256 $actualHash)"
            }
        }
    }
    $pluginMetadataCache = Join-Path $plugins 'cache\chainloader_typeloader.dat'
    if (Test-Path -LiteralPath $pluginMetadataCache) {
        Remove-Item -LiteralPath $pluginMetadataCache -Force
        Write-Host "Cleared BepInEx plugin metadata cache: $pluginMetadataCache"
    }
    if ($SyncOnly) { exit 0 }
    $game = [string]$config.GameExecutable
    if ([string]::IsNullOrWhiteSpace($game)) {
        $steam = Get-ItemPropertyValue -Path 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction SilentlyContinue
        if ($steam) { $game = Join-Path $steam 'steamapps\common\Valheim\valheim.exe' }
    }
    if (-not (Test-Path -LiteralPath $game -PathType Leaf)) { throw 'Set GameExecutable in client-config.psd1 to valheim.exe.' }
    $gameBepInEx = Join-Path (Split-Path -Parent $game) 'BepInEx'
    Write-Host "Launching game executable: $game"
    if (-not [string]::Equals($plugins.TrimEnd([IO.Path]::DirectorySeparatorChar), $gameBepInEx.TrimEnd([IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase)) {
        Write-Warning "The synchronized BepInEx directory differs from the game directory: $gameBepInEx"
    }
    $env:SteamAppId = [string]$config.SteamAppId
    $gameLogPath = Join-Path $plugins 'LogOutput.log'
    $previousLogWrite = if (Test-Path -LiteralPath $gameLogPath -PathType Leaf) { (Get-Item -LiteralPath $gameLogPath).LastWriteTimeUtc } else { [DateTime]::MinValue }
    $gameProcess = Start-Process -FilePath $game -WorkingDirectory (Split-Path -Parent $game) -PassThru -Wait
    foreach ($dllName in @('EquipmentAndQuickSlots.dll', 'AdventureBackpacks.dll', 'Jotunn.dll')) {
        $dllPath = Join-Path $plugins "plugins\$dllName"
        if (Test-Path -LiteralPath $dllPath -PathType Leaf) {
            Write-Host "After game exit: $dllPath (SHA-256 $(Get-Sha256 $dllPath))"
        }
    }
    if (Test-Path -LiteralPath $gameLogPath -PathType Leaf) {
        $gameLogWrite = (Get-Item -LiteralPath $gameLogPath).LastWriteTimeUtc
        Write-Host "BepInEx log: $gameLogPath (written $($gameLogWrite.ToString('u')))"
        if ($gameLogWrite -le $previousLogWrite) { Write-Warning 'This BepInEx log was not updated by the launched game.' }
        Select-String -LiteralPath $gameLogPath -Pattern 'Loading \[(Jotunn|Equipment and Quick Slots|Adventure Backpacks)' | ForEach-Object { Write-Host $_.Line }
    } else {
        Write-Warning "No BepInEx log was created at $gameLogPath"
    }
    exit $gameProcess.ExitCode
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
