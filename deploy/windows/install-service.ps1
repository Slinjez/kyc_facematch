<#
Installs or updates the KYC face-service on a Windows server and runs it as a
startup scheduled task ("KYC face-service") under SYSTEM.

Run in PowerShell as administrator, from the extracted package:

    powershell -ExecutionPolicy Bypass -File .\deploy\windows\install-service.ps1
    powershell -ExecutionPolicy Bypass -File .\deploy\windows\install-service.ps1 -InstallDir D:\face-service -Python "C:\Program Files\Python314\python.exe"

Safe to re-run for an update: it keeps .env, the venv and the model folder,
replaces the code, reinstalls packages and restarts the task.
#>
param(
    [string]$InstallDir = "D:\face-service",
    [string]$Python = "C:\Program Files\Python314\python.exe",
    [string]$TaskName = "KYC face-service"
)

$ErrorActionPreference = "Stop"

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this from PowerShell opened as administrator."
}
if (-not (Test-Path $Python)) {
    throw "Python not found at $Python. Install Python 3.14 (64-bit, for all users) or pass -Python <path to python.exe>."
}

$PackageDir = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$InstallDir = [IO.Path]::GetFullPath($InstallDir)

# 1. Stop the running service so its files can be replaced.
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
    Write-Host "Stopping task '$TaskName'..."
    Stop-ScheduledTask -TaskName $TaskName
    Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
        Where-Object { $_.CommandLine -like "*$InstallDir\app.py*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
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
foreach ($dir in @("input", "output")) { New-Item -ItemType Directory -Force (Join-Path $InstallDir $dir) | Out-Null }

# 3. Virtual environment and packages.
$venvPython = Join-Path $InstallDir ".venv\Scripts\python.exe"
if (-not (Test-Path $venvPython)) {
    Write-Host "Creating virtual environment..."
    & $Python -m venv (Join-Path $InstallDir ".venv")
    if ($LASTEXITCODE -ne 0) { throw "python -m venv failed." }
}
Write-Host "Installing packages (several minutes on first install)..."
& $venvPython -m pip install --upgrade pip --quiet
& $venvPython -m pip install -r (Join-Path $InstallDir "requirements.txt")
if ($LASTEXITCODE -ne 0) { throw "pip install failed - see the output above." }

# 4. Configuration.
$envFile = Join-Path $InstallDir ".env"
if (-not (Test-Path $envFile)) {
    $modelDir = Join-Path $InstallDir "insightface"
    (Get-Content (Join-Path $InstallDir ".env.example")) -replace '^FACE_MODEL_DIR=.*$', "FACE_MODEL_DIR=$modelDir" |
        Set-Content -Encoding utf8 $envFile
    Write-Host "Created $envFile (FACE_MODEL_DIR=$modelDir)."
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

# 5. Startup task (re-registered every run so its paths always match this install).
if ($task) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
$log = Join-Path $InstallDir "service.log"
$action   = New-ScheduledTaskAction -Execute "cmd.exe" `
    -Argument "/c `"`"$venvPython`" `"$InstallDir\app.py`" >> `"$log`" 2>&1`"" -WorkingDirectory $InstallDir
$trigger  = New-ScheduledTaskTrigger -AtStartup
# ExecutionTimeLimit 0: by default Windows kills scheduled tasks after 3 days.
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
    -User "SYSTEM" -RunLevel Highest | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "Task '$TaskName' started. Waiting for the model to load..."

# 6. Health check. The first start downloads the model (326 MB), so allow a few minutes.
$port = ((Select-String -Path $envFile -Pattern '^FACE_SERVICE_PORT=(\d+)').Matches | Select-Object -First 1)
$port = if ($port) { $port.Groups[1].Value } else { "8100" }
$deadline = (Get-Date).AddMinutes(10)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5
    try {
        $health = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 5
        Write-Host "face-service is up: $($health.status) ($($health.model)) on port $port." -ForegroundColor Green
        exit 0
    } catch { }
}
Write-Warning "No answer from http://127.0.0.1:$port/health after 10 minutes. Last lines of $log :"
if (Test-Path $log) { Get-Content $log -Tail 30 }
exit 1
