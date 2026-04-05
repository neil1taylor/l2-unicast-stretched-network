#!/usr/bin/env bash
# l2vpn-rollback-watchdog.sh
# Runs as a systemd-run transient timer after a config apply.
# If /etc/l2ext/config-confirmed does not exist, restores the backup config
# and restarts services.
set -euo pipefail

CONFIG_DIR="${L2EXT_CONFIG_DIR:-/etc/l2ext}"
CONFIRMED="${CONFIG_DIR}/config-confirmed"
BACKUP="${CONFIG_DIR}/config-backup.json"
CONF="${CONFIG_DIR}/l2ext.conf"

log() { logger -t l2vpn-rollback "$*"; echo "$*"; }

if [[ -f "$CONFIRMED" ]]; then
    log "Config confirmed. No rollback needed."
    exit 0
fi

if [[ ! -f "$BACKUP" ]]; then
    log "ERROR: No backup found at ${BACKUP}. Cannot roll back."
    exit 1
fi

log "Config NOT confirmed within timeout. Rolling back..."

python3 -c "
import json, sys
data = json.load(open('${BACKUP}'))
for k, v in data.items():
    print(f'{k}={v}')
" > "$CONF"

log "Restored config from backup. Restarting services..."

systemctl restart l2vpn-vsi-bridge.service 2>/dev/null || true
systemctl restart l2vpn-route-daemon.service 2>/dev/null || true
systemctl restart l2vpn-health.service 2>/dev/null || true

log "Rollback complete."
