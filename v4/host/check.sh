#!/bin/sh
# Weekly check: the host gathers the facts, the image judges them and mails.
set -eu
. /var/lib/bwgc/lib.sh

require_mount
milestone=$(sed -n 's/^VERSION=//p' /etc/os-release | tr -d '"')
strategy=$(curl -sf --max-time 10 -H 'Metadata-Flavor: Google' \
	http://metadata.google.internal/computeMetadata/v1/instance/attributes/cos-update-strategy 2>/dev/null || true)
read_state() { cat "$STATE/$1" 2>/dev/null || true; }
fw=$STATE/firewall-ranges
fw_countries=$(sed -n '1s/^# countries: //p' "$fw" 2>/dev/null || true)
fw_missing=0
if [ -s "$fw" ] && [ -s "$CADDY/custom/countryblock.caddy" ]; then
	fw_missing=$(grep -oE '[0-9]+\.[0-9.]+/[0-9]+' "$CADDY/custom/countryblock.caddy" \
		| awk 'NR == FNR { a[$0]; next } !($0 in a)' "$fw" - | wc -l | tr -d ' ')
fi

job --network bwgc --memory 64m --tmpfs /tmp --env-file "$MOUNT/vaultwarden.env" \
	-e "HOST_VERSION=$HOST_VERSION" -e "COS_MILESTONE=$milestone" -e "UPDATE_STRATEGY=$strategy" \
	-e "LAST_UPDATE_OK=$(read_state last-update-ok)" -e "LAST_BACKUP_OK=$(read_state last-backup-ok)" \
	-e "LAST_UPLOAD_OK=$(read_state last-upload-ok)" -e "BACKUP_BYTES=$(read_state last-backup-bytes)" \
	-e "BACKUP_BUCKET=${BACKUP_BUCKET:-}" -e "BACKUP_RETENTION_DAYS=${BACKUP_RETENTION_DAYS:-90}" \
	-e "COUNTRIES=$(sed -n 's/^COUNTRIES=//p' "$MOUNT/bwgc.env" 2>/dev/null | tail -1)" \
	-e "LAST_COUNTRYBLOCK_OK=$(read_state last-countryblock-ok)" \
	-e "FIREWALL_COUNTRIES=$fw_countries" -e "FIREWALL_MISSING=$fw_missing" \
	-e "FIREWALL_RANGES=$(awk '!/^#/' "$fw" 2>/dev/null | wc -l | tr -d ' ')" \
	-e "DOMAIN=$DOMAIN" -- check | tee "$STATE/last-check"
