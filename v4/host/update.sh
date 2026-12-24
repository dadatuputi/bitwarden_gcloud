#!/bin/sh
# Daily image update: pull, verify by digest, adopt, check health, revert on failure.
#   update.sh              both images
#   update.sh --bootstrap  first Vaultwarden digest at install, no delay
set -eu
. /var/lib/bwgc/lib.sh

BOOTSTRAP=0
[ "${1:-}" = --bootstrap ] && BOOTSTRAP=1
require_mount
mkdir -p "$STATE/seen"
FAILED=0

# First time a digest is seen, for the Vaultwarden delay.
first_seen() { # first_seen <repo@sha256:...>
	f="$STATE/seen/${1##*@sha256:}"
	[ -s "$f" ] || now > "$f"
	cat "$f"
}

prune() { # prune <repo>: keep the current and previous digests only
	keep="$(digest_of "$2") $(cat "$STATE/$2.prev" 2>/dev/null || true)"
	docker images --digests --format '{{.Repository}}@{{.Digest}} {{.ID}}' "$1" | while read -r ref id; do
		case " $keep " in *" $ref "*) continue ;; esac
		docker rmi "$id" >/dev/null 2>&1 || true
	done
	find "$STATE/seen" -type f -mtime +60 -delete 2>/dev/null || true
}

adopt() { # adopt <unit> <new ref>
	unit=$1; new=$2; old=$(digest_of "$unit")
	copy=
	if [ "$unit" = vaultwarden ]; then
		systemctl stop vaultwarden.service
		copy="$STATE/precopy"
		rm -rf "$copy"; mkdir -p "$copy"
		cp -a "$DATA"/db.sqlite3* "$copy"/ 2>/dev/null || true
	fi
	set_digest "$unit" "$new"
	systemctl restart "$unit.service"
	if wait_healthy "$unit" 150; then
		log "$unit now runs $new"
		[ -n "$copy" ] && rm -rf "$copy"
		return 0
	fi
	log "$unit is not healthy on $new; going back to $old"
	if [ "$unit" = vaultwarden ]; then
		systemctl stop vaultwarden.service
		rm -f "$DATA"/db.sqlite3 "$DATA"/db.sqlite3-wal "$DATA"/db.sqlite3-shm
		cp -a "$copy"/. "$DATA"/
	fi
	printf '%s\n' "$new" > "$STATE/rejected"
	set_digest "$unit" "$old"
	rm -f "$STATE/$unit.prev"
	systemctl restart "$unit.service"
	wait_healthy "$unit" 150 || log "$unit is not healthy on $old either"
	return 1
}

check_unit() { # check_unit <unit> <repo:tag>
	unit=$1; tag=$2; repo=${tag%:*}
	if ! docker pull -q "$tag" >/dev/null 2>&1; then
		log "could not pull $tag; keeping what runs"
		return 1
	fi
	new=$(pulled_digest "$tag") || { log "no digest for $tag"; return 1; }
	cur=$(digest_of "$unit")
	if [ -z "$cur" ] && [ "$BOOTSTRAP" -eq 0 ]; then
		log "no image recorded for $unit; its unit sets one when it starts"
		return 1
	fi
	[ "$new" = "$cur" ] && return 0
	[ "$new" = "$(cat "$STATE/rejected" 2>/dev/null)" ] && { log "$new failed before; waiting for another"; return 0; }

	if ! verify "$unit" "$new"; then
		log "REFUSED $new: verification failed"
		return 1
	fi
	if [ "$unit" = vaultwarden ] && [ "$BOOTSTRAP" -eq 0 ]; then
		seen=$(first_seen "$new")
		wait=$(( ${VW_DELAY_DAYS:-3} * 86400 - ($(now) - seen) ))
		if [ "$wait" -gt 0 ]; then
			log "$new is new; adopting it in $(( (wait + 3599) / 3600 )) hours"
			return 0
		fi
	fi
	if [ "$BOOTSTRAP" -eq 1 ]; then
		set_digest "$unit" "$new"
		log "$unit pinned to $new"
		return 0
	fi
	if [ "$unit" = vaultwarden ]; then
		sh /var/lib/bwgc/backup.sh || log "the backup before the update failed; updating anyway"
	fi
	adopt "$unit" "$new"
}

if [ "$BOOTSTRAP" -eq 1 ]; then
	if [ -n "${VW_INITIAL:-}" ]; then
		verify vaultwarden "$VW_INITIAL" || die "REFUSED $VW_INITIAL: verification failed"
		set_digest vaultwarden "$VW_INITIAL"
		log "vaultwarden pinned to $VW_INITIAL from the install"
		exit 0
	fi
	check_unit vaultwarden "$VW_IMAGE"
	exit
fi

check_unit bwgc "$BWGC_IMAGE" || FAILED=1
check_unit vaultwarden "$VW_IMAGE" || FAILED=1
if countryblock_refresh; then
	if [ "$CB_CHANGED" -eq 1 ]; then
		systemctl restart bwgc.service
		if ! wait_healthy bwgc 150; then
			log "bwgc is not healthy with the new country block lists; going back"
			f=$CADDY/custom/countryblock.caddy
			if [ -e "$f.prev" ]; then mv "$f.prev" "$f"; else rm -f "$f"; fi
			systemctl restart bwgc.service
			FAILED=1
		fi
	fi
else
	log "could not refresh the country block lists; keeping the current ones"
fi
prune "${BWGC_IMAGE%:*}" bwgc
prune "${VW_IMAGE%:*}" vaultwarden
[ "$FAILED" -eq 0 ] && stamp last-update-ok
exit "$FAILED"
