#!/bin/sh
# Daily backup: snapshot inside Vaultwarden, archive in a network-less job
# container, upload to the bucket if one is set, keep BACKUP_KEEP local copies.
set -eu
. /var/lib/bwgc/lib.sh

require_mount
lock
mkdir -p "$BACKUPS"
chown 1000:1000 "$BACKUPS"

docker exec vaultwarden /vaultwarden backup >/dev/null || die "vaultwarden backup failed"
snap=$(cd "$DATA" && ls -1 db_*.sqlite3 2>/dev/null | tail -1)
[ -n "$snap" ] || die "the snapshot did not appear in $DATA"

name=$(job --network none --memory 128m -v "$DATA:/data:ro" -v "$BACKUPS:/out" \
	-e "SNAPSHOT=$snap" -e BACKUP_AGE_RECIPIENT -- backup) || { rm -f "$DATA/$snap"; die "archiving failed"; }
rm -f "$DATA"/db_*.sqlite3
[ -s "$BACKUPS/$name" ] || die "no archive $name"
wc -c < "$BACKUPS/$name" | tr -d ' ' > "$STATE/last-backup-bytes"
log "archived $name"
ls -1t "$BACKUPS"/bwgc-*.tar.gz* 2>/dev/null | tail -n +$(( ${BACKUP_KEEP:-7} + 1 )) | xargs -r rm -f

if [ -n "${BACKUP_BUCKET:-}" ]; then
	token=$(curl -sf --max-time 10 -H 'Metadata-Flavor: Google' \
		http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token \
		| sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p')
	[ -n "$token" ] || die "no service account token for the upload"
	object="${BACKUP_PREFIX:-}$name"
	encoded=$(printf '%s' "$object" | sed 's#/#%2F#g')
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 600 --retry 3 -X POST \
		-H "Authorization: Bearer $token" -H 'Content-Type: application/octet-stream' \
		--upload-file "$BACKUPS/$name" \
		"https://storage.googleapis.com/upload/storage/v1/b/$BACKUP_BUCKET/o?uploadType=media&ifGenerationMatch=0&name=$encoded")
	# 412: a retry found the object an earlier attempt already wrote.
	[ "$code" = 200 ] || [ "$code" = 412 ] || die "upload of $object to gs://$BACKUP_BUCKET failed (HTTP $code)"
	stamp last-upload-ok
	log "uploaded gs://$BACKUP_BUCKET/$object"
fi

stamp last-backup-ok
