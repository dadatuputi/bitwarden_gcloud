#!/bin/sh
# run.sh pre|start vaultwarden|bwgc  -- ExecStartPre and ExecStart of the two units.
set -eu
. /var/lib/bwgc/lib.sh

action=$1; unit=$2

env_file() { # env_file <file> <lines...>: written once, never overwritten
	f=$1; shift
	[ -e "$f" ] && return 0
	umask 077
	printf '%s\n' "$@" > "$f.tmp" && mv "$f.tmp" "$f"
	log "created $f"
}

pre() {
	require_mount
	mkdir -p "$STATE" "$BACKUPS"
	chmod 700 "$STATE"
	docker network inspect bwgc >/dev/null 2>&1 || docker network create bwgc >/dev/null 2>&1 \
		|| docker network inspect bwgc >/dev/null

	if [ -z "$(digest_of bwgc)" ]; then
		verify_initial "$BWGC_INITIAL" || die "REFUSED $BWGC_INITIAL: no valid signature from $BWGC_SIGNER"
		set_digest bwgc "$BWGC_INITIAL"
		log "bwgc image pinned to $BWGC_INITIAL from the install"
	fi
	# An update cut off by a crash or reboot goes back to the image before it.
	# While update.sh holds the lock, the update itself is restarting the unit.
	exec 8> "${BWGC_RUN:-/run}/bwgc.lock"
	if [ -s "$STATE/$unit.updating" ] && flock -n 8; then
		recover "$unit"
	fi
	exec 8>&-

	case "$unit" in
	vaultwarden)
		if [ ! -d "$DATA" ]; then
			mkdir -p "$DATA" && chown 1000:1000 "$DATA" && chmod 700 "$DATA"
		fi
		owner=$(stat -c %u "$DATA")
		if [ "$owner" != 1000 ] || [ -n "$(find "$DATA" -xdev ! -uid 1000 -print -quit 2>/dev/null)" ]; then
			die "$DATA has files not owned by uid 1000 (a restore as root?). Fix with: sudo chown -R 1000:1000 $DATA"
		fi
		env_file "$MOUNT/vaultwarden.env" \
			"DOMAIN=https://$DOMAIN" \
			"SIGNUPS_ALLOWED=true" \
			"SHOW_PASSWORD_HINT=false" \
			"LOG_LEVEL=warn"
		if ! fetch_secrets; then
			[ -d "$SECRETS" ] || die "no secrets yet; systemd tries again"
			log "using the secrets read earlier this boot"
		fi
		# Vaultwarden refuses KEY and KEY_FILE together.
		for f in "$SECRETS"/*; do
			[ -f "$f" ] || continue; k=${f##*/}
			if grep -q "^$k=" "$MOUNT/vaultwarden.env"; then
				sed -i "/^$k=/d" "$MOUNT/vaultwarden.env"; log "removed $k from vaultwarden.env: Secret Manager has it"
			fi
		done
		if [ -z "$(digest_of vaultwarden)" ]; then
			sh /var/lib/bwgc/update.sh --bootstrap
		fi
		;;
	bwgc)
		mkdir -p "$CADDY/data" "$CADDY/config" "$CADDY/custom"
		chown -R 1000:1000 "$CADDY"
		env_file "$MOUNT/bwgc.env" "DOMAIN=$DOMAIN" "EMAIL=$EMAIL" ${ACME_CA:+"ACME_CA=$ACME_CA"}
		;;
	esac
	docker rm -f "$unit" >/dev/null 2>&1 || true
}

start() {
	image=$(digest_of "$unit")
	[ -n "$image" ] || die "no image recorded for $unit"
	set -- --rm --name "$unit" --network bwgc \
		--user 1000:1000 --read-only --cap-drop ALL --security-opt no-new-privileges \
		--log-opt max-size=10m --log-opt max-file=3 \
		--env-file "$MOUNT/$unit.env"
	case "$unit" in
	vaultwarden)
		for f in "$SECRETS"/*; do [ ! -f "$f" ] || set -- "$@" -e "${f##*/}_FILE=/run/secrets/${f##*/}"; done
		exec docker run "$@" -v "$SECRETS:/run/secrets:ro" --memory 320m --pids-limit 200 \
			-e ROCKET_PORT=8080 -e IP_HEADER=X-Real-IP \
			-v "$DATA:/data" "$image" ;;
	bwgc)
		exec docker run "$@" --memory 128m --pids-limit 100 \
			-p 80:8080 -p 443:8443 \
			-v "$CADDY/data:/data" -v "$CADDY/config:/config" \
			-v "$CADDY/custom:/etc/caddy/custom:ro" "$image" ;;
	esac
}

case "$action" in
pre) pre ;;
start) start ;;
*) die "usage: run.sh pre|start vaultwarden|bwgc" ;;
esac
