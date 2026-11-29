$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$Work = Join-Path $Root 'work'
$Project = [xml](Get-Content -Raw -LiteralPath (Join-Path $Root 'winui/VehicleStudio.csproj'))
$Version = [string]$Project.Project.PropertyGroup.Version
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Expected a major.minor.patch version.' }

& (Join-Path $Root 'Build-WinUI.ps1') -Publish
$App = Join-Path $Work 'winui/publish/VehicleStudio/release_win-x64'
foreach ($Required in @('VehicleStudio.exe', 'App.xbf', 'MainWindow.xbf', 'VehicleStudio.pri')) {
    if (!(Test-Path -LiteralPath (Join-Path $App $Required) -PathType Leaf)) {
        throw "The published WinUI application is missing $Required."
    }
}

$Dist = Join-Path $Work 'dist'
$null = New-Item -ItemType Directory -Force -Path $Dist
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Write-PackageZip([string]$Path, [hashtable]$Files) {
    $pending = Join-Path $Dist ([IO.Path]::GetRandomFileName())
    try {
        $archive = [IO.Compression.ZipFile]::Open($pending, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($name in $Files.Keys | Sort-Object) {
                $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                    $archive, $Files[$name], $name, [IO.Compression.CompressionLevel]::Optimal)
            }
        } finally { $archive.Dispose() }
        Move-Item -LiteralPath $pending -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $pending) { Remove-Item -LiteralPath $pending }
    }
}

$ViewerFiles = @{}
$RuntimeFiles = @{}
foreach ($Name in @('LICENSE', 'README.md', 'README.en.md', 'SHARE-CODE.md', 'winui/Assets/leonida-mark.png', 'project.godot', 'main.tscn',
    'preview-worker.tscn', 'Install-ViewerRuntime.ps1', 'Start-Viewer.cmd', 'Start-Viewer-Offline.cmd', 'Start-Viewer-Safe-Mode.cmd',
    'Start-Viewer-RayTracing.cmd', 'Update-Viewer.cmd', 'Update-Viewer.ps1', 'tools/.gdignore', 'tools/download-runtime.ps1',
    'tools/install-sixng.ps1', 'tools/install-rtx.ps1')) {
    $ViewerFiles.Add($Name, (Join-Path $Root $Name))
}
foreach ($Source in Get-ChildItem -LiteralPath (Join-Path $Root 'src') -File) {
    if ($Source.Extension -in @('.gd', '.gdshader', '.uid')) {
        $ViewerFiles.Add("src/$($Source.Name)", $Source.FullName)
    }
}
foreach ($File in Get-ChildItem -LiteralPath $App -Recurse -File) {
    if ($File.Extension -eq '.pdb') { continue }
    $Relative = $File.FullName.Substring($App.Length + 1).Replace('\', '/')
    if ($Relative -match '^(VehicleStudio\.|[^/]+\.xbf$|Assets/)') {
        $ViewerFiles.Add("app/$Relative", $File.FullName)
    } else {
        $RuntimeFiles.Add("app/$Relative", $File.FullName)
    }
}

$Modules = foreach ($Module in @(@{ name = 'viewer'; files = $ViewerFiles }, @{ name = 'windows-runtime'; files = $RuntimeFiles })) {
    $asset = "Leonida-Customs-$Version-$($Module.name).zip"
    $path = Join-Path $Dist $asset
    Write-PackageZip $path $Module.files
    $names = @($Module.files.Keys | Sort-Object)
    # Compare module contents independently of ZIP metadata.
    $content = foreach ($name in $names) {
        "$name $((Get-FileHash -LiteralPath $Module.files[$name]).Hash)"
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($content -join [char]10)))).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
    @{ name = $Module.name; asset = $asset; digest = $digest; sha256 = (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant(); files = $names }
}
$Manifest = Join-Path $Dist 'update-manifest.json'
@{ schema = 1; version = $Version; modules = @($Modules) } |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Manifest -Encoding ascii
$AllFiles = $ViewerFiles + $RuntimeFiles
$AllFiles.Add('update-manifest.json', $Manifest)
$Zip = Join-Path $Dist "Leonida-Customs-$Version-windows-x64.zip"
Write-PackageZip $Zip $AllFiles
$Hash = (Get-FileHash -LiteralPath $Zip).Hash.ToLowerInvariant()
Set-Content -LiteralPath "$Zip.sha256" -Encoding ascii -Value "$Hash  $([IO.Path]::GetFileName($Zip))"
Write-Output $Zip
