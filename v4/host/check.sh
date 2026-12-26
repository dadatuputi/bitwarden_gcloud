#!/bin/sh
# Weekly check: the host gathers the facts, the image judges them and mails.
set -eu
. /var/lib/bwgc/lib.sh

require_mount
lock
milestone=$(sed -n 's/^VERSION=//p' /etc/os-release | tr -d '"')
strategy=$(curl -sf --max-time 10 -H 'Metadata-Flavor: Google' \
	http://metadata.google.internal/computeMetadata/v1/instance/attributes/cos-update-strategy 2>/dev/null || true)
systemctl is-active -q update-engine || strategy="$strategy, but update-engine is not running"
read_state() { cat "$STATE/$1" 2>/dev/null || true; }
[ -d "$SECRETS" ] || fetch_secrets || true
mailenv=$(mktemp "${BWGC_RUN:-/run}/bwgc-check.XXXXXX")
mail_env "$mailenv"
# Settings saved in the admin page win over the env file.
s=$(tr -d ' \n' < "$DATA/config.json" 2>/dev/null | sed -n 's/.*"signups_allowed":\(true\|false\).*/\1/p')
[ -z "$s" ] || echo "SIGNUPS_ALLOWED=$s" >> "$mailenv"

fw=$(mktemp "${BWGC_RUN:-/run}/bwgc-fw.XXXXXX")
chmod 0644 "$fw"	# the job runs as uid 1000; the rules' descriptions are no secret
country_status > "$fw"
rc=0
# shellcheck disable=SC2086,SC2046
out=$(job --network bwgc --memory 64m --tmpfs /tmp --env-file "$mailenv" -v "$fw:/fw:ro" $(secret_mount) \
	-e "HOST_VERSION=$HOST_VERSION" -e "COS_MILESTONE=$milestone" -e "UPDATE_STRATEGY=$strategy" \
	-e "LAST_UPDATE_OK=$(read_state last-update-ok)" -e "LAST_BACKUP_OK=$(read_state last-backup-ok)" \
	-e "LAST_UPLOAD_OK=$(read_state last-upload-ok)" -e "BACKUP_BYTES=$(read_state last-backup-bytes)" \
	-e "BACKUP_BUCKET=${BACKUP_BUCKET:-}" -e "BACKUP_RETENTION_DAYS=${BACKUP_RETENTION_DAYS:-90}" \
	-e "SETTINGS_PROBLEM=$(paste -sd ';' "$STATE/settings.problem" 2>/dev/null || true)" \
	-e "DOMAIN=$DOMAIN" -- check) || rc=$?
rm -f "$mailenv" "$fw"
printf '%s\n' "$out" | tee "$STATE/last-check"
exit "$rc"
