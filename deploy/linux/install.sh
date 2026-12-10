#!/usr/bin/env bash
# Installs or updates the KYC face-service on a Linux server as the systemd
# service "face-service", running as the unprivileged user "faceservice".
#
# Run as root from the extracted package:
#     sudo bash deploy/linux/install.sh
#     sudo PYTHON=/usr/bin/python3.14 INSTALL_DIR=/opt/face-service bash deploy/linux/install.sh
#
# Safe to re-run for an update: it keeps .env, the venv and the model folder,
# replaces the code, reinstalls packages and restarts the service.
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-/opt/face-service}"
PYTHON="${PYTHON:-python3}"
SERVICE_USER=faceservice
PACKAGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo bash $0" >&2
    exit 1
fi
if ! command -v "$PYTHON" >/dev/null; then
    echo "Python not found ($PYTHON). Install Python 3.14 (or set PYTHON=/path/to/python3.x)." >&2
    exit 1
fi
echo "Using $("$PYTHON" --version) at $(command -v "$PYTHON")"

# 1. Service account.
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin "$SERVICE_USER"
fi

# 2. Stop the running service, then copy the code (never touches .env, .venv or the model).
systemctl stop face-service 2>/dev/null || true
mkdir -p "$INSTALL_DIR" "$INSTALL_DIR/insightface" "$INSTALL_DIR/input" "$INSTALL_DIR/output"
if [[ "$PACKAGE_DIR" != "$(cd "$INSTALL_DIR" && pwd)" ]]; then
    cp -r "$PACKAGE_DIR"/{app.py,core.py,facematch.py,requirements.txt,.env.example,DEPLOY.md,deploy} "$INSTALL_DIR"/
    # Model bundled in the package (build.ps1 -IncludeModel), for servers without internet.
    if [[ -d "$PACKAGE_DIR/insightface" ]]; then
        cp -r "$PACKAGE_DIR/insightface" "$INSTALL_DIR"/
    fi
fi

# 3. Virtual environment and packages.
if [[ ! -x "$INSTALL_DIR/.venv/bin/python" ]]; then
    echo "Creating virtual environment..."
    "$PYTHON" -m venv "$INSTALL_DIR/.venv"
fi
echo "Installing packages (several minutes on first install)..."
"$INSTALL_DIR/.venv/bin/python" -m pip install --upgrade pip --quiet
"$INSTALL_DIR/.venv/bin/python" -m pip install -r "$INSTALL_DIR/requirements.txt"

# 4. Configuration.
ENV_FILE="$INSTALL_DIR/.env"
if [[ ! -f "$ENV_FILE" ]]; then
    sed "s|^FACE_MODEL_DIR=.*|FACE_MODEL_DIR=$INSTALL_DIR/insightface|" "$INSTALL_DIR/.env.example" > "$ENV_FILE"
    echo "Created $ENV_FILE (FACE_MODEL_DIR=$INSTALL_DIR/insightface)."
fi
chown -R root:"$SERVICE_USER" "$INSTALL_DIR"
chown -R "$SERVICE_USER":"$SERVICE_USER" "$INSTALL_DIR/insightface" "$INSTALL_DIR/output"
chmod 640 "$ENV_FILE"   # holds the API key: root writes, the service reads

if ! grep -Eq '^FACE_SERVICE_API_KEY=.+' "$ENV_FILE"; then
    echo
    echo "FACE_SERVICE_API_KEY is empty in $ENV_FILE." >&2
    echo "Set it to the same value as FACE_SERVICE_API_KEY in the KYC app's .env, then run this script again." >&2
    exit 1
fi

# 5. systemd unit (paths rewritten if INSTALL_DIR is not /opt/face-service).
sed "s|/opt/face-service|$INSTALL_DIR|g" "$INSTALL_DIR/deploy/linux/face-service.service" \
    > /etc/systemd/system/face-service.service
systemctl daemon-reload
systemctl enable --now face-service
echo "Service started. Waiting for the model to load..."

# 6. Health check. The first start downloads the model (326 MB), so allow a few minutes.
PORT="$(grep -E '^FACE_SERVICE_PORT=' "$ENV_FILE" | cut -d= -f2 | tr -d '[:space:]')"
PORT="${PORT:-8100}"
for _ in $(seq 1 120); do
    sleep 5
    if curl -fsS "http://127.0.0.1:$PORT/health" 2>/dev/null; then
        echo
        echo "face-service is up on port $PORT."
        exit 0
    fi
done
echo "No answer from http://127.0.0.1:$PORT/health after 10 minutes. Recent log:" >&2
journalctl -u face-service -n 30 --no-pager >&2
exit 1
