# KYC face-service: production deployment

The face-service is a small HTTP API that the KYC admin app calls to compare a customer's selfie with their ID photos. It runs the InsightFace `buffalo_l` model on the CPU. It does not store images: they are processed in memory, and the KYC app saves the results.

| | |
|---|---|
| Endpoints | `POST /v1/verify`, `POST /v1/detect` (both need header `x-api-key`), `GET /health` (no auth) |
| Default address | `http://127.0.0.1:8100` |
| Runtime | Python 3.14, 64-bit (the package is tested with this version) |
| Resources | about 1.5 GB RAM, 2+ CPU cores, 1 GB disk (the model is 326 MB) |
| Network | Outbound HTTPS to github.com on first start only, to download the model. To install without internet, see [Installing without internet access](#installing-without-internet-access) |

## Package contents

```
face-service/
  app.py, core.py          the HTTP service
  facematch.py             command-line tool for ad-hoc checks
  requirements.txt         pinned Python packages
  .env.example             configuration template
  DEPLOY.md                this guide
  deploy/windows/install-service.ps1
  deploy/windows/face-service.xml       Windows service settings
  deploy/windows/winsw/WinSW-x64.exe    WinSW v2.12.0 (MIT), runs the service
  deploy/linux/install.sh
  deploy/linux/face-service.service
```

Usually there is no `.env` in the package: you create it on each server, because it holds the API key. A package whose name ends in `-with-env` already contains a `.env` with the key set (built with `build.ps1 -IncludeEnv`). The installer uses it unless the server already has a `.env` with a key. Send that package only to the person installing it, and delete it once the install is done.

## Before you start

1. **Get the API key.** Copy the value of `FACE_SERVICE_API_KEY` from the KYC app's `.env` on the same server. Both keys must match exactly, or the service rejects every comparison with a 401.
2. **Check the KYC app's settings.** The KYC `.env` must contain `FACE_MATCH_ENABLED=true`. If the KYC app sets `FACE_SERVICE_URL`, it must point at this service. When the setting is left out, the KYC app uses `http://127.0.0.1:8100`, which matches the service's default.
3. **Choose the install folder.** Keep it outside the web root, so IIS, nginx or Apache can never serve its files. The defaults are `D:\face-service` on Windows and `/opt/face-service` on Linux.

---

## Windows Server

### 1. Install Python 3.14 (64-bit)

1. Download the installer from python.org/downloads/windows.
2. Choose **Customize installation** and tick **Install for all users**, so Python is installed in `C:\Program Files\Python314`.
3. Check it:

```powershell
& "C:\Program Files\Python314\python.exe" --version
```

### 2. Extract the package and run the installer

Open PowerShell **as administrator** and run:

```powershell
Expand-Archive .\kyc-face-service-*.zip -DestinationPath C:\Temp\face-service-pkg
cd C:\Temp\face-service-pkg\face-service
powershell -ExecutionPolicy Bypass -File .\deploy\windows\install-service.ps1
```

The installer finds Python 3.14 (64-bit) by itself. You can pass these options:

```powershell
-InstallDir D:\face-service        # the default
-Python "C:\Python314\python.exe"  # only to pick a specific Python
```

The installer:

1. stops any running copy, and removes the scheduled task **KYC face-service** if an earlier version created one
2. copies the code to the install folder
3. creates `.venv` and installs the packages. On later runs it reinstalls them only if `requirements.txt` changed.
4. creates `.env` with `FACE_MODEL_DIR` set to `<install folder>\insightface`, and limits read access to administrators and SYSTEM
5. installs the Windows service **face-service** (display name *KYC face-service*). It runs as LocalSystem, starts automatically on boot and restarts itself after a crash.
6. starts the service and waits for `/health` to answer

On the first run, the installer opens `.env` in Notepad and stops, because the API key is still empty:

1. Set `FACE_SERVICE_API_KEY=<the value from the KYC .env>`.
2. Save the file.
3. Run the installer again.

That's the last time you run the installer, until you install a new version. From then on, manage it as a normal Windows service.

**The first start downloads the model (326 MB),** which can take several minutes. If the installer gives up waiting, the service keeps running in the background, so don't run the installer again. Watch the logs instead.

### 3. Check it

```powershell
curl.exe http://127.0.0.1:8100/health
Get-Content D:\face-service\logs\face-service.err.log -Tail 30
```

A healthy service answers `{"status":"ok","model":"insightface/buffalo_l"}`.

### Operating it

You can also use `services.msc` (look for *KYC face-service*).

| Task | Command (PowerShell as administrator) |
|---|---|
| Status | `Get-Service face-service` |
| Stop / start / restart | `Stop-Service face-service` / `Start-Service face-service` / `Restart-Service face-service` |
| Service log (startup, requests, errors) | `Get-Content D:\face-service\logs\face-service.err.log -Tail 50 -Wait` |
| Model download messages | `Get-Content D:\face-service\logs\face-service.out.log -Tail 50` |
| Run in the foreground to see errors | `Stop-Service face-service; cd D:\face-service; .\.venv\Scripts\python.exe -u app.py` (press Ctrl+C to stop it, then `Start-Service face-service`) |
| Remove the service | `Stop-Service face-service; D:\face-service\face-service.exe uninstall` |

The log files rotate at 10 MB, and the last 8 are kept.

---

## Linux (Ubuntu 22.04+/Debian 12+, RHEL 9+)

### 1. Install Python 3.14 and the system libraries

On Ubuntu or Debian:

```bash
sudo apt update
sudo apt install -y python3.14 python3.14-venv python3.14-dev build-essential libgl1 libglib2.0-0 curl
# If the distribution has no python3.14 package: sudo add-apt-repository ppa:deadsnakes/ppa  (Ubuntu)
```

On RHEL, Rocky or Alma:

```bash
sudo dnf install -y python3.14 python3.14-devel gcc gcc-c++ mesa-libGL glib2 curl
```

- OpenCV needs `libgl1` and `libglib2.0-0`. Without them, `import cv2` fails with `libGL.so.1: cannot open shared object file`.
- `build-essential` and `python3.14-dev` are there in case pip has to compile `insightface` from source.

### 2. Extract the package and run the installer

```bash
unzip kyc-face-service-*.zip -d /tmp/face-service-pkg
cd /tmp/face-service-pkg/face-service
sudo PYTHON=python3.14 bash deploy/linux/install.sh
```

To install somewhere other than `/opt/face-service`, add `INSTALL_DIR=/srv/face-service` before `bash`.

The installer:

1. creates the system user `faceservice`
2. copies the code to `/opt/face-service`
3. creates `.venv` and installs the packages
4. creates `.env` with `FACE_MODEL_DIR=/opt/face-service/insightface` and permissions 640, so root can write it and the service can read it
5. installs and enables the systemd unit `face-service`
6. waits for `/health` to answer

On the first run, the installer stops because the API key is still empty:

1. Open the file with `sudo nano /opt/face-service/.env`.
2. Set `FACE_SERVICE_API_KEY=<the value from the KYC .env>`.
3. Run the installer again.

### 3. Check it

```bash
curl http://127.0.0.1:8100/health
sudo journalctl -u face-service -n 30
```

### Operating it

| Task | Command |
|---|---|
| Status | `systemctl status face-service` |
| Stop / start / restart | `sudo systemctl stop\|start\|restart face-service` |
| Logs | `sudo journalctl -u face-service -f` |
| Run in the foreground to see errors | `sudo systemctl stop face-service; cd /opt/face-service; sudo -u faceservice .venv/bin/python app.py` |

---

## Configuration (`.env`)

| Setting | Default | Notes |
|---|---|---|
| `FACE_SERVICE_API_KEY` | (none) | **Required.** The service will not start without it. Must equal the KYC app's value. |
| `FACE_SERVICE_HOST` | `127.0.0.1` | Keep this unless the KYC app runs on a different server. See [Security](#security). |
| `FACE_SERVICE_PORT` | `8100` | |
| `FACE_MODEL_DIR` | (set by the installer) | The folder that holds `models/buffalo_l`. |
| `FACE_SERVICE_MAX_FILE_MB` | `15` | Largest upload accepted, per file. |
| `FACE_SERVICE_MAX_REFERENCES` | `10` | Most reference images per comparison. |
| `FACE_SERVICE_BUSY_WAIT_SECONDS` | `45` | The service compares one request at a time. A request that has waited this long gets `503 busy`. |
| `FACE_SERVICE_FRAME_MARGIN` | `0.01` | `/v1/detect`: how close a face may come to the photo's edge before it counts as cut off. |
| `FACE_BAND_STRONG` / `_POSSIBLE` / `_WEAK` | `0.45` / `0.35` / `0.25` | The similarity thresholds for the match bands. |

After you change `.env`, restart the service.

## Security

- **Keep `FACE_SERVICE_HOST=127.0.0.1`.** The service speaks plain HTTP. When the KYC app is on the same server, nothing else needs to reach it.
- **If the KYC app runs on another server:**
  - Set `FACE_SERVICE_HOST=0.0.0.0`.
  - Allow port 8100 through the firewall only from the KYC server's IP address.
  - If the traffic crosses a network you don't control, put the service behind a TLS reverse proxy (IIS ARR or nginx).
- **Don't copy `.env` between environments.** Treat it like a password file. Each environment has its own API key.

## Installing without internet access

On first start, the service downloads the model from GitHub. If the server can't reach GitHub, do one of these:

- **Use the model-included package:** ask for the build with the model bundled (`build.ps1 -IncludeModel`). The installer copies the model into place.
- **Copy the model by hand:**
  1. Copy the `buffalo_l` folder from a machine that already has it. On a developer machine, it is in `%USERPROFILE%\.insightface\models\buffalo_l`.
  2. Put it at `<install folder>\insightface\models\buffalo_l` on Windows or `/opt/face-service/insightface/models/buffalo_l` on Linux.
  3. On Linux, give the service user ownership: `sudo chown -R faceservice: /opt/face-service/insightface`.
  4. Restart the service.

If pip has no internet access either:

1. On a machine with internet access, the same OS and the same Python version, download the packages into a folder: `python -m pip download -r requirements.txt -d wheels`
2. Copy the `wheels` folder to the server.
3. On the server, install from it: `.venv/bin/python -m pip install --no-index --find-links wheels -r requirements.txt`

## Updating

1. Extract the new package.
2. Run the same installer command again.

The installer keeps `.env`, `.venv` and the downloaded model. It replaces the code, installs any changed packages and restarts the service.

To roll back, run the previous package's installer.

## End-to-end check

1. `GET /health` returns `ok`.
2. In the KYC admin, open a KYC record and click **Compare faces**. You should see a score and a band.

## Troubleshooting

| What you see | Cause and fix |
|---|---|
| KYC shows *"The face-match service is not reachable right now"* | Nothing is listening on the port. The service isn't running or crashed on start. Check the log (`logs\face-service.err.log` on Windows, `journalctl` on Linux), or run it in the foreground (see *Operating it*). |
| Log: `FACE_SERVICE_API_KEY is not set` | Set the key in `.env` and restart. |
| KYC shows an authentication or configuration error (HTTP 401) | The API keys don't match. Compare the two `.env` files, and look for stray spaces or quotes. |
| Log stops at the model download, or shows a connection error | The server can't reach GitHub. See [Installing without internet access](#installing-without-internet-access). |
| `ModuleNotFoundError: No module named 'cv2'` (or `fastapi`, and so on) | The command used the system Python instead of the venv. Use `.venv\Scripts\python.exe` on Windows or `.venv/bin/python` on Linux. |
| `libGL.so.1: cannot open shared object file` (Linux) | Install `libgl1 libglib2.0-0` (Debian/Ubuntu) or `mesa-libGL` (RHEL). |
| `address already in use` / `[Errno 10048]` | Another copy is already running, often a manual run next to the service. Stop one of them. Running the installer stops any copy that holds the port. |
| KYC shows *"took too long to respond"* | The CPU is overloaded, or a comparison has too many or very large images. Lower the number of references, or give the server more CPU. |
| Windows: `WinSW not found` | The package is missing `deploy\windows\winsw\WinSW-x64.exe`. Download WinSW-x64.exe v2.12.0 from github.com/winsw/winsw/releases and put it there. |
| Windows: the service starts, then stops again | Run it in the foreground (see *Operating it*) to see the error. |
