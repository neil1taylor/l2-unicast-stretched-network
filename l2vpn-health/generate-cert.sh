#!/usr/bin/env bash
set -euo pipefail

CERT_DIR="${1:-/etc/l2ext/tls}"
mkdir -p "$CERT_DIR"

if [[ -f "${CERT_DIR}/cert.pem" && -f "${CERT_DIR}/key.pem" ]]; then
    echo "TLS cert already exists at ${CERT_DIR}. Skipping."
    exit 0
fi

openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${CERT_DIR}/key.pem" \
    -out "${CERT_DIR}/cert.pem" \
    -days 3650 \
    -subj "/CN=l2vpn-health/O=L2Ext"

chmod 600 "${CERT_DIR}/key.pem"
chmod 644 "${CERT_DIR}/cert.pem"
echo "Generated self-signed TLS cert at ${CERT_DIR}/"
