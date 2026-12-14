<#
Installs or updates the KYC face-service on a Windows server as the Windows
service "face-service" (display name "KYC face-service"), running as LocalSystem.
The service is hosted by WinSW (deploy\windows\winsw\WinSW-x64.exe, v2.12.0).

Run once, in PowerShell as administrator, from the extracted package:

    powershell -ExecutionPolicy Bypass -File .\deploy\windows\install-service.ps1
    powershell -ExecutionPolicy Bypass -File .\deploy\windows\install-service.ps1 -InstallDir D:\face-service -Python "C:\Python314\python.exe"

It finds Python 3.14 (64-bit) by itself; -Python is only needed to pick a specific one.

After that, manage it like any Windows service (Start-Service / Stop-Service /
Restart-Service face-service, or services.msc). Run this script again only to
install a new version: it keeps .env, the venv and the model folder, and
reinstalls packages only when requirements.txt changed.
#>
param(
    [string]$InstallDir = "D:\face-service",
    # Blank: find Python 3.14 (64-bit) through the py launcher and the usual install folders.
    [string]$Python = "",
    [string]$WinSW = (Join-Path $PSScriptRoot "winsw\WinSW-x64.exe")
)

$ErrorActionPreference = "Stop"
$ServiceName = "face-service"
$OldTaskName = "KYC face-service"   # earlier versions ran as a scheduled task

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this from PowerShell opened as administrator."
}
function Test-Python314([string]$exe) {
    if (-not $exe -or -not (Test-Path $exe)) { return $false }
    # No quotes inside the code: Windows PowerShell mangles them when calling programs.
    $ok = & $exe -c "import sys; print(sys.version_info[:2] == (3, 14) and sys.maxsize > 2**32)" 2>$null
    return $ok -eq "True"
}
if ($Python) {
    if (-not (Test-Python314 $Python)) { throw "$Python is not a 64-bit Python 3.14." }
} else {
    $candidates = @(
        "$env:ProgramFiles\Python314\python.exe",
        "C:\Python314\python.exe",
        "$env:LOCALAPPDATA\Programs\Python\Python314\python.exe"
    )
    if (Get-Command py -ErrorAction SilentlyContinue) {
        $candidates = @((& py -3.14 -c "import sys; print(sys.executable)" 2>$null)) + $candidates
    }
    $candidates += @(Get-Command python.exe -All -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
    $Python = $candidates | Where-Object { Test-Python314 $_ } | Select-Object -First 1
    if (-not $Python) {
        throw "Python 3.14 (64-bit) not found. Install it from python.org (Customize installation > Install for all users), or pass -Python <path to python.exe>."
    }
}
if ($Python -like "$env:USERPROFILE\*") {
    Write-Warning "Using $Python, which is installed for this user only. The service keeps working, but it breaks if this user profile is removed - prefer Python installed for all users."
}
Write-Host "Using Python at $Python"
if (-not (Test-Path $WinSW)) {
    throw "WinSW not found at $WinSW. Download WinSW-x64.exe v2.12.0 from https://github.com/winsw/winsw/releases/tag/v2.12.0 and put it there (or pass -WinSW <path>)."
}

$PackageDir = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
$serviceExe = Join-Path $InstallDir "$ServiceName.exe"

# 1. Stop whatever is running the service now, so its files can be replaced.
$service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($service -and $service.Status -ne "Stopped") {
    Write-Host "Stopping service '$ServiceName'..."
    Stop-Service -Name $ServiceName -Force
}
if (Get-ScheduledTask -TaskName $OldTaskName -ErrorAction SilentlyContinue) {
    Write-Host "Removing the old scheduled task '$OldTaskName' (replaced by the Windows service)..."
    Stop-ScheduledTask -TaskName $OldTaskName
    Unregister-ScheduledTask -TaskName $OldTaskName -Confirm:$false
}
# Any copy still running - the old task's, or one started by hand - would hold the port.
$envFile = Join-Path $InstallDir ".env"
$port = if (Test-Path $envFile) { (Select-String -Path $envFile -Pattern '^FACE_SERVICE_PORT=(\d+)').Matches | Select-Object -First 1 }
$port = if ($port) { [int]$port.Groups[1].Value } else { 8100 }
$holders = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)
$holders += Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -like "*$InstallDir\app.py*" } | Select-Object -ExpandProperty ProcessId
foreach ($id in ($holders | Sort-Object -Unique)) {
    $proc = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($proc -and $proc.ProcessName -eq "python") {
        Write-Host "Stopping python.exe (PID $id) that holds port $port"
        Stop-Process -Id $id -Force
    } elseif ($proc) {
        throw "Port $port is used by $($proc.ProcessName) (PID $id), not the face-service. Free the port or set FACE_SERVICE_PORT in .env."
    }
}

# 2. Copy the code (never overwrites .env, .venv or the model folder).
New-Item -ItemType Directory -Force $InstallDir | Out-Null
if ($PackageDir -ne $InstallDir) {
    Write-Host "Copying code to $InstallDir..."
    foreach ($item in @("app.py", "core.py", "facematch.py", "requirements.txt", ".env.example", "DEPLOY.md", "deploy")) {
        Copy-Item (Join-Path $PackageDir $item) $InstallDir -Recurse -Force
    }
    # Model bundled in the package (build.ps1 -IncludeModel), for servers without internet.
    $bundledModel = Join-Path $PackageDir "insightface"
    if (Test-Path $bundledModel) { Copy-Item $bundledModel $InstallDir -Recurse -Force }
}
foreach ($dir in @("input", "output", "logs")) { New-Item -ItemType Directory -Force (Join-Path $InstallDir $dir) | Out-Null }

# 3. Virtual environment and packages - pip runs only when requirements.txt changed.
$venvPython = Join-Path $InstallDir ".venv\Scripts\python.exe"
if (-not (Test-Path $venvPython)) {
    Write-Host "Creating virtual environment..."
    & $Python -m venv (Join-Path $InstallDir ".venv")
    if ($LASTEXITCODE -ne 0) { throw "python -m venv failed." }
}
$requirements = Join-Path $InstallDir "requirements.txt"
$stamp = Join-Path $InstallDir ".venv\requirements.sha256"
$reqHash = (Get-FileHash $requirements -Algorithm SHA256).Hash
if ((Test-Path $stamp) -and ((Get-Content $stamp -Raw).Trim() -eq $reqHash)) {
    Write-Host "Packages are up to date."
} else {
    Write-Host "Installing packages (several minutes on first install)..."
    & $venvPython -m pip install --upgrade pip --quiet
    & $venvPython -m pip install -r $requirements
    if ($LASTEXITCODE -ne 0) { throw "pip install failed - see the output above." }
    Set-Content -Path $stamp -Value $reqHash -Encoding ascii
}

# 4. Configuration. A .env shipped in the package (build.ps1 -IncludeEnv) is used when
# this server has none yet, or has one without an API key; otherwise .env is kept.
$keyPattern = '^FACE_SERVICE_API_KEY=\s*\S'
$packageEnv = Join-Path $PackageDir ".env"
$hasKey = (Test-Path $envFile) -and (Select-String -Path $envFile -Pattern $keyPattern -Quiet)
if ($packageEnv -ne $envFile -and (Test-Path $packageEnv) -and -not $hasKey) {
    Copy-Item $packageEnv $envFile -Force
    Write-Host "Using the .env from the package."
} elseif (-not (Test-Path $envFile)) {
    Copy-Item (Join-Path $InstallDir ".env.example") $envFile
    Write-Host "Created $envFile from .env.example."
}
# The model folder belongs to this install, whatever the .env came with.
$modelDir = Join-Path $InstallDir "insightface"
$envLines = Get-Content $envFile
if (-not ($envLines -match '^FACE_MODEL_DIR=\s*\S')) {
    $envLines = @($envLines | Where-Object { $_ -notmatch '^FACE_MODEL_DIR=' }) + "FACE_MODEL_DIR=$modelDir"
    Set-Content -Path $envFile -Value $envLines -Encoding utf8
    Write-Host "Set FACE_MODEL_DIR=$modelDir in $envFile."
}
# Only administrators and SYSTEM may read .env - it holds the API key.
icacls $envFile /inheritance:r /grant:r "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null

$apiKey = (Select-String -Path $envFile -Pattern '^FACE_SERVICE_API_KEY=(.+)$').Matches | Select-Object -First 1
if (-not $apiKey -or -not $apiKey.Groups[1].Value.Trim()) {
    Write-Warning "FACE_SERVICE_API_KEY is empty in $envFile."
    Write-Warning "Set it to the same value as FACE_SERVICE_API_KEY in the KYC app's .env, then run this script again."
    notepad $envFile
    exit 1
}

# 5. Windows service (WinSW reads face-service.xml from next to face-service.exe).
Copy-Item $WinSW $serviceExe -Force
Copy-Item (Join-Path $InstallDir "deploy\windows\face-service.xml") (Join-Path $InstallDir "$ServiceName.xml") -Force
if (-not $service) {
    Write-Host "Installing Windows service '$ServiceName'..."
    & $serviceExe install
    if ($LASTEXITCODE -ne 0) { throw "WinSW install failed." }
}
Start-Service -Name $ServiceName
Write-Host "Service '$ServiceName' started. Waiting for the model to load..."

# 6. Health check. The first start downloads the model (326 MB), so allow a few minutes.
$errLog = Join-Path $InstallDir "logs\$ServiceName.err.log"
$outLog = Join-Path $InstallDir "logs\$ServiceName.out.log"
$deadline = (Get-Date).AddMinutes(10)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5
    try {
        $health = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 5
        Write-Host "face-service is up: $($health.status) ($($health.model)) on port $port." -ForegroundColor Green
        exit 0
    } catch { }
}
Write-Warning "No answer from http://127.0.0.1:$port/health after 10 minutes."
Write-Warning "The service is still running in the background - do NOT run this script again. Check the logs:"
foreach ($log in @($errLog, $outLog)) {
    if (Test-Path $log) { Write-Host "--- $log"; Get-Content $log -Tail 20 }
}
exit 1
