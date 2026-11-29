$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$Repository = 'https://github.com/lbyh0116/leonida-customs'
$ManifestName = 'update-manifest.json'
$LocalManifest = Join-Path $Root $ManifestName
$App = Join-Path $Root 'app/VehicleStudio.exe'

# Only files owned by the portable package may be replaced.
function Get-InstallPath([string]$Name) {
    if ($Name -notmatch '^(?:app/[a-z0-9._-]+(?:/[a-z0-9._-]+)*|src/[a-z0-9_]+\.(?:gd|gdshader|uid)(?:\.uid)?|winui/Assets/leonida-mark\.png|tools/(?:\.gdignore|download-runtime\.ps1|install-sixng\.ps1|install-rtx\.ps1)|(?:LICENSE|README(?:\.en)?\.md|SHARE-CODE\.md|project\.godot|main\.tscn|preview-worker\.tscn|Install-ViewerRuntime\.ps1|Start-Viewer(?:-Offline|-Safe-Mode|-RayTracing)?\.cmd|Update-Viewer\.(?:cmd|ps1)|update-manifest\.json))$' -or
        ($Name.Split('/') | Where-Object { $_ -in '.', '..' -or $_.EndsWith('.') -and $_ -ne '.gdignore' })) {
        throw "Unexpected update path: $Name"
    }
    $path = $Root
    foreach ($part in $Name.Split('/')) {
        $path = Join-Path $path $part
        $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "An update path is a symbolic link or junction: $path"
        }
    }
    return $path
}

function Read-UpdateManifest([string]$Path) {
    $manifest = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($manifest.schema -ne 1 -or $manifest.version -notmatch '^\d+\.\d+\.\d+$' -or
        @($manifest.modules).Count -ne 2) {
        throw 'The update manifest has an unsupported format.'
    }
    $seen = @{}
    foreach ($module in $manifest.modules) {
        if ($module.name -notin 'viewer', 'windows-runtime' -or
            $module.digest -notmatch '^[a-f0-9]{64}$' -or $module.sha256 -notmatch '^[a-f0-9]{64}$' -or
            $module.asset -ne "Leonida-Customs-$($manifest.version)-$($module.name).zip" -or !$module.files) {
            throw 'The update module is invalid.'
        }
        foreach ($name in $module.files) {
            if ($name -eq $ManifestName -or $seen.ContainsKey($name)) { throw "Duplicate update path: $name" }
            $null = Get-InstallPath $name
            $seen.Add($name, $true)
        }
    }
    if (@($manifest.modules.name | Select-Object -Unique).Count -ne 2 -or
        !$seen.ContainsKey('app/VehicleStudio.exe') -or !$seen.ContainsKey('project.godot')) {
        throw 'The update manifest is incomplete.'
    }
    return $manifest
}

function Test-ViewerRunning {
    foreach ($process in Get-Process -Name VehicleStudio -ErrorAction SilentlyContinue) {
        if ($process.Path -eq $App) { return $true }
    }
    return $false
}

if (!(Test-Path -LiteralPath $LocalManifest) -or !(Test-Path -LiteralPath $App)) {
    throw "Install a current portable release first. $Repository/releases/latest"
}
$stageRoot = Join-Path $Root 'work/updates'
$null = New-Item -ItemType Directory -Path $stageRoot -Force
$lock = [IO.File]::Open((Join-Path $stageRoot 'update.lock'), 'OpenOrCreate', 'Write', 'None')
try {
    $local = Read-UpdateManifest $LocalManifest
    . (Join-Path $Root 'tools/download-runtime.ps1')
    Write-Host "Checking GitHub for updates (installed $($local.version))..."
    $manifestPath = Join-Path $stageRoot $ManifestName
    $null = curl.exe --fail --location --silent --show-error --connect-timeout 15 --max-time 30 --retry 2 --retry-max-time 60 --output $manifestPath "$Repository/releases/latest/download/$ManifestName"
    if ($LASTEXITCODE) { throw "Could not check for updates. Try again or visit $Repository/releases/latest" }
    $latest = Read-UpdateManifest $manifestPath
    if ([version]$latest.version -le [version]$local.version) {
        Write-Host 'Leonida Customs is up to date.'
        return
    }

    $changed = @($latest.modules | Where-Object {
        $candidate = $_
        $installed = $local.modules | Where-Object name -eq $candidate.name
        $candidate.digest -ne $installed.digest -or
            ($candidate.files | Where-Object { !(Test-Path -LiteralPath (Get-InstallPath $_) -PathType Leaf) })
    })
    Write-Host "Available update: $($local.version) -> $($latest.version)"
    Write-Host "Modules to download: $($changed.name -join ', ')"
    if ((Read-Host 'Download and install? [y/N]') -notmatch '^y(?:es)?$') { return }

    $stage = Join-Path $stageRoot ([guid]::NewGuid().ToString('N'))
    $incoming = Join-Path $stage 'incoming'
    $backup = Join-Path $stage 'backup'
    $null = New-Item -ItemType Directory -Path $incoming,$backup
    $newFiles = @{}
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    foreach ($module in $changed) {
        $zip = Join-Path $stageRoot $module.asset
        Get-VerifiedRuntimeArchive -Name $module.name -Url "$Repository/releases/download/v$($latest.version)/$($module.asset)" -Archive $zip -Sha256 $module.sha256
        $entries = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $expected = @{}
            foreach ($name in $module.files) { $expected.Add($name, $true) }
            foreach ($entry in $entries.Entries) {
                $name = $entry.FullName
                if (!$expected.ContainsKey($name)) { throw "Unexpected file in $($module.name): $name" }
                $expected.Remove($name)
                $file = Join-Path $incoming $name
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $file)
                $newFiles.Add($name, $file)
            }
            if ($expected.Count) { throw "Missing files in $($module.name)." }
        } finally { $entries.Dispose() }
    }

    while (Test-ViewerRunning) {
        if ((Read-Host 'Close Leonida Customs, then press Enter to install. Type Q to cancel') -match '^q$') { return }
    }

    $latestFiles = @{}
    foreach ($module in $latest.modules) {
        foreach ($name in $module.files) { $latestFiles.Add($name, $true) }
    }
    $operations = [Collections.Generic.List[object]]::new()
    try {
        $removed = @($local.modules | ForEach-Object { $_.files } | Where-Object { !$latestFiles.ContainsKey($_) })
        $newFiles.Add($ManifestName, $manifestPath)
        $paths = @($removed) + @($newFiles.Keys | Where-Object { $_ -ne $ManifestName }) + @($ManifestName)
        foreach ($name in $paths) {
            $destination = Get-InstallPath $name
            $saved = Join-Path $backup $name
            $existed = Test-Path -LiteralPath $destination -PathType Leaf
            if ($existed) {
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $saved) -Force
                if ($newFiles.ContainsKey($name)) {
                    [IO.File]::Replace($newFiles[$name], $destination, $saved)
                } else {
                    [IO.File]::Move($destination, $saved)
                }
            } elseif ($newFiles.ContainsKey($name)) {
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force
                [IO.File]::Move($newFiles[$name], $destination)
            } else {
                continue
            }
            $operations.Add(@{ destination = $destination; saved = $saved; existed = $existed })
        }
    } catch {
        $failure = $_
        for ($i = $operations.Count - 1; $i -ge 0; $i--) {
            $operation = $operations[$i]
            if ($operation.existed) {
                Copy-Item -LiteralPath $operation.saved -Destination $operation.destination -Force -ErrorAction Continue
            } elseif (Test-Path -LiteralPath $operation.destination -PathType Leaf) {
                Remove-Item -LiteralPath $operation.destination -ErrorAction Continue
            }
        }
        throw "Update failed. Backup files are in $backup. $failure"
    }
    # Staging and archives are disposable after a successful update.
    $resolvedStage = (Resolve-Path -LiteralPath $stage).ProviderPath
    if ((Split-Path -Parent $resolvedStage) -eq (Resolve-Path -LiteralPath $stageRoot).ProviderPath) {
        Remove-Item -LiteralPath $resolvedStage -Recurse -Force -ErrorAction SilentlyContinue
    }
    foreach ($module in $changed) {
        Remove-Item -LiteralPath (Join-Path $stageRoot $module.asset) -ErrorAction SilentlyContinue
    }
    Write-Host "Installed Leonida Customs $($latest.version)."
    if ((Read-Host 'Start Leonida Customs now? [y/N]') -match '^y(?:es)?$') {
        & (Join-Path $Root 'Start-Viewer.cmd')
    }
} finally {
    $lock.Dispose()
}
