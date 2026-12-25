#!/bin/sh
# run.sh pre|start|started|post vaultwarden|bwgc  -- ExecStartPre, ExecStart, ExecStartPost and ExecStopPost of the two units.
set -eu
. /var/lib/bwgc/lib.sh

action=$1; unit=$2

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
		apply_settings
		if ! fetch_secrets; then
			[ -d "$SECRETS" ] || die "no secrets yet; systemd tries again"
			log "using the secrets read earlier this boot"
		fi
		if [ -z "$(digest_of vaultwarden)" ]; then
			sh /var/lib/bwgc/update.sh --bootstrap
		fi
		;;
	bwgc)
		mkdir -p "$CADDY/data" "$CADDY/config" "$CADDY/custom"
		chown -R 1000:1000 "$CADDY"
		[ -f "$USE" ] || apply_settings
		;;
	esac
	docker rm -f "$unit" >/dev/null 2>&1 || true
}

start() {
	image=$(digest_of "$unit")
	[ -n "$image" ] || die "no image recorded for $unit"
	set -- --rm --name "$unit" --network bwgc \
		--user 1000:1000 --read-only --cap-drop ALL --security-opt no-new-privileges \
		--log-opt max-size=10m --log-opt max-file=3
	env=${BWGC_RUN:-/run}/bwgc-$unit.env
	(
		umask 077
		case "$unit" in
		vaultwarden) grep -vE '^[[:space:]]*(DOMAIN|EMAIL|ACME_CA)=' "$USE"; echo "DOMAIN=https://$(setting DOMAIN)" ;;
		bwgc) caddy_env | grep -v '=$' ;;
		esac > "$env.tmp" && mv "$env.tmp" "$env"
	)
	set -- "$@" --env-file "$env"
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

# Settings Vaultwarden is healthy with become the last good ones.
started() {
	[ "$unit" = vaultwarden ] || return 0
	wait_healthy vaultwarden 150 || { log "Vaultwarden is not healthy yet; its settings are not marked good"; return 0; }
	cp "$USE" "$STATE/settings.good.tmp" && mv "$STATE/settings.good.tmp" "$STATE/settings.good"
}

# Vaultwarden exits 12 on settings it cannot run with.
post() {
	[ "$unit" = vaultwarden ] && [ "${EXIT_STATUS:-}" = 12 ] && [ -f "$USE" ] && mountpoint -q "$MOUNT" || return 0
	cksum < "$USE" > "$STATE/settings.rejected"; echo "$REFUSED" > "$STATE/settings.problem"
	log "Vaultwarden refused vault-settings"
}

case "$action" in
pre) pre ;;
start) start ;;
started) started ;;
post) post ;;
*) die "usage: run.sh pre|start|started|post vaultwarden|bwgc" ;;
esac
