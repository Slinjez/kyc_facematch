<#
Builds the production package: dist\kyc-face-service-<version>.zip

    powershell -ExecutionPolicy Bypass -File .\build.ps1
    powershell -ExecutionPolicy Bypass -File .\build.ps1 -IncludeModel   # also bundles models\buffalo_l (+~300 MB) for servers without internet

The zip holds only the files listed below - never .env, .venv, input/output photos or logs.
#>
param(
    [switch]$IncludeModel,
    # Ship a ready .env: .env.example's settings with the API key from this folder's .env.
    # The zip then holds a secret - send it only to the person installing it.
    [switch]$IncludeEnv
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

$files = @(
    "app.py", "core.py", "facematch.py", "requirements.txt", ".env.example", "DEPLOY.md",
    "deploy/windows/install-service.ps1",
    "deploy/windows/face-service.xml",
    "deploy/linux/install.sh",
    "deploy/linux/face-service.service"
)

# Fail early on a syntax error rather than on the server.
& .\.venv\Scripts\python.exe -m py_compile app.py core.py facematch.py
if ($LASTEXITCODE -ne 0) { throw "py_compile failed." }

# WinSW hosts the Windows service. It is not committed (third-party binary): download
# WinSW-x64.exe v2.12.0 from https://github.com/winsw/winsw/releases/tag/v2.12.0 into deploy\windows\winsw\.
$winsw = "deploy/windows/winsw/WinSW-x64.exe"
if (-not (Test-Path $winsw)) { throw "$winsw is missing - download WinSW-x64.exe v2.12.0 into deploy\windows\winsw\ first." }
$files += $winsw

$version = (Get-Date -Format "yyyyMMdd") + "-" + (git rev-parse --short HEAD).Trim()
if (git status --porcelain -- $files) { $version += "-dirty" }   # built from uncommitted changes
if ($IncludeModel) { $version += "-with-model" }
if ($IncludeEnv) {
    $key = (Select-String -Path .env -Pattern '^FACE_SERVICE_API_KEY=(.+)$').Matches | Select-Object -First 1
    if (-not $key -or -not $key.Groups[1].Value.Trim()) { throw "-IncludeEnv: FACE_SERVICE_API_KEY is empty in .env." }
    # FACE_MODEL_DIR stays blank: the installer sets it to <install folder>\insightface.
    $packagedEnv = ((Get-Content .env.example) -replace '^FACE_SERVICE_API_KEY=.*$', "FACE_SERVICE_API_KEY=$($key.Groups[1].Value.Trim())") -join "`r`n"
    $version += "-with-env"
}

New-Item -ItemType Directory -Force dist | Out-Null
$zipPath = Join-Path $PSScriptRoot "dist\kyc-face-service-$version.zip"
if (Test-Path $zipPath) { Remove-Item $zipPath }

# System.IO.Compression rather than Compress-Archive: PowerShell 5.1 writes
# backslashes into entry names, which Linux unzip turns into odd file names.
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::Open($zipPath, "Create")
try {
    function Add-Entry([string]$source, [string]$entry, [bool]$unixText) {
        if ($unixText) {
            # Shell scripts and unit files must have LF line endings on Linux.
            $text = [IO.File]::ReadAllText($source) -replace "`r`n", "`n"
            $stream = $zip.CreateEntry($entry).Open()
            try { $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text); $stream.Write($bytes, 0, $bytes.Length) }
            finally { $stream.Dispose() }
        } else {
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $source, $entry) | Out-Null
        }
    }
    foreach ($f in $files) {
        Add-Entry (Join-Path $PSScriptRoot $f) "face-service/$f" ($f -like "deploy/linux/*")
    }
    if ($IncludeEnv) {
        $stream = $zip.CreateEntry("face-service/.env").Open()
        try { $bytes = [Text.UTF8Encoding]::new($false).GetBytes($packagedEnv + "`r`n"); $stream.Write($bytes, 0, $bytes.Length) }
        finally { $stream.Dispose() }
    }
    if ($IncludeModel) {
        $modelDir = Join-Path $env:USERPROFILE ".insightface\models\buffalo_l"
        if (-not (Test-Path $modelDir)) { throw "Model not found at $modelDir - run the service once to download it." }
        Get-ChildItem $modelDir -File | ForEach-Object {
            Add-Entry $_.FullName "face-service/insightface/models/buffalo_l/$($_.Name)" $false
        }
    }
} finally {
    $zip.Dispose()
}

$size = "{0:N1} MB" -f ((Get-Item $zipPath).Length / 1MB)
Write-Host "Built $zipPath ($size)" -ForegroundColor Green
