#!/bin/sh
# Applies a change to the vault-settings metadata: restarts Vaultwarden, and
# Caddy too when its values changed.
set -u
. /var/lib/bwgc/lib.sh
etag=0
while :; do
	h=$(curl -s -D - -o /dev/null --max-time 3700 -H 'Metadata-Flavor: Google' \
		"http://169.254.169.254/computeMetadata/v1/instance/attributes/?recursive=true&wait_for_change=true&timeout_sec=3600&last_etag=$etag" \
		| tr -d '\r' | sed -n 's/^[Ee][Tt]ag: *//p')
	[ -n "$h" ] || { sleep 10; continue; }
	etag=$h
	f=$(mktemp "${BWGC_RUN:-/run}/bwgc-watch.XXXXXX")
	why=
	if read_settings "$f" && [ "$(cksum < "$f")" != "$(cat "$USE.seen" 2>/dev/null)" ]; then
		why="vault-settings changed"
	elif d=$(cat "$STATE/settings.dns" 2>/dev/null) && points_here "$d"; then
		why="$d now points here"
	fi
	if [ -n "$why" ] && systemctl -q is-active vaultwarden.service; then
		log "$why; restarting Vaultwarden"
		(lock; systemctl restart vaultwarden.service)
		if [ "$(caddy_env | grep -v '=$')" != "$(cat "${BWGC_RUN:-/run}/bwgc-bwgc.env" 2>/dev/null)" ]; then
			log "the domain, e-mail or ACME CA changed; restarting Caddy"
			(lock; systemctl restart bwgc.service)
		fi
	fi
	rm -f "$f"
done
