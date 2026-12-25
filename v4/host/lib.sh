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

# The vault's settings are the instance's vault-settings metadata, read at each
# start of Vaultwarden. Settings with a wrong line, or that Vaultwarden refuses
# (exit 12), leave the last good ones in use and a problem for the weekly check.
# DOMAIN, EMAIL and ACME_CA there override the install's; the rest is Vaultwarden's.
USE=${BWGC_RUN:-/run}/bwgc-settings.env
REFUSED="Vaultwarden would not start with these settings and its secrets; journalctl -u vaultwarden says why"
setting() { # setting <KEY>: from the settings in use, else from the install
	v=$(sed -n "s/^$1=//p" "$USE" 2>/dev/null | tail -1)
	[ -n "$v" ] || eval "v=\${INSTALL_$1:-}"
	printf '%s' "$v"
}
INSTALL_DOMAIN=$DOMAIN INSTALL_EMAIL=$EMAIL INSTALL_ACME_CA=${ACME_CA:-}
if [ -f "$USE" ]; then
	DOMAIN=$(setting DOMAIN); EMAIL=$(setting EMAIL); ACME_CA=$(setting ACME_CA)
fi
settings_problems() { # stdin: settings. Prints each problem, never a value; fails if any
	awk '
	/^[ \t]*(#|$)/ { next }
	!/^[A-Z][A-Z0-9_]*=/ { print "line " NR ": not KEY=value"; bad = 1; next }
	{ k = $0; sub(/=.*/, "", k); v = substr($0, length(k) + 2) }
	k ~ /(TOKEN|PASSWORD|KEY|SECRET)$/ || k == "DATABASE_URL" { print "line " NR ": " k " belongs in Secret Manager"; bad = 1; next }
	k ~ /^(ROCKET_.*|IP_HEADER|DATA_FOLDER|.*_FILE)$/ { print "line " NR ": " k " is set by bwgc"; bad = 1; next }
	k == "DISABLE_ADMIN_TOKEN" && v ~ /^(true|1)$/ { print "line " NR ": DISABLE_ADMIN_TOKEN would open the admin page to anyone"; bad = 1; next }
	v ~ /^["\047]/ { print "line " NR ": " k " has quotes, which would become part of the value"; bad = 1; next }
	k == "DOMAIN" && v != "" && v !~ /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/ { print "line " NR ": DOMAIN is a host name such as vault.example.com"; bad = 1 }
	k == "EMAIL" && v != "" && v !~ /^[^ @]+@[^ @]+$/ && v != "internal" { print "line " NR ": EMAIL is an address or internal"; bad = 1 }
	k == "ACME_CA" && v != "" && v !~ /^https:\/\/[^ ]+$/ { print "line " NR ": ACME_CA is an https:// address"; bad = 1 }
	seen[k]++ { print "line " NR ": " k " is set twice"; bad = 1 }
	END { exit bad }'
}
points_here() { # points_here <name>: its A record is this instance's address (yes if either can't be read)
	command -v getent >/dev/null || return 0
	ip=$(curl -sf --max-time 10 -H 'Metadata-Flavor: Google' \
		http://169.254.169.254/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip) || return 0
	[ -n "$ip" ] || return 0
	getent ahostsv4 "$1" | awk '{print $1}' | grep -qxF "$ip"
}
read_settings() { # read_settings <file>: empty when the key is unset; fails if unreachable
	code=$(curl -s --max-time 10 -H 'Metadata-Flavor: Google' -o "$1" -w '%{http_code}' \
		http://169.254.169.254/computeMetadata/v1/instance/attributes/vault-settings) || code=000
	case "$code" in 200) ;; 404) : > "$1" ;; *) return 1 ;; esac
}
apply_settings() {
	(
	umask 077
	exec 7> "$USE.lock"; flock 7
	cand=$USE.new
	if ! read_settings "$cand"; then
		rm -f "$cand"
		[ ! -f "$USE" ] || { log "metadata server unreachable; keeping the settings in use"; exit 0; }
		[ -f "$STATE/settings.good" ] || die "could not read vault-settings; systemd tries again"
		cp "$STATE/settings.good" "$USE"; log "metadata server unreachable; using the last good settings"
		exit 0
	fi
	sum=$(cksum < "$cand")
	echo "$sum" > "$USE.seen"
	if p=$(settings_problems < "$cand"); then
		nd=$(sed -n 's/^DOMAIN=//p' "$cand" | tail -1); [ -n "$nd" ] || nd=$INSTALL_DOMAIN
		od=$(sed -n 's/^DOMAIN=//p' "$STATE/settings.good" 2>/dev/null | tail -1); [ -n "$od" ] || od=$INSTALL_DOMAIN
		rm -f "$STATE/settings.dns"
		if [ "$sum" = "$(cat "$STATE/settings.rejected" 2>/dev/null)" ]; then
			p=$REFUSED
		elif [ "$nd" != "$od" ] && ! points_here "$nd"; then
			echo "$nd" > "$STATE/settings.dns"
			p="DOMAIN's A record does not point at this vault's address yet (with Cloudflare, set it to DNS only, proxy off); the vault switches within an hour of it doing so"
		else
			mv "$cand" "$USE"; rm -f "$STATE/settings.problem"
			exit 0
		fi
	fi
	rm -f "$cand"
	printf '%s\n' "$p" > "$STATE/settings.problem"
	log "vault-settings not applied: $(printf '%s' "$p" | paste -sd ';' -)"
	if [ -f "$STATE/settings.good" ]; then cp "$STATE/settings.good" "$USE"; log "using the last good settings"
	else : > "$USE"; log "using the install's domain and Vaultwarden's defaults"; fi
	)
}
caddy_env() { printf 'DOMAIN=%s\nEMAIL=%s\nACME_CA=%s\n' "$(setting DOMAIN)" "$(setting EMAIL)" "$(setting ACME_CA)"; }

# The mail settings and the sign-up setting, not the vault's other secrets;
# the password stays a file, mounted by secret_mount.
mail_env() { # mail_env <file>
	src=$USE; [ -f "$src" ] || src=$STATE/settings.good
	grep -E '^(SMTP_[A-Z_]+|ALERT_EMAIL|SIGNUPS_ALLOWED)=' "$src" 2>/dev/null > "$1" || true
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
