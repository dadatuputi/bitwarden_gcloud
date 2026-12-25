# Sourced by the other host scripts. /var/lib/bwgc/config sets:
#   HOST_VERSION MOUNT DOMAIN EMAIL ACME_CA
#   BWGC_IMAGE BWGC_INITIAL BWGC_SIGNER COSIGN_IMAGE VW_IMAGE VW_INITIAL VW_DELAY_DAYS
#   BACKUP_BUCKET BACKUP_PREFIX BACKUP_KEEP BACKUP_RETENTION_DAYS SECRET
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
same() { [ -s "$1" ] && [ "$(cksum < "$1")" = "$(cksum < "$2" 2>/dev/null)" ]; }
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
	img=$(digest_of bwgc); n=$#; past=0
	while [ "$n" -gt 0 ]; do
		a=$1; shift; n=$((n - 1))
		if [ "$past" = 0 ] && [ "$a" = -- ]; then set -- "$@" "$img" bwgc; past=1; else set -- "$@" "$a"; fi
	done
	docker run --rm --user 1000:1000 --read-only --cap-drop ALL \
		--security-opt no-new-privileges --pids-limit 100 --log-driver none "$@"
}

# The first bwgc image is checked by the cosign image the install pinned:
# until it passes, there is no trusted bwgc image to check with.
verify_initial() { # verify_initial <repo@sha256:...>
	docker run --rm --user 1000:1000 --read-only --cap-drop ALL --security-opt no-new-privileges \
		--network bwgc --memory 192m --tmpfs /tmp -e HOME=/tmp --log-driver none "$COSIGN_IMAGE" \
		verify --certificate-identity-regexp "$BWGC_SIGNER" \
		--certificate-oidc-issuer https://token.actions.githubusercontent.com "$1" >/dev/null
}

# Update, backup, check and the OS reboot take turns. A script that another
# one runs inherits the lock.
lock() {
	[ -n "${BWGC_LOCKED:-}" ] && return 0
	exec 9> "${BWGC_RUN:-/run}/bwgc.lock"
	flock -w 10800 9 || die "another bwgc job has held the lock for 3 hours"
	BWGC_LOCKED=1; export BWGC_LOCKED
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


# The database copy adopt() took before an update goes back in place. The data
# it replaces is moved aside, not deleted.
put_back_copy() {
	aside=$STATE/failed-update-$(date -u +%Y%m%dT%H%M%SZ)
	mkdir -p "$aside" || return 1
	for f in "$DATA"/db.sqlite3 "$DATA"/db.sqlite3-wal "$DATA"/db.sqlite3-shm; do
		[ ! -e "$f" ] || mv "$f" "$aside"/ || return 1
	done
	cp -a "$STATE/precopy"/. "$DATA"/ && same "$STATE/precopy/db.sqlite3" "$DATA/db.sqlite3" || return 1
	log "database from before the update put back; the replaced one is in $aside"
}

# An update cut off by a crash or reboot goes back to the image before it.
recover() { # recover <unit>; the caller holds the lock
	old=$(cat "$STATE/$1.updating")
	log "an update of $1 did not finish; going back to $old"
	if [ "$1" = vaultwarden ] && [ -s "$STATE/precopy/db.sqlite3" ]; then
		put_back_copy || { log "COULD NOT PUT THE DATABASE BACK: the copy is in $STATE/precopy"; return 1; }
	fi
	set_digest "$1" "$old" || return 1
	rm -f "$STATE/$1.prev" "$STATE/$1.updating"
}

# Vaultwarden's secrets are one Secret Manager secret, read at each start into
# one file per key in memory, for Vaultwarden's KEY_FILE settings: no value
# reaches the disk or docker's container config.
SECRETS=${BWGC_RUN:-/run}/bwgc-secrets
metadata() { curl -sf --max-time 10 -H 'Metadata-Flavor: Google' "http://169.254.169.254/computeMetadata/v1/$1"; }
token() { # sets tok and proj: the vault account's access token and its project
	tok=$(metadata instance/service-accounts/default/token | tr -d ' \n' | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p') || tok=
	proj=$(metadata project/project-id) || proj=
}
# The status line on each blocked country's first firewall rule, written by
# bwgc.sh countries and the weekly Cloud Run job; bwgc.sh names the rules in
# the instance's metadata.
country_status() {
	r=$(curl -s --max-time 10 -H 'Metadata-Flavor: Google' -w '\n%{http_code}' \
		http://169.254.169.254/computeMetadata/v1/instance/attributes/bwgc-country-rules || true)
	case "$(printf '%s\n' "$r" | tail -1)" in
	200) names=$(printf '%s\n' "$r" | sed '$d') ;;
	404) return 0 ;;
	*) echo "bwgc ? unreadable"; return 0 ;;
	esac
	token
	for r in $names; do
		c=${r%-1}; c=${c##*-}
		curl -sf --max-time 20 -H "Authorization: Bearer $tok" \
			"https://compute.googleapis.com/compute/v1/projects/$proj/global/firewalls/$r?fields=description" \
			| sed -n 's/.*"description": *"\(bwgc [a-z][a-z] [^"]*\)".*/\1/p' | grep . || echo "bwgc $c unreadable"
	done
}
rm_secrets() { for d; do [ ! -d "$d" ] || chmod -R u+w "$d"; rm -rf "$d"; done; }
fetch_secrets() {
	fails=${BWGC_RUN:-/run}/bwgc-secrets.fails
	n=$(cat "$fails" 2>/dev/null || echo 0)
	[ "$n" -eq 0 ] || [ -d "$SECRETS" ] || sleep $((n < 10 ? n * 30 : 300))
	token
	resp=
	if [ -n "$tok" ] && [ -n "$proj" ]; then
		resp=$(curl -sf --max-time 20 -H "Authorization: Bearer $tok" \
			"https://secretmanager.googleapis.com/v1/projects/$proj/secrets/$SECRET/versions/latest:access") || resp=
	fi
	data=$(printf '%s' "$resp" | tr -d ' \n' | sed -n 's/.*"data":"\([^"]*\)".*/\1/p')
	if [ -z "$data" ]; then
		echo $((n + 1)) > "$fails"
		log "could not read secret $SECRET from Secret Manager (try $((n + 1)))"
		return 1
	fi
	new=$SECRETS.new; rm_secrets "$new"
	(
		umask 077; mkdir "$new"
		printf '%s' "$data" | base64 -d | while IFS= read -r kv || [ -n "$kv" ]; do
			case "$kv" in *=*) ;; *) continue ;; esac
			k=${kv%%=*}
			case "$k" in ""|*[!A-Z0-9_]*) continue ;; esac
			printf '%s' "${kv#*=}" > "$new/$k"
		done
		chown -R 1000:1000 "$new"; chmod 0500 "$new"; chmod 0400 "$new"/* 2>/dev/null || true
	) || { rm_secrets "$new"; log "could not write the secrets"; return 1; }
	rm_secrets "$SECRETS.old"; [ ! -d "$SECRETS" ] || mv "$SECRETS" "$SECRETS.old"
	mv "$new" "$SECRETS"; rm_secrets "$SECRETS.old"; rm -f "$fails"
}

# The mail settings and the sign-up setting, not the vault's other secrets;
# the password stays a file, mounted by secret_mount.
mail_env() { # mail_env <file>
	grep -E '^(SMTP_[A-Z_]+|ALERT_EMAIL|SIGNUPS_ALLOWED)=' "$MOUNT/vaultwarden.env" | grep -v '^SMTP_PASSWORD=' > "$1" || true
	[ ! -f "$SECRETS/SMTP_PASSWORD" ] || echo "SMTP_PASSWORD_FILE=/run/secrets/SMTP_PASSWORD" >> "$1"
}
secret_mount() { [ ! -f "$SECRETS/SMTP_PASSWORD" ] || echo "-v $SECRETS/SMTP_PASSWORD:/run/secrets/SMTP_PASSWORD:ro"; }

mail_test() { # mail_test <code>: as the weekly check would send it
	[ -d "$SECRETS" ] || fetch_secrets || return 1
	f=$(mktemp "${BWGC_RUN:-/run}/bwgc-mail.XXXXXX")
	mail_env "$f"
	rc=0
	# shellcheck disable=SC2046
	job --network bwgc --memory 64m --tmpfs /tmp --env-file "$f" $(secret_mount) -e "DOMAIN=$DOMAIN" -- mail-test "$1" || rc=$?
	rm -f "$f"
	return "$rc"
}
