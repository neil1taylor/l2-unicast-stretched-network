#!/usr/bin/env bash
# Installs l2vpn-health on the local device.
# Usage: sudo bash install.sh <role> [vmware_api_url]
#   role: "vpc" or "vmware"
#   vmware_api_url: (vpc only) e.g. "https://172.16.255.2"
set -euo pipefail

ROLE="${1:?Usage: install.sh <vpc|vmware> [vmware_api_url]}"
VMWARE_API_URL="${2:-}"
INSTALL_DIR="/opt/l2vpn-health"
CONFIG_DIR="/etc/l2ext"
VENV_DIR="${INSTALL_DIR}/venv"

echo "=== Installing L2 VPN Health UI (role=${ROLE}) ==="

# Create service user
if ! id l2vpn-health &>/dev/null; then
    useradd --system --no-create-home --shell /usr/sbin/nologin l2vpn-health
fi

# Copy application
mkdir -p "${INSTALL_DIR}"
cp -r app static requirements.txt "${INSTALL_DIR}/"
cp rollback-watchdog.sh /usr/local/bin/l2vpn-rollback-watchdog.sh
chmod +x /usr/local/bin/l2vpn-rollback-watchdog.sh

# Create Python venv and install deps
python3 -m venv "${VENV_DIR}"
"${VENV_DIR}/bin/pip" install --quiet -r "${INSTALL_DIR}/requirements.txt"

# Generate TLS cert
bash generate-cert.sh "${CONFIG_DIR}/tls"

# Generate auth credentials if not present
AUTH_FILE="${CONFIG_DIR}/health-auth.conf"
if [[ ! -f "$AUTH_FILE" ]]; then
    PASS=$(python3 -c "import secrets; print(secrets.token_urlsafe(16))")
    echo "admin:${PASS}" > "$AUTH_FILE"
    chmod 600 "$AUTH_FILE"
    echo "Generated auth credentials: admin / ${PASS}"
    echo "  Saved to ${AUTH_FILE}"
else
    echo "Auth credentials already exist at ${AUTH_FILE}"
fi

# Determine service names based on role
if [[ "$ROLE" == "vpc" ]]; then
    SERVICE_NAMES="l2vpn-vsi-bridge,l2vpn-route-daemon"
    AFTER_UNIT="l2vpn-vsi-bridge.service"
else
    SERVICE_NAMES="l2vpn-vsi-bridge"
    AFTER_UNIT="network-online.target"
fi

# Create app entry point that configures the app
cat > "${INSTALL_DIR}/run.py" << PYEOF
import os
from app.main import create_app

role = os.environ.get("L2VPN_ROLE", "${ROLE}")
service_names = os.environ.get("L2VPN_SERVICES", "${SERVICE_NAMES}").split(",")
vmware_url = os.environ.get("L2VPN_VMWARE_API_URL", "${VMWARE_API_URL}") or None

app = create_app(
    config_dir="${CONFIG_DIR}",
    role=role,
    service_names=service_names,
    vmware_api_url=vmware_url,
)
PYEOF

# Create systemd service
cat > /etc/systemd/system/l2vpn-health.service << EOF
[Unit]
Description=L2 VPN Health & Config Web UI
After=${AFTER_UNIT}
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${INSTALL_DIR}
ExecStart=${VENV_DIR}/bin/uvicorn run:app --host 0.0.0.0 --port 443 --ssl-keyfile ${CONFIG_DIR}/tls/key.pem --ssl-certfile ${CONFIG_DIR}/tls/cert.pem
Restart=on-failure
RestartSec=10
Environment=L2VPN_ROLE=${ROLE}
Environment=L2VPN_SERVICES=${SERVICE_NAMES}
Environment=L2VPN_VMWARE_API_URL=${VMWARE_API_URL}

[Install]
WantedBy=multi-user.target
EOF

# Make rollback watchdog executable
chmod 755 /usr/local/bin/l2vpn-rollback-watchdog.sh

systemctl daemon-reload
systemctl enable l2vpn-health.service
systemctl restart l2vpn-health.service

echo "=== L2 VPN Health UI installed and running on https://0.0.0.0:443 ==="
echo "  Role: ${ROLE}"
echo "  Config: ${CONFIG_DIR}"
echo "  Logs: journalctl -u l2vpn-health"
