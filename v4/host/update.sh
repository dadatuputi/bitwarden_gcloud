#!/bin/sh
# Daily image update: pull, verify by digest, adopt, check health, revert on failure.
#   update.sh              both images
#   update.sh --bootstrap  first Vaultwarden digest at install, no delay
set -eu
. /var/lib/bwgc/lib.sh

BOOTSTRAP=0
[ "${1:-}" = --bootstrap ] && BOOTSTRAP=1
require_mount
lock
mkdir -p "$STATE/seen"
FAILED=0
for unit in bwgc vaultwarden; do
	[ -s "$STATE/$unit.updating" ] || continue
	systemctl stop "$unit.service" || true
	if recover "$unit"; then systemctl start "$unit.service" || FAILED=1; else FAILED=1; fi
done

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

# Callers run this from || or if, where set -e does not apply, so every step
# that matters is checked by hand.
adopt() { # adopt <unit> <new ref>
	unit=$1; new=$2; old=$(digest_of "$unit")
	if [ "$unit" = vaultwarden ]; then
		# A Vaultwarden that is down can't be backed up live, and the new image may be
		# its fix: the copy below, taken while it is stopped, is the safety net then.
		if healthy vaultwarden; then
			sh /var/lib/bwgc/backup.sh || { log "the backup before the update failed; not updating"; return 1; }
		else
			log "vaultwarden is not healthy; updating with only the copy taken while it is stopped"
		fi
		systemctl stop vaultwarden.service || return 1
		rm -rf "$STATE/precopy" && mkdir -p "$STATE/precopy" || return 1
		if ! cp -a "$DATA"/db.sqlite3* "$STATE/precopy"/ || ! same "$DATA/db.sqlite3" "$STATE/precopy/db.sqlite3"; then
			log "could not copy the database before the update; not updating"
			rm -rf "$STATE/precopy"; systemctl start vaultwarden.service
			return 1
		fi
	fi
	printf '%s\n' "$old" > "$STATE/$unit.updating" || return 1
	set_digest "$unit" "$new" || return 1
	systemctl restart "$unit.service"
	if wait_healthy "$unit" 150; then
		log "$unit now runs $new"
		rm -f "$STATE/$unit.updating"; rm -rf "$STATE/precopy"
		return 0
	fi
	log "$unit is not healthy on $new; going back to $old"
	systemctl stop "$unit.service"
	if [ "$unit" = vaultwarden ] && ! put_back_copy; then
		log "COULD NOT PUT THE DATABASE BACK: the copy is in $STATE/precopy; $unit stays stopped"
		return 1
	fi
	printf '%s\n' "$new" > "$STATE/$unit.rejected"
	set_digest "$unit" "$old"
	rm -f "$STATE/$unit.prev" "$STATE/$unit.updating"
	rm -rf "$STATE/precopy"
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
	[ "$new" = "$(cat "$STATE/$unit.rejected" 2>/dev/null)" ] && { log "$new failed before; waiting for another"; return 0; }

	if ! verify "$unit" "$new"; then
		log "REFUSED $new: verification failed"
		return 1
	fi
	if [ "$unit" = vaultwarden ] && [ "$BOOTSTRAP" -eq 0 ]; then
		seen=$(first_seen "$new")
		wait=$(( ${VW_DELAY_DAYS:-3} * 86400 - 43200 - ($(now) - seen) ))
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
prune "${BWGC_IMAGE%:*}" bwgc
prune "${VW_IMAGE%:*}" vaultwarden
find "$STATE" -maxdepth 1 -name 'failed-update-*' -mtime +30 -exec rm -rf {} + 2>/dev/null || true
for m in "$STATE"/*.updating; do
	[ -e "$m" ] || continue
	log "an update did not finish ($m); not marking updates as working"; FAILED=1
done
[ "$FAILED" -eq 0 ] && stamp last-update-ok
exit "$FAILED"
