# Sourced by the other host scripts. /var/lib/bwgc/config sets:
#   HOST_VERSION MOUNT DOMAIN EMAIL ACME_CA
#   BWGC_IMAGE BWGC_INITIAL BWGC_SIGNER VW_IMAGE VW_INITIAL VW_DELAY_DAYS
#   BACKUP_BUCKET BACKUP_PREFIX BACKUP_KEEP BACKUP_RETENTION_DAYS
CONFIG=${BWGC_CONFIG:-/var/lib/bwgc/config}
# shellcheck disable=SC1090
. "$CONFIG"

STATE=$MOUNT/state
DATA=$MOUNT/data
CADDY=$MOUNT/caddy
BACKUPS=$MOUNT/backups

log() { printf 'bwgc: %s\n' "$*" >&2; }
die() { log "$*"; exit 1; }

require_mount() {
	mountpoint -q "$MOUNT" || die "$MOUNT is not mounted"
}

now() { date -u +%s; }
stamp() { now > "$STATE/$1"; }

# The image a unit runs: repo@sha256:..., from the state file.
digest_of() { cat "$STATE/$1.digest" 2>/dev/null || true; }
set_digest() { # set_digest <unit> <ref>
	cur=$(digest_of "$1")
	if [ -n "$cur" ] && [ "$cur" != "$2" ]; then printf '%s\n' "$cur" > "$STATE/$1.prev"; fi
	printf '%s\n' "$2" > "$STATE/$1.digest.$$" && mv "$STATE/$1.digest.$$" "$STATE/$1.digest"
}

# What a tag points at once pulled, as repo@sha256:...
pulled_digest() { # pulled_digest <repo:tag>
	repo=${1%:*}
	docker image inspect "$1" --format '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null \
		| grep -m1 "^$repo@sha256:"
}

: "${BACKUP_AGE_RECIPIENT:=}"
export BWGC_SIGNER BACKUP_AGE_RECIPIENT

# A job container from the trusted bwgc image: non-root, no capabilities.
job() { # job <docker run options...> -- <bwgc args...>
	opts=
	while [ $# -gt 0 ] && [ "$1" != -- ]; do opts="$opts $1"; shift; done
	[ "${1:-}" = -- ] && shift
	# shellcheck disable=SC2086
	docker run --rm --user 1000:1000 --read-only --cap-drop ALL \
		--security-opt no-new-privileges --pids-limit 100 \
		--log-driver none $opts "$(digest_of bwgc)" bwgc "$@"
}

# Verify with the cosign inside the currently trusted bwgc image.
verify() { # verify <bwgc|vaultwarden> <repo@sha256:...>
	job --network bwgc --memory 192m --tmpfs /tmp -e HOME=/tmp -e BWGC_SIGNER -- "verify-$1" "$2"
}

healthy() { # healthy <unit>
	case "$1" in
	vaultwarden)
		docker exec vaultwarden curl -sf -o /dev/null --max-time 10 http://localhost:8080/alive 2>/dev/null ;;
	bwgc)
		code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 \
			--resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/alive" 2>/dev/null)
		[ "$code" = 200 ] ;;
	esac
}

wait_healthy() { # wait_healthy <unit> <seconds>
	i=0
	while [ "$i" -lt "$2" ]; do
		healthy "$1" && return 0
		sleep 5; i=$((i + 5))
	done
	return 1
}

