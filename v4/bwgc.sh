#!/bin/sh
# bitwarden_gcloud v4. Run from Cloud Shell, or anywhere gcloud is signed in.
#
#   bwgc.sh install    --domain vault.example.com --email you@example.com
#   bwgc.sh migrate    --instance OLD          any earlier install to v4
#   bwgc.sh rollback   --instance NEW --to OLD  back to the v3 instance
#   bwgc.sh restore    --instance NAME --from gs://BUCKET/OBJECT | FILE
#   bwgc.sh upgrade-os --instance NAME         newest COS, newest host config
#   bwgc.sh status     --instance NAME [--alert-email ADDR]   (ADDR: set up the outage alert)
#   bwgc.sh env        --instance NAME show | set KEY=VALUE... | unset KEY...
#   bwgc.sh countries  --instance NAME [cn,au | off]   drop HTTPS from these countries
#   bwgc.sh mail       --instance NAME         set up mail and prove it with a code
#   bwgc.sh print-cloud-config [install options]
#
# Common options: --project P --zone Z --account A --yes --no-iap
set -eu

V4_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
export V4_DIR
. "$V4_DIR/lib-cloud-config.sh"

. "$V4_DIR/release.env"
BWGC_IMAGE=$BWGC_REPO:$BWGC_CHANNEL
VW_IMAGE=ghcr.io/dani-garcia/vaultwarden:latest-alpine
VW_DELAY_DAYS=3
VW_INITIAL=
BWGC_INITIAL=
MOUNT=/mnt/disks/bwgc
REBOOT_TIME=06:00
BACKUP_TIME=02:00
BACKUP_KEEP=7
BACKUP_RETENTION_DAYS=90
BACKUP_PREFIX=
BACKUP_AGE_RECIPIENT=
ACME_CA=
DOMAIN=
EMAIL=

PROJECT=
ZONE=
ACCOUNT=
ASSUME_YES=0
IAP=1
NAME=
INSTANCE=
TO_INSTANCE=
DISK_NAME=
DISK_SIZE=15GB
TAG=bwgc
SA=
BUCKET=
NO_BUCKET=0
BUCKET_RETENTION_DAYS=30
STATIC_IP=1
LABELS=
IMAGE_FAMILY=
FROM=
AGE_IDENTITY=
DROP_TUNNEL=0
ALERT_TO=
DROP_BACKUP_METHOD=0
DELETE_OLD=0
VS=

say() { printf '\n=== %s\n' "$*"; }
die() { printf 'bwgc.sh: %s\n' "$*" >&2; exit 1; }
confirm() {
	[ "$ASSUME_YES" -eq 1 ] && return 0
	printf '%s [y/N] ' "$1"
	read -r a </dev/tty || a=
	case "$a" in y|Y|yes) ;; *) die "stopped" ;; esac
}

gc() { gcloud ${PROJECT:+--project "$PROJECT"} ${ACCOUNT:+--account "$ACCOUNT"} --quiet "$@"; }

vm() { # vm <instance> <command>; stdin goes to the command
	if [ "$IAP" -eq 1 ]; then
		gc compute ssh "$1" --zone "$ZONE" --tunnel-through-iap --command "$2" -- -o LogLevel=ERROR
	else
		gc compute ssh "$1" --zone "$ZONE" --command "$2" -- -o LogLevel=ERROR
	fi
}
vm_old() { # v3 instances: no OS Login, port 22 on their own address
	gc compute ssh "$1" --zone "$ZONE" --command "$2" -- -o LogLevel=ERROR
}

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

CMD=${1:-}; [ $# -gt 0 ] && shift
case "$CMD" in -h|--help|"") usage ;; esac
while [ $# -gt 0 ]; do
	case "$1" in
	--project) PROJECT=$2; shift 2 ;;
	--zone) ZONE=$2; shift 2 ;;
	--account) ACCOUNT=$2; shift 2 ;;
	--yes) ASSUME_YES=1; shift ;;
	--no-iap) IAP=0; shift ;;
	--name) NAME=$2; shift 2 ;;
	--instance) INSTANCE=$2; shift 2 ;;
	--to) TO_INSTANCE=$2; shift 2 ;;
	--domain) DOMAIN=$2; shift 2 ;;
	--email) EMAIL=$2; shift 2 ;;
	--alert-email) ALERT_TO=$2; shift 2 ;;
	--acme-ca) ACME_CA=$2; shift 2 ;;
	--disk-name) DISK_NAME=$2; shift 2 ;;
	--disk-size) DISK_SIZE=$2; shift 2 ;;
	--tag) TAG=$2; shift 2 ;;
	--service-account) SA=$2; shift 2 ;;
	--bucket) BUCKET=$2; shift 2 ;;
	--no-bucket) NO_BUCKET=1; shift ;;
	--bucket-retention-days) BUCKET_RETENTION_DAYS=$2; shift 2 ;;
	--backup-days) BACKUP_RETENTION_DAYS=$2; shift 2 ;;
	--backup-keep) BACKUP_KEEP=$2; shift 2 ;;
	--backup-time) BACKUP_TIME=$2; shift 2 ;;
	--age-recipient) BACKUP_AGE_RECIPIENT=$2; shift 2 ;;
	--no-static-ip) STATIC_IP=0; shift ;;
	--labels) LABELS=$2; shift 2 ;;
	--image-family) IMAGE_FAMILY=$2; shift 2 ;;
	--reboot-time) REBOOT_TIME=$2; shift 2 ;;
	--image) BWGC_IMAGE=$2; shift 2 ;;
	--image-digest) BWGC_INITIAL=$2; shift 2 ;;
	--signer) BWGC_SIGNER=$2; shift 2 ;;
	--vaultwarden-image) VW_IMAGE=$2; shift 2 ;;
	--vaultwarden-digest) VW_INITIAL=$2; shift 2 ;;
	--vaultwarden-delay-days) VW_DELAY_DAYS=$2; shift 2 ;;
	--from) FROM=$2; shift 2 ;;
	--age-identity) AGE_IDENTITY=$2; shift 2 ;;
	--drop-tunnel) DROP_TUNNEL=1; shift ;;
	--drop-backup-method) DROP_BACKUP_METHOD=1; shift ;;
	--delete-old) DELETE_OLD=1; shift ;;
	--) shift; break ;;
	-h|--help) usage ;;
	-*) die "unknown option: $1" ;;
	*) break ;;
	esac
done

[ "$CMD" = print-cloud-config ] || command -v gcloud >/dev/null 2>&1 || die "gcloud not found; run this from Cloud Shell"
[ -n "$PROJECT" ] || PROJECT=$(gcloud config get project 2>/dev/null || true)
[ -n "$PROJECT" ] || [ "$CMD" = print-cloud-config ] || die "no project: pass --project"

valid() { # valid <what> <value> <pattern>
	case "$2" in $3) return 0 ;; esac
	die "$1 is not valid: $2"
}
valid_name() { case "$2" in [a-z]*) ;; *) die "$1 must start with a letter: $2" ;; esac
	case "$2" in *[!a-z0-9-]*) die "$1 takes lowercase letters, digits and hyphens: $2" ;; esac; }
need_zone() { [ -n "$ZONE" ] || die "pass --zone"; REGION=${ZONE%-*}; }

# --- images -----------------------------------------------------------------
# Tag to digest through the registry API, so nothing needs docker or cosign here.
resolve_digest() { # resolve_digest <registry/name:tag> -> registry/name@sha256:...
	ref=$1; host=${ref%%/*}; rest=${ref#*/}; name=${rest%:*}; tag=${rest##*:}
	accept='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
	url="https://$host/v2/$name/manifests/$tag"
	hdrs=$(curl -sSI --max-time 30 -H "Accept: $accept" "$url") || return 1
	auth=
	if printf '%s' "$hdrs" | grep -q '^HTTP/[0-9.]* 401'; then
		chal=$(printf '%s' "$hdrs" | tr -d '\r' | sed -n 's/^[Ww][Ww][Ww]-[Aa]uthenticate: *Bearer *//p')
		realm=$(printf '%s' "$chal" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
		service=$(printf '%s' "$chal" | sed -n 's/.*service="\([^"]*\)".*/\1/p')
		token=$(curl -sS --max-time 30 "$realm?service=$service&scope=repository:$name:pull" \
			| sed -n 's/.*"token" *: *"\([^"]*\)".*/\1/p')
		auth="Authorization: Bearer $token"
		hdrs=$(curl -sSI --max-time 30 -H "Accept: $accept" -H "$auth" "$url") || return 1
	fi
	d=$(printf '%s' "$hdrs" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *//p')
	case "$d" in sha256:????????????????????????????????????????????????????????????????) ;; *) return 1 ;; esac
	printf '%s/%s@%s\n' "$host" "$name" "$d"
}

# --- COS --------------------------------------------------------------------
newest_cos_family() {
	gc compute images list --project cos-cloud --filter='family~^cos-[0-9]+-lts$' \
		--format='value(family)' 2>/dev/null | sort -u -t- -k2,2nr | while IFS= read -r fam; do
		if gc compute images describe-from-family "$fam" --project cos-cloud --zone "$ZONE" \
			--format='value(name)' >/dev/null 2>&1; then printf '%s\n' "$fam"; break; fi
	done
}

# --- settings kept in instance metadata ----------------------------------------
SETTINGS_KEYS="DISK_NAME MOUNT REBOOT_TIME DOMAIN EMAIL ACME_CA BWGC_IMAGE BWGC_SIGNER VW_IMAGE VW_DELAY_DAYS BACKUP_BUCKET BACKUP_PREFIX BACKUP_KEEP BACKUP_RETENTION_DAYS BACKUP_TIME BACKUP_AGE_RECIPIENT TAG"
emit_settings() {
	for k in $SETTINGS_KEYS; do eval "v=\${$k:-}"; printf '%s=%s\n' "$k" "$(sq "$v")"; done
}
load_settings() { # load_settings <instance>
	s=$(gc compute instances describe "$1" --zone "$ZONE" --format='value(metadata.items.bwgc-settings)') \
		|| die "could not read $1"
	[ -n "$s" ] || die "$1 has no bwgc-settings metadata: not a v4 instance"
	for k in $SETTINGS_KEYS; do
		v=$(printf '%s\n' "$s" | sed -n "s/^$k='\(.*\)'\$/\1/p" | sed "s/'\\\\''/'/g")
		eval "$k=\$v"
	done
}

# The vault-settings metadata: the template with its hints, KEY=value lines merged in.
merge_settings() { # merge_settings set|unset <settings file> < KEY=value lines
	while IFS= read -r kv; do
		[ -n "$kv" ] || continue
		k=${kv%%=*}
		case "$k" in ""|*[!A-Z0-9_]*) die "not a variable name: $k" ;; esac
		if grep -q "^$k=" "$2"; then
			K=$k KV=$kv OP=$1 awk \
				'index($0, ENVIRON["K"] "=") == 1 { if (ENVIRON["OP"] == "set" && !d) print ENVIRON["KV"]; d = 1; next } { print }' "$2"
		elif [ "$1" = set ]; then
			# below its commented example, if the template has one
			K=$k KV=$kv awk '{ print } !d && $0 ~ "^# ?" ENVIRON["K"] "=" { print ENVIRON["KV"]; d = 1 } END { if (!d) print ENVIRON["KV"] }' "$2"
		else
			cat "$2"
		fi > "$2.tmp"
		mv "$2.tmp" "$2"
	done
}
new_settings() { # -> VS: the template with this install's values
	VS=$(mktemp)
	cp "$V4_DIR/vault-settings.env" "$VS"
	printf 'DOMAIN=%s\nEMAIL=%s\n%s\n' "$DOMAIN" "$EMAIL" "${ACME_CA:+ACME_CA=$ACME_CA}" | merge_settings set "$VS"
}
read_vault_settings() { # read_vault_settings <instance> -> VS; empty if it has none
	VS=$(mktemp)
	gc compute instances describe "$1" --zone "$ZONE" --format='value(metadata.items.vault-settings)' > "$VS" \
		|| die "could not read $1"
}

# --- shared resources ----------------------------------------------------------
ensure_sa() {
	[ -n "$SA" ] || SA="bwgc-vault@$PROJECT.iam.gserviceaccount.com"
	if gc iam service-accounts describe "$SA" >/dev/null 2>&1; then
		echo "service account $SA exists"
	else
		gc iam service-accounts create "${SA%%@*}" --display-name "bitwarden_gcloud vault (no project roles)" >/dev/null
		echo "created service account $SA, with no project roles"
	fi
}

ensure_bucket() {
	if [ "$NO_BUCKET" -eq 1 ]; then BACKUP_BUCKET=; return 0; fi
	[ -n "$BUCKET" ] || BUCKET="bwgc-backups-$PROJECT"
	BACKUP_BUCKET=$BUCKET
	if gc storage buckets describe "gs://$BUCKET" >/dev/null 2>&1; then
		echo "bucket gs://$BUCKET exists; leaving its settings alone"
	else
		gc storage buckets create "gs://$BUCKET" --location "$REGION" --default-storage-class STANDARD \
			--uniform-bucket-level-access --public-access-prevention \
			${BUCKET_RETENTION_DAYS:+$( [ "$BUCKET_RETENTION_DAYS" -gt 0 ] && echo "--retention-period ${BUCKET_RETENTION_DAYS}d")} >/dev/null
		lc=$(mktemp)
		printf '{"rule":[{"action":{"type":"Delete"},"condition":{"age":%s}}]}\n' "$BACKUP_RETENTION_DAYS" > "$lc"
		gc storage buckets update "gs://$BUCKET" --lifecycle-file "$lc" >/dev/null
		rm -f "$lc"
		echo "created gs://$BUCKET in $REGION: deletes after $BACKUP_RETENTION_DAYS days, nothing deletable for $BUCKET_RETENTION_DAYS"
	fi
	grant "let $SA create objects in gs://$BUCKET" storage buckets add-iam-policy-binding "gs://$BUCKET" \
		--member "serviceAccount:$SA" --role roles/storage.objectCreator
	echo "$SA can create objects in gs://$BUCKET and nothing else"
}

# A new service account can take a minute to be visible to IAM.
ungrant() { # ungrant <service account> <project role>; retried when IAM reports a concurrent change
	for i in 1 2 3 4 5 6; do
		out=$(gc projects remove-iam-policy-binding "$PROJECT" --member "serviceAccount:$1" \
			--role "projects/$PROJECT/roles/$2" --all 2>&1 >/dev/null) && return 0
		case "$out" in *"concurrent policy changes"*) sleep $((5 + i * 2)) ;; *) return 0 ;; esac
	done
}
grant() { # grant <what> <gcloud args...>
	what=$1; shift
	err=$(mktemp); i=0
	until gc "$@" >/dev/null 2>"$err"; do
		i=$((i + 1))
		if [ "$i" -ge 18 ] || ! grep -q 'does not exist\|concurrent policy changes' "$err"; then
			cat "$err" >&2; rm -f "$err"; die "could not $what"
		fi
		[ "$i" -gt 1 ] || ! grep -q 'does not exist' "$err" || echo "waiting for the new service account to appear..."
		sleep $((5 + i * 2))
	done
	rm -f "$err"
}

# Vaultwarden's secrets: one Secret Manager secret, readable by the vault's
# account alone, read into memory at each start.
ensure_secret() {
	SECRET=$TAG-secrets
	gc services list --enabled --format='value(config.name)' | grep -qx secretmanager.googleapis.com \
		|| gc services enable secretmanager.googleapis.com >/dev/null
	if gc secrets describe "$SECRET" >/dev/null 2>&1; then
		echo "secret $SECRET exists"
	else
		printf '# set with: bwgc.sh env set SMTP_PASSWORD=...\n' \
			| gc secrets create "$SECRET" --replication-policy automatic --data-file - >/dev/null
		echo "created secret $SECRET in Secret Manager"
	fi
	grant "let $SA read $SECRET" secrets add-iam-policy-binding "$SECRET" --member "serviceAccount:$SA" \
		--role roles/secretmanager.secretAccessor
	echo "$SA can read $SECRET and no other secret"
}

ensure_firewall() {
	if ! gc compute firewall-rules describe "$TAG-allow-web" >/dev/null 2>&1; then
		gc compute firewall-rules create "$TAG-allow-web" --allow tcp:80,tcp:443 \
			--source-ranges 0.0.0.0/0 --target-tags "$TAG" >/dev/null
		echo "created firewall rule $TAG-allow-web (80, 443)"
	fi
	if ! gc compute firewall-rules describe "$TAG-allow-iap-ssh" >/dev/null 2>&1; then
		gc compute firewall-rules create "$TAG-allow-iap-ssh" --allow tcp:22 \
			--source-ranges 35.235.240.0/20 --target-tags "$TAG" >/dev/null
		echo "created firewall rule $TAG-allow-iap-ssh (22 from Google's IAP range only)"
	fi
}

# VPC firewall rules (free) drop HTTPS from the listed countries before it
# reaches the instance, so scanners there get no reply and cause no billed
# outbound traffic. Port 80 stays open for Let's Encrypt. The lists are
# ipdeny.com's. The section between the two markers runs here and, every
# week, in a Cloud Run job with its own service account, so the vault itself
# never holds a right to change the firewall. The first rule of each country
# carries a status line that the vault's weekly check reads and mails about.
# --- country block -------------------------------------------------------------
CB_URL=${BWGC_CB_URL:-https://www.ipdeny.com/ipblocks/data/aggregated}
cb_rules() { gc compute firewall-rules list --filter="name~^$TAG-block-$1" --format="$2"; }
cb_apply() { # cb_apply <codes> <target service account>: changes nothing unless every list looks right
	tmp=$(mktemp -d); keep=' '; bad=; today=$(date -u +%F)
	for c in $1; do
		curl -fsS --max-time 60 "$CB_URL/$c-aggregated.zone" | tr -d '\r' | grep -E '^[0-9.]+/[0-9]+$' | sort > "$tmp/$c" || true
		cb_rules "$c-" 'value(sourceRanges.list())' | tr ',;' '\n\n' | grep . | sort > "$tmp/$c.now" || true
		now=$(wc -l < "$tmp/$c.now" | tr -d ' '); got=$(wc -l < "$tmp/$c" | tr -d ' ')
		share=$(awk -F/ '{ n += 2 ^ (32 - $2) } END { printf "%d", n * 100 / 2 ^ 32 }' "$tmp/$c")
		why=
		# A broken list must not turn into a block on everyone.
		if [ "$got" -eq 0 ]; then why="could not fetch the list for $c from $CB_URL"
		elif [ "$share" -ge 50 ]; then why="the list for $c covers $share% of all IPv4 addresses"
		elif [ "$now" -gt 0 ] && [ "$got" -gt $((now * 3 / 2)) ] && [ -z "${BWGC_CB_FORCE:-}" ]; then
			why="the list for $c grew from $now to $got ranges; to accept it, run bwgc.sh countries again with BWGC_CB_FORCE=1"
		fi
		[ -n "$why" ] || continue
		echo "kept the rules for $c: $why" >&2; bad=1
		old=$(cb_rules "$c-1\$" 'value(description)' || true)
		[ "$now" -eq 0 ] || gc compute firewall-rules update "$TAG-block-$c-1" --description "${old%% kept=*} kept=$today $why" >/dev/null
	done
	if [ -n "$bad" ]; then rm -rf "$tmp"; return 1; fi
	for c in $1; do
		changed=$today
		if cmp -s "$tmp/$c" "$tmp/$c.now"; then
			changed=$(cb_rules "$c-1\$" 'value(description)' | sed -n 's/.* changed=\([0-9-]*\).*/\1/p')
		fi
		got=$(wc -l < "$tmp/$c" | tr -d ' ')
		split -l 4000 "$tmp/$c" "$tmp/$c.part."
		n=0
		for part in "$tmp/$c.part."*; do
			n=$((n + 1)); r=$TAG-block-$c-$n; keep="$keep$r "
			d=; [ "$n" -gt 1 ] || d="bwgc $c ranges=$got checked=$today changed=$changed"
			if [ -n "$(cb_rules "$c-$n\$" 'value(name)')" ]; then
				gc compute firewall-rules update "$r" --source-ranges "$(paste -sd, "$part")" \
					--target-service-accounts "$2" --description "$d" >/dev/null || { rm -rf "$tmp"; return 1; }
			else
				gc compute firewall-rules create "$r" --direction INGRESS --action deny --rules tcp:443 --priority 900 \
					--source-ranges "$(paste -sd, "$part")" --target-service-accounts "$2" --description "$d" >/dev/null \
					|| { rm -rf "$tmp"; return 1; }
			fi
		done
		echo "the firewall drops HTTPS from $c: $got address ranges in $n rule(s)"
	done
	for r in $(cb_rules "" 'value(name)'); do
		case "$keep" in *" $r "*) ;; *) gc compute firewall-rules delete "$r" >/dev/null || return 1; echo "deleted firewall rule $r" ;; esac
	done
	rm -rf "$tmp"
}
cb_job() { # the weekly Cloud Run job's entry point
	set -eu
	gc() { gcloud --project "$PROJECT" --quiet "$@"; }
	i=0
	until gcloud auth print-access-token >/dev/null 2>&1; do
		i=$((i + 1)); [ "$i" -lt 12 ] || break; sleep 5
	done
	cb_apply "$CODES" "$TARGET_SA"
}
# --- end of the country block ----------------------------------------------------

CB_IMAGE=${BWGC_CB_IMAGE:-registry-1.docker.io/google/cloud-sdk:alpine}
CB_SCHEDULE=${BWGC_CB_SCHEDULE:-17 3 * * 0}
cb_names() {
	CB_JOB=$TAG-countries
	CB_SA=${BWGC_CB_SA:-$(printf '%s' "$TAG-countries" | cut -c1-30 | sed 's/-*$//')@$PROJECT.iam.gserviceaccount.com}
}
CB_READ=compute.firewalls.get
CB_WRITE=compute.firewalls.create,compute.firewalls.delete,compute.firewalls.get,compute.firewalls.list,compute.firewalls.update,compute.networks.updatePolicy,compute.globalOperations.get
ensure_role() { # ensure_role <id> <title> <permissions>: left alone when it already holds exactly those
	have=$(gc iam roles describe "$1" --project "$PROJECT" --format='value(deleted,includedPermissions.list())' 2>/dev/null) || have=missing
	want=$(printf '%s' "$3" | tr , '\n' | sort | paste -sd, -)
	case "$have" in
	missing) gc iam roles create "$1" --project "$PROJECT" --title "$2" --permissions "$3" --stage GA >/dev/null ;;
	*True*) gc iam roles undelete "$1" --project "$PROJECT" >/dev/null
		gc iam roles update "$1" --project "$PROJECT" --permissions "$3" >/dev/null ;;
	*) [ "$(printf '%s' "$have" | tr ',\t' '\n\n' | grep '\.' | sort | paste -sd, -)" = "$want" ] \
		|| gc iam roles update "$1" --project "$PROJECT" --permissions "$3" >/dev/null ;;
	esac
}
cb_job_ensure() { # cb_job_ensure <codes> <vault service account> <instance>
	cb_names
	for api in run.googleapis.com cloudscheduler.googleapis.com; do
		gc services list --enabled --format='value(config.name)' | grep -qx "$api" || gc services enable "$api" >/dev/null
	done
	[ -n "${BWGC_CB_SA:-}" ] || gc iam service-accounts describe "$CB_SA" >/dev/null 2>&1 \
		|| gc iam service-accounts create "${CB_SA%%@*}" --display-name "bitwarden_gcloud weekly country list refresh" >/dev/null
	ensure_role bwgcCountryBlock "bitwarden_gcloud country block" "$CB_WRITE"
	ensure_role bwgcFirewallReader "bitwarden_gcloud firewall reader" "$CB_READ"
	# Only rules named $TAG-block-*: the allow rules and anything else stay out of reach.
	cond=$(mktemp)
	printf "title: %s-block rules only\nexpression: >-\n  resource.type != 'compute.googleapis.com/Firewall' || resource.name.startsWith('projects/%s/global/firewalls/%s-block-')\n" \
		"$TAG" "$PROJECT" "$TAG" > "$cond"
	grant "let $CB_SA change the block rules" projects add-iam-policy-binding "$PROJECT" \
		--member "serviceAccount:$CB_SA" --role "projects/$PROJECT/roles/bwgcCountryBlock" --condition-from-file "$cond"
	grant "let $2 read the block rules" projects add-iam-policy-binding "$PROJECT" \
		--member "serviceAccount:$2" --role "projects/$PROJECT/roles/bwgcFirewallReader" --condition-from-file "$cond"
	rm -f "$cond"
	case "$CB_IMAGE" in
	*@sha256:*) digest=$CB_IMAGE ;;
	*) digest=$(resolve_digest "$CB_IMAGE") || die "could not look up $CB_IMAGE"; digest=${digest#registry-1.docker.io/} ;;
	esac
	code=$(sed -n '/^# --- country block ---/,/^# --- end of the country block ---/p' "$0" | base64 | tr -d '\n')
	gc run jobs deploy "$CB_JOB" --region "$REGION" --image "$digest" --service-account "$CB_SA" \
		--cpu 1 --memory 512Mi --max-retries 1 --task-timeout 15m --command sh \
		--args '-c,echo "$CB_CODE" | base64 -d > /tmp/cb.sh && . /tmp/cb.sh && cb_job' \
		--set-env-vars "CB_CODE=$code,PROJECT=$PROJECT,TAG=$TAG,CODES=$1,TARGET_SA=$2,BWGC_CB_URL=$CB_URL" >/dev/null
	grant "let $CB_SA start $CB_JOB" run jobs add-iam-policy-binding "$CB_JOB" --region "$REGION" \
		--member "serviceAccount:$CB_SA" --role roles/run.invoker
	verb=create; gc scheduler jobs describe "$CB_JOB" --location "$REGION" >/dev/null 2>&1 && verb=update
	gc scheduler jobs "$verb" http "$CB_JOB" --location "$REGION" --schedule "$CB_SCHEDULE" --time-zone Etc/UTC \
		--uri "https://run.googleapis.com/v2/projects/$PROJECT/locations/$REGION/jobs/$CB_JOB:run" --http-method POST \
		--oauth-service-account-email "$CB_SA" >/dev/null
	gc compute instances add-metadata "$3" --zone "$ZONE" \
		--metadata "bwgc-country-rules=$(for c in $1; do printf '%s\n' "$TAG-block-$c-1"; done | paste -sd' ' -)" >/dev/null
	echo "the Cloud Run job $CB_JOB refreshes the lists every week ($CB_SCHEDULE UTC), as $CB_SA, with $digest"
}
cb_job_remove() { # cb_job_remove <vault service account> <instance>
	cb_names
	gc scheduler jobs delete "$CB_JOB" --location "$REGION" >/dev/null 2>&1 && echo "deleted the schedule $CB_JOB" || true
	gc run jobs delete "$CB_JOB" --region "$REGION" >/dev/null 2>&1 && echo "deleted the Cloud Run job $CB_JOB" || true
	ungrant "$CB_SA" bwgcCountryBlock
	[ -z "${1:-}" ] || ungrant "$1" bwgcFirewallReader
	[ -z "${2:-}" ] || gc compute instances remove-metadata "$2" --zone "$ZONE" --keys bwgc-country-rules >/dev/null 2>&1 || true
	[ -n "${BWGC_CB_SA:-}" ] || { gc iam service-accounts delete "$CB_SA" >/dev/null 2>&1 && echo "deleted service account $CB_SA"; } || true
}
country_firewall() { # country_firewall <instance> <cn,au | off>
	codes=$(printf '%s' "$2" | tr 'A-Z,\t' 'a-z  ' | tr -s ' ' | sed 's/^ //; s/ $//')
	[ "$codes" != off ] || codes=
	for c in $codes; do
		case "$c" in [a-z][a-z]) ;; *) die "not a two-letter country code: $c" ;; esac
	done
	load_settings "$1"
	sa=$(gc compute instances describe "$1" --zone "$ZONE" --format='value(serviceAccounts[0].email)')
	other=$(cb_rules "" 'value(targetServiceAccounts.list())' | tr ',;' '\n\n' | grep -v -x -F "$sa" | grep . | head -1 || true)
	[ -z "$other" ] || die "the country block serves one instance per project, and $other has it: run 'countries off' for that instance first"
	cb_apply "$codes" "$sa" || die "the firewall rules were not all written (above)"
	if [ -z "$codes" ]; then
		cb_job_remove "$sa" "$1"
		echo "the firewall blocks no countries"
		return 0
	fi
	cb_job_ensure "$codes" "$sa" "$1"
	echo "running $CB_JOB once to check it works..."
	gc run jobs execute "$CB_JOB" --region "$REGION" --wait >/dev/null \
		|| echo "WARNING: $CB_JOB failed; its log: gcloud logging read 'resource.labels.job_name=$CB_JOB' --limit 20" >&2
}

# Google checks https://DOMAIN/alive from three US locations every 15 minutes
# and mails ALERT_TO when it fails: the outage alert the instance can't send.
ensure_uptime() { # ensure_uptime <instance>
	[ -n "$ALERT_TO" ] || { echo "no --alert-email: no outage alert set up"; return 0; }
	# Set up only once the name reaches the vault, or every new install gets an alert.
	# Through Google's public resolver too: this machine's may still hold a lookup made before the record existed.
	if [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 15 "https://$DOMAIN/alive" 2>/dev/null)" != 200 ] \
		&& [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 15 --doh-url https://dns.google/dns-query "https://$DOMAIN/alive" 2>/dev/null)" != 200 ]; then
		echo "https://$DOMAIN/alive does not answer yet. Once your DNS record points at the vault, set up the"
		echo "outage alert with: bwgc.sh status --instance $1 --alert-email $ALERT_TO"
		return 0
	fi
	gc services list --enabled --format='value(config.name)' | grep -qx monitoring.googleapis.com \
		|| gc services enable monitoring.googleapis.com >/dev/null
	name="bwgc $1 ($DOMAIN)"
	id=$(gc monitoring uptime list-configs --filter="displayName=\"$name\"" --format='value(name)' | head -1)
	if [ -z "$id" ]; then
		id=$(gc monitoring uptime create "$name" --resource-type=uptime-url \
			--resource-labels="host=$DOMAIN,project_id=$PROJECT" --protocol=https --path=/alive --validate-ssl=true \
			--period=15 --regions=usa-iowa,usa-oregon,usa-virginia --format='value(name)')
	fi
	[ -n "$id" ] || return 1
	ch=$(gc beta monitoring channels list --filter="labels.email_address=\"$ALERT_TO\"" --format='value(name)' | head -1)
	[ -n "$ch" ] || ch=$(gc beta monitoring channels create --type=email --display-name="bwgc alerts" \
		--channel-labels="email_address=$ALERT_TO" --format='value(name)')
	[ -n "$ch" ] || return 1
	if [ -z "$(gc monitoring policies list --filter="displayName=\"$name is down\"" --format='value(name)')" ]; then
		gc monitoring policies create --notification-channels="$ch" --policy="$(cat <<EOF
{"displayName": "$name is down", "combiner": "OR",
 "conditions": [{"displayName": "/alive fails",
  "conditionThreshold": {
   "filter": "metric.type=\"monitoring.googleapis.com/uptime_check/check_passed\" AND resource.type=\"uptime_url\" AND metric.label.check_id=\"${id##*/}\"",
   "aggregations": [{"alignmentPeriod": "1200s", "perSeriesAligner": "ALIGN_NEXT_OLDER",
     "crossSeriesReducer": "REDUCE_COUNT_FALSE", "groupByFields": ["resource.label.*"]}],
   "comparison": "COMPARISON_GT", "thresholdValue": 1, "duration": "600s", "trigger": {"count": 1}}}]}
EOF
)" >/dev/null
	fi
	echo "Google checks https://$DOMAIN/alive and its certificate every 15 minutes and mails $ALERT_TO when either fails"
}

ensure_address() { # ensure_address <name> -> sets ADDRESS
	ADDRESS=
	[ "$STATIC_IP" -eq 1 ] || return 0
	if ! gc compute addresses describe "$1" --region "$REGION" >/dev/null 2>&1; then
		gc compute addresses create "$1" --region "$REGION" >/dev/null
	fi
	ADDRESS=$1
}

resolve_images() {
	if [ -z "$BWGC_INITIAL" ]; then
		BWGC_INITIAL=$(resolve_digest "$BWGC_IMAGE") || die "could not resolve $BWGC_IMAGE"
	fi
	case "$BWGC_INITIAL" in *@sha256:*) ;; *) die "--image-digest takes repo@sha256:..." ;; esac
	echo "bwgc image $BWGC_INITIAL"
}

write_cloud_config() { # -> CC SETTINGS files
	CC=$(mktemp); SETTINGS=$(mktemp); SECRET=$TAG-secrets
	emit_v4_cloud_config > "$CC"
	emit_settings > "$SETTINGS"
}

create_instance() { # create_instance <name> <extra metadata k=v,...>
	gc compute instances create "$1" --zone "$ZONE" --machine-type e2-micro \
		--image-family "$IMAGE_FAMILY" --image-project cos-cloud \
		--boot-disk-size 10GB --boot-disk-type pd-standard \
		--disk "name=$DISK_NAME,device-name=$DISK_NAME,mode=rw,boot=no" \
		--metadata-from-file "user-data=$CC,bwgc-settings=$SETTINGS${VS:+,vault-settings=$VS}" \
		--metadata "enable-oslogin=TRUE,block-project-ssh-keys=TRUE,cos-update-strategy=update_enabled,google-logging-enabled=false${2:+,$2}" \
		--service-account "$SA" --scopes https://www.googleapis.com/auth/cloud-platform \
		--tags "$TAGS" ${ADDRESS:+--address "$ADDRESS"} ${LABELS:+--labels "$LABELS"} \
		--shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring >/dev/null
	echo "created $1 on $IMAGE_FAMILY"
}

# A new install, or one replacing a tunnel, has no certificate until DNS points
# at it: Caddy answering on port 80 and Vaultwarden healthy is enough then.
READY_HTTPS='healthy bwgc && echo 200'
READY_HTTP='healthy vaultwarden && curl -s -o /dev/null -w "%{http_code}" --max-time 10 --resolve "$DOMAIN:80:127.0.0.1" "http://$DOMAIN/" | grep -q "^[23]" && echo 200'
wait_ready() { # wait_ready <instance> [http]
	ready=$READY_HTTPS; [ "${2:-${READY_MODE:-}}" != http ] || ready=$READY_HTTP
	printf 'waiting for %s' "$1"
	i=0
	while [ $i -lt "${BWGC_WAIT_TRIES:-60}" ]; do
		if out=$(printf '. /var/lib/bwgc/lib.sh\necho $(systemctl is-active vaultwarden bwgc) $(%s)\n' "$ready" \
			| vm "$1" 'sudo sh -s' 2>/dev/null | tr -d '\r'); then
			case "$out" in "active active 200") printf ' ready\n'; return 0 ;; esac
		fi
		printf '.'; sleep "${BWGC_WAIT_SLEEP:-10}"; i=$((i + 1))
	done
	printf ' not ready (%s)\n' "${out:-no answer}"
	return 1
}

# --- install -----------------------------------------------------------------
cmd_install() {
	need_zone
	[ -n "$DOMAIN" ] || die "pass --domain"
	[ -n "$EMAIL" ] || die "pass --email (an address for Let's Encrypt, or 'internal')"
	[ -n "$ALERT_TO" ] || [ "$EMAIL" = internal ] || ALERT_TO=$EMAIL
	valid domain "$DOMAIN" '*.*'
	case "$DOMAIN" in *[!A-Za-z0-9.-]*) die "domain is not valid: $DOMAIN" ;; esac
	[ -n "$NAME" ] || NAME=bwgc
	valid_name name "$NAME"; valid_name tag "$TAG"
	[ -n "$DISK_NAME" ] || DISK_NAME="$NAME-data"
	gc compute instances describe "$NAME" --zone "$ZONE" >/dev/null 2>&1 && die "instance $NAME already exists"
	gc compute disks describe "$DISK_NAME" --zone "$ZONE" >/dev/null 2>&1 && die "disk $DISK_NAME already exists"
	[ -n "$IMAGE_FAMILY" ] || IMAGE_FAMILY=$(newest_cos_family)
	[ -n "$IMAGE_FAMILY" ] || die "no cos-*-lts image found for $ZONE"
	resolve_images
	cat <<EOF

Installing bitwarden_gcloud v4 in $PROJECT ($ZONE):
  instance   $NAME (e2-micro, $IMAGE_FAMILY), data disk $DISK_NAME ($DISK_SIZE)
  vault      https://$DOMAIN
  backups    ${BUCKET:-$( [ "$NO_BUCKET" -eq 1 ] && echo "local only" || echo "gs://bwgc-backups-$PROJECT")}
  ssh        OS Login through IAP only
EOF
	confirm "Continue?"
	say "Service account, bucket, secret, firewall"
	ensure_sa; ensure_bucket; ensure_secret; ensure_firewall
	ensure_address "$NAME-ip"
	say "Data disk and instance"
	gc compute disks create "$DISK_NAME" --zone "$ZONE" --size "$DISK_SIZE" --type pd-standard \
		${LABELS:+--labels "$LABELS"} >/dev/null
	TAGS=$TAG
	new_settings
	write_cloud_config
	create_instance "$NAME" ""
	rm -f "$CC" "$SETTINGS" "$VS"
	ip=$(gc compute instances describe "$NAME" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')
	wait_ready "$NAME" http || die "the vault did not come up; see: $0 status --instance $NAME --zone $ZONE"
	ensure_uptime "$NAME" || echo "WARNING: the outage alert could not be set up" >&2
	cat <<EOF

Installed. Point an A record for $DOMAIN at $ip.
Set up mail, which the vault and its alerts need, with:
    $0 mail --instance $NAME --zone $ZONE
Every other setting, with a hint for each, is in the Cloud console: Compute
Engine, VM instances, $NAME, Edit, Metadata, vault-settings. After you create
your account, set SIGNUPS_ALLOWED=false there.
EOF
	if [ -t 0 ] && [ "$ASSUME_YES" -eq 0 ]; then
		go=; ask go "Set up mail now? (y/n)" y
		case "$go" in [Yy]*) INSTANCE=$NAME; cmd_mail ;; esac
	fi
}

# --- replacing an instance -------------------------------------------------------
# Stops OLD, moves its data disk and address to NEW, and leaves OLD stopped for a
# rollback. Once OLD is touched, any failure (a gcloud error, a NEW that never
# turns healthy, an interrupt) runs recover from the EXIT trap: OLD gets its disk
# and address back and is started, and the script still exits non-zero.
# Installs from before cloud-init have no compose.sh; their containers restart on their own.
V3_UP='if [ -f /var/lib/bwgc/compose.sh ]; then sudo sh /var/lib/bwgc/compose.sh pull -q; sudo sh /var/lib/bwgc/compose.sh up -d; else sudo docker start $(sudo docker ps -aq); fi'
RECOVER='' OLD='' NEW='' OLD_V3=0 OLD_NATIP='' OLD_ACNAME='' OLD_STOPPED=0 DISK_MOVED=0 AC_MOVED=0 NEW_MADE=0

unique_csv() { # unique_csv <list>... -> one comma-separated list, no repeats
	printf '%s\n' "$@" | tr ',;' '\n\n' | tr -d ' ' | awk 'NF && !seen[$0]++' | paste -s -d , -
}

old_answers() {
	if [ "$OLD_V3" -eq 1 ]; then
		vm_old "$OLD" 'sudo docker exec bitwarden curl -sf -o /dev/null http://localhost:80/alive' >/dev/null 2>&1
	else
		vm "$OLD" 'sudo sh -c ". /var/lib/bwgc/lib.sh; healthy vaultwarden && healthy bwgc"' >/dev/null 2>&1
	fi
}

drop_copy() { # the copy a boot-disk upgrade made; the old instance keeps the original
	if gc compute disks delete "$NEW_DISK" --zone "$ZONE" >/dev/null 2>&1; then
		echo "bwgc.sh: deleted $NEW_DISK, the copy of the vault; $OLD still has its own." >&2
	else
		echo "bwgc.sh: could not delete $NEW_DISK, the copy of the vault; delete it before trying again." >&2
	fi
}
recover() {
	set +e
	echo >&2
	case "$RECOVER" in
	v3-stack)
		echo "bwgc.sh: FAILED. Starting the old containers on $OLD again." >&2
		if [ -n "$NEW_DISK" ]; then
			vm_old "$OLD" "sudo umount $MOUNT" >/dev/null 2>&1
			gc compute instances detach-disk "$OLD" --disk "$NEW_DISK" --zone "$ZONE" >/dev/null 2>&1
			drop_copy
		fi
		vm_old "$OLD" "$V3_UP" >/dev/null 2>&1 ;;
	replace)
		echo "bwgc.sh: FAILED after $OLD was stopped. Putting $OLD back." >&2
		if [ "$NEW_MADE" -eq 1 ]; then
			gc compute instances stop "$NEW" --zone "$ZONE" >/dev/null 2>&1
			gc compute instances detach-disk "$NEW" --disk "$DISK_NAME" --zone "$ZONE" >/dev/null 2>&1
			if [ "$AC_MOVED" -eq 1 ]; then
				ac=$(gc compute instances describe "$NEW" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null)
				[ -z "$ac" ] || gc compute instances delete-access-config "$NEW" --zone "$ZONE" --access-config-name "$ac" >/dev/null 2>&1
			fi
		fi
		if [ -n "$NEW_DISK" ]; then
			[ "$DISK_MOVED" -eq 1 ] || gc compute instances detach-disk "$OLD" --disk "$NEW_DISK" --zone "$ZONE" >/dev/null 2>&1
			drop_copy
		else
			[ "$DISK_MOVED" -eq 0 ] || gc compute instances attach-disk "$OLD" --disk "$DISK_NAME" --device-name "$DISK_NAME" --zone "$ZONE" >/dev/null 2>&1
		fi
		[ "$AC_MOVED" -eq 0 ] || gc compute instances add-access-config "$OLD" --zone "$ZONE" --address "$OLD_NATIP" >/dev/null 2>&1
		[ "$OLD_STOPPED" -eq 0 ] || gc compute instances start "$OLD" --zone "$ZONE" >/dev/null 2>&1 ;;
	esac
	printf 'waiting for %s' "$OLD" >&2
	i=0
	until old_answers; do
		i=$((i + 1))
		if [ "$i" -ge "${BWGC_WAIT_TRIES:-60}" ]; then
			printf ' no answer\n' >&2
			echo "bwgc.sh: $OLD did not come back on its own. Nothing on the data disk was deleted. By hand:" >&2
			[ "$NEW_MADE" -eq 0 ] || echo "    gcloud compute instances stop $NEW --zone $ZONE; gcloud compute instances detach-disk $NEW --disk $DISK_NAME --zone $ZONE" >&2
			[ "$RECOVER" != replace ] || echo "    gcloud compute instances attach-disk $OLD --disk $DISK_NAME --device-name $DISK_NAME --zone $ZONE; gcloud compute instances start $OLD --zone $ZONE" >&2
			return 1
		fi
		printf '.' >&2; sleep "${BWGC_WAIT_SLEEP:-10}"
	done
	printf ' up\n' >&2
	if [ "$OLD_V3" -eq 1 ] && [ "$RECOVER" = replace ]; then
		vm_old "$OLD" "$V3_UP" >/dev/null 2>&1
	fi
	echo "bwgc.sh: $OLD serves the vault again." >&2
	if [ "$NEW_MADE" -eq 1 ] && gc compute instances describe "$NEW" --zone "$ZONE" >/dev/null 2>&1; then
		echo "bwgc.sh: $NEW is stopped and has no data disk; look at it, then delete it." >&2
	fi
}
on_exit() {
	st=$1
	trap - EXIT
	if [ "$st" -ne 0 ] && [ -n "$RECOVER" ]; then recover || true; fi
	exit "$st"
}
trap 'on_exit $?' EXIT
trap 'exit 130' INT TERM

describe_old() { # describe_old <instance>: its address and the address's access config
	OLD=$1
	OLD_NATIP=$(gc compute instances describe "$OLD" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')
	OLD_ACNAME=$(gc compute instances describe "$OLD" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].name)')
}

replace_instance() { # replace_instance <old> <new> <old-is-v3: 0|1> [extra metadata]
	describe_old "$1"; NEW=$2 OLD_V3=$3
	tier=$(gc compute instances describe "$OLD" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].networkTier)')
	oldtags=$(gc compute instances describe "$OLD" --zone "$ZONE" --format='value(tags.items.list())')
	TAGS=$(unique_csv "$TAG" "$oldtags")
	if [ -z "$LABELS" ]; then
		LABELS=$(gc compute instances describe "$OLD" --zone "$ZONE" --format='value(labels.list())')
		LABELS=$(unique_csv "$LABELS")
	fi
	ADDRESS=
	if [ -n "$OLD_NATIP" ]; then
		ADDRESS=$(gc compute addresses list --filter="address=$OLD_NATIP" --format='value(name)' --limit 1)
		if [ -z "$ADDRESS" ]; then
			ADDRESS="$OLD-ip"
			gc compute addresses create "$ADDRESS" --addresses "$OLD_NATIP" --region "$REGION" ${tier:+--network-tier "$tier"} >/dev/null
			echo "reserved $OLD_NATIP as $ADDRESS so the vault keeps its address"
		fi
	fi
	if gc compute instances describe "$NEW" --zone "$ZONE" >/dev/null 2>&1; then die "instance $NEW already exists"; fi

	say "Stopping $OLD and moving its disk and address"
	RECOVER=replace
	OLD_STOPPED=1; gc compute instances stop "$OLD" --zone "$ZONE" >/dev/null
	DISK_MOVED=1; gc compute instances detach-disk "$OLD" --disk "$DISK_NAME" --zone "$ZONE" >/dev/null
	if [ -n "$ADDRESS" ] && [ -n "$OLD_ACNAME" ]; then
		AC_MOVED=1; gc compute instances delete-access-config "$OLD" --zone "$ZONE" --access-config-name "$OLD_ACNAME" >/dev/null
	fi
	say "Creating $NEW"
	NEW_MADE=1; create_instance "$NEW" "${4:-}"
	wait_ready "$NEW" || die "$NEW did not become healthy"
	RECOVER=
}

# --- migrate -----------------------------------------------------------------
V3_CONVERT='
set -eu
M=/mnt/disks/bwgc
mnt() { docker inspect "$1" --format "{{range .Mounts}}{{if eq .Destination \"/data\"}}{{.Source}}{{end}}{{end}}" 2>/dev/null || true; }
docker inspect bitwarden >/dev/null 2>&1 || { echo "NO_VAULT"; exit 7; }
moved=0
if mountpoint -q $M && [ -f $M/bitwarden_gcloud/docker-compose.yml ]; then
	KIND=data-disk; D=$M/bitwarden_gcloud; data=$D/bitwarden
	if [ -e $M/data ]; then
		[ -L $D/bitwarden ] && [ "$(readlink $D/bitwarden)" = ../data ] || { echo "ALREADY_CONVERTED"; exit 4; }
		moved=1
	fi
else
	mountpoint -q $M && { echo "MOUNT_BUSY"; exit 3; }
	KIND=boot-disk; data=$(mnt bitwarden)
	[ -n "$data" ] && [ -f "$data/db.sqlite3" ] || { echo "NO_DATA"; exit 8; }
	D=$data
	while [ "$D" != / ] && [ ! -f "$D/docker-compose.yml" ]; do D=$(dirname "$D"); done
fi
tunnel=0
if docker ps --format "{{.Names}}" | grep -qx cloudflared || grep -qs "^COMPOSE_FILE=.*tunnel" $D/.env; then tunnel=1; fi
method=$(docker inspect backup --format "{{range .Config.Env}}{{println .}}{{end}}" 2>/dev/null | sed -n "s/^BACKUP=//p")
case "$method" in email|rclone) ;; *) method= ;; esac

if [ "$STAGE" = probe ]; then
	echo "KIND $KIND"
	echo "DATA $data"
	echo "SIZE_KB $(du -sk "$data/" | cut -f1)"
	echo "VW $(docker inspect bitwarden --format "{{.Config.Image}}")"
	[ $tunnel = 0 ] || echo "TUNNEL"
	[ -z "$method" ] || echo "BACKUP_METHOD $method"
	edits=$(git -c safe.directory="*" -C "$D" status --porcelain --untracked-files=no 2>/dev/null | sed "s/^...//" | grep -vx "\.env" | tr "\n" " " || true)
	[ -z "$edits" ] || echo "EDITS $edits"
	umask 077
	v3domain=
	keys=" ADMIN_TOKEN SIGNUPS_ALLOWED INVITATIONS_ALLOWED SHOW_PASSWORD_HINT SMTP_HOST SMTP_FROM SMTP_FROM_NAME SMTP_PORT SMTP_SECURITY SMTP_USERNAME SMTP_PASSWORD PUSH_ENABLED PUSH_INSTALLATION_ID PUSH_INSTALLATION_KEY PUSH_RELAY_URI PUSH_IDENTITY_URI YUBICO_CLIENT_ID YUBICO_SECRET_KEY YUBICO_SERVER ORG_CREATION_USERS TZ LOG_LEVEL DOMAIN "
	envf=$(mktemp)
	docker inspect bitwarden --format "{{range .Config.Env}}{{println .}}{{end}}" > $envf
	secrets=
	while IFS= read -r line; do
		case "$line" in *=*) ;; *) continue ;; esac
		k=${line%%=*}; v=${line#*=}
		case "$keys" in *" $k "*) ;; *) continue ;; esac
		[ -n "$v" ] || continue
		case "$k" in *TOKEN|*PASSWORD|*KEY|*SECRET) secrets="$secrets$line
" ;; DOMAIN) v3domain=${v#https://} ;; *) printf "SETTING %s\n" "$line" ;; esac
	done < $envf
	rm -f $envf
	echo "SECRETS $(printf "%s" "$secrets" | base64 | tr -d "\n")"
	alert=$(docker inspect backup --format "{{range .Config.Env}}{{println .}}{{end}}" 2>/dev/null | sed -n "s/^BACKUP_EMAIL_TO=//p")
	case "$alert" in *@*) case "$alert" in *"<"*) ;; *) printf "SETTING ALERT_EMAIL=%s\n" "$alert" ;; esac ;; esac
	proxy_env=$(docker inspect proxy --format "{{range .Config.Env}}{{println .}}{{end}}" 2>/dev/null || true)
	domain=$(printf "%s\n" "$proxy_env" | sed -n "s/^DOMAIN=//p")
	email=$(printf "%s\n" "$proxy_env" | sed -n "s/^EMAIL=//p")
	[ -n "$domain" ] || domain=${v3domain:-}
	[ -n "$email" ] || email=$(sed -n "s/^EMAIL=[\"'\'']*\([^\"'\'' ]*\).*/\1/p" $D/.env 2>/dev/null | tail -1)
	countries=$(docker inspect countryblock --format "{{range .Config.Env}}{{println .}}{{end}}" 2>/dev/null | sed -n "s/^COUNTRIES=//p")
	[ -z "$countries" ] || echo "COUNTRIES $countries"
	echo "DOMAIN $domain"
	echo "EMAIL $email"
	echo PROBED
	exit 0
fi

[ $tunnel = 0 ] || [ "$DROP_TUNNEL" = 1 ] || { echo "TUNNEL"; exit 5; }
[ -z "$method" ] || [ "$DROP_BACKUP_METHOD" = 1 ] || { echo "BACKUP_METHOD $method"; exit 6; }
umask 077
ts=$(date -u +%Y%m%dT%H%M%SZ)
keep="db.sqlite3 db.sqlite3-wal attachments sends config.json rsa_key.pem rsa_key.pub.pem rsa_key.der rsa_key.pub.der"
if [ $KIND = boot-disk ]; then
	dev=/dev/disk/by-id/google-$NEWDISK
	[ -b $dev ] || { echo "NO_NEW_DISK"; exit 9; }
	if blkid $dev >/dev/null 2>&1; then echo "NEW_DISK_NOT_BLANK"; exit 9; fi
	mkfs.ext4 -q -m 0 -E lazy_itable_init=0,lazy_journal_init=0,discard $dev
	mkdir -p $M
	mount $dev $M
	run=$(docker ps -q)
	[ -z "$run" ] || docker stop $run >/dev/null
	mkdir -p $M/data $M/backups
	cp -a "$data/." $M/data/
	rm -f $M/data/db_*.sqlite3
	pd=$(mnt proxy)
	mkdir -p $M/caddy/data $M/caddy/config $M/caddy/custom
	[ -z "$pd" ] || [ ! -d "$pd/caddy" ] || cp -a "$pd/." $M/caddy/data/
	set --
	for f in $keep; do [ -e $M/data/$f ] && set -- "$@" $f; done
	tar -czf $M/backups/v3-before-v4-$ts.tar.gz -C $M/data "$@"
else
	mkdir -p $M/backups
	docker exec bitwarden /vaultwarden backup >/dev/null
	snap=$(cd $D/bitwarden && ls -1 db_*.sqlite3 | tail -1)
	mv $D/bitwarden/$snap $M/backups/db.sqlite3
	set --
	for f in $keep; do [ $f = db.sqlite3 ] || [ $f = db.sqlite3-wal ] || [ ! -e $D/bitwarden/$f ] || set -- "$@" $f; done
	tar -czf $M/backups/v3-before-v4-$ts.tar.gz -C $M/backups db.sqlite3 -C $D/bitwarden "$@"
	rm -f $M/backups/db.sqlite3
	systemctl stop bwgc-supervise.timer bwgc.service 2>/dev/null || true
	sh /var/lib/bwgc/compose.sh down --remove-orphans >/dev/null 2>&1 || true
	docker rm -f $(docker ps -aq) >/dev/null 2>&1 || true
	if [ $moved = 0 ]; then
		mv $D/bitwarden $M/data
		ln -s ../data $D/bitwarden
	fi
	mkdir -p $M/caddy/data $M/caddy/config $M/caddy/custom
	[ -d $D/caddy/data ] && cp -a $D/caddy/data/. $M/caddy/data/
fi
echo "BACKUP $M/backups/v3-before-v4-$ts.tar.gz"
chown -R 1000:1000 $M/data $M/caddy $M/backups
chmod 700 $M/data
sync
echo CONVERTED
'

v3_run() { # v3_run <stage> -> the conversion's output, CR stripped
	printf 'STAGE=%s\nNEWDISK=%s\nDROP_TUNNEL=%s\nDROP_BACKUP_METHOD=%s\n%s' "$1" "$NEW_DISK" "$DROP_TUNNEL" "$DROP_BACKUP_METHOD" "$V3_CONVERT" \
		| vm_old "$INSTANCE" 'sudo sh -s' 2>&1 | tr -d '\r'
}
v3_fail() { # v3_fail <output>
	case "$1" in
	*NO_VAULT*) die "$INSTANCE runs no container named bitwarden; start the old vault first" ;;
	*NO_DATA*) die "could not find the bitwarden container's /data folder on $INSTANCE" ;;
	*MOUNT_BUSY*) die "$INSTANCE has something mounted at $MOUNT that is not a bitwarden_gcloud install" ;;
	*ALREADY_CONVERTED*) die "$MOUNT/data on $INSTANCE exists and is not what v3 runs on; look at the disk before retrying" ;;
	*) printf '%s\n' "$1" >&2; die "the conversion failed; check $INSTANCE before retrying" ;;
	esac
}
NEW_DISK=''
cmd_migrate() {
	need_zone
	[ -n "$INSTANCE" ] || die "pass --instance (the old instance)"
	new=${NAME:-$INSTANCE-v4}
	valid_name name "$new"; valid_name tag "$TAG"
	status=$(gc compute instances describe "$INSTANCE" --zone "$ZONE" --format='value(status)') || die "no instance $INSTANCE in $ZONE"
	[ "$status" = RUNNING ] || die "$INSTANCE is $status; start it first"
	say "Looking at $INSTANCE"
	probe=$(v3_run probe) || true
	case "$probe" in *PROBED*) ;; *) v3_fail "$probe" ;; esac
	pv() { printf '%s\n' "$probe" | sed -n "s/^$1 //p"; }
	DOMAIN=$(pv DOMAIN); [ -n "$EMAIL" ] || EMAIL=$(pv EMAIL); carried=$(pv COUNTRIES); kind=$(pv KIND); method=$(pv BACKUP_METHOD)
	tunnel=0; printf '%s\n' "$probe" | grep -qx TUNNEL && tunnel=1 && READY_MODE=http
	[ -n "$DOMAIN" ] || die "could not read the domain from $INSTANCE"
	[ -n "$EMAIL" ] || die "could not read the e-mail address for Let's Encrypt from $INSTANCE; pass --email"
	ip=$(gc compute instances describe "$INSTANCE" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')
	if [ "$kind" = boot-disk ]; then
		[ -n "$DISK_NAME" ] || DISK_NAME=$new-data
		gc compute disks describe "$DISK_NAME" --zone "$ZONE" >/dev/null 2>&1 && die "disk $DISK_NAME already exists; pass --disk-name"
		kb=$(pv SIZE_KB); gb=${DISK_SIZE%GB}
		[ "$((${kb:-0} * 2))" -lt "$((gb * 1048576))" ] || die "the vault is $((kb / 1024)) MB; pass a --disk-size over twice that"
		where="its boot disk; the vault is copied to a new data disk, $DISK_NAME ($DISK_SIZE)"
	else
		DISK_NAME=$(vm_old "$INSTANCE" 'src=$(findmnt -n -o SOURCE /mnt/disks/bwgc) || exit 0; for l in /dev/disk/by-id/google-*; do [ "$(readlink -f "$l")" = "$(readlink -f "$src")" ] && basename "$l" | sed "s/^google-//" && break; done; true' | tr -d '\r') \
			|| die "could not reach $INSTANCE over ssh"
		[ -n "$DISK_NAME" ] || die "could not name the disk mounted at $MOUNT on $INSTANCE"
		where="data disk $DISK_NAME, which moves to $new"
	fi
	[ -n "$IMAGE_FAMILY" ] || IMAGE_FAMILY=$(newest_cos_family)
	[ -n "$IMAGE_FAMILY" ] || die "no cos-*-lts image found for $ZONE"
	resolve_images
	cat <<EOF

Upgrading $INSTANCE to v4 as $new in $PROJECT ($ZONE).
  vault      https://$DOMAIN, $(($(pv SIZE_KB) / 1024)) MB on $where
  running    $(pv VW)
  carried    settings: $(pv SETTING | sed 's/=.*//' | paste -sd ' ' -)
             secrets, to Secret Manager: $(printf '%s' "$(pv SECRETS)" | base64 -d | sed 's/=.*//' | paste -sd ' ' -)
             country block: ${carried:-none}
  dropped    fail2ban, ddclient, watchtower (v4 updates itself)
  backup     taken first and downloaded to ./bwgc-backups
  old        $INSTANCE is stopped, not deleted: '$0 rollback' brings it back
EOF
	[ "$kind" = data-disk ] || echo "             as it is now; anything changed on v4 stays on $DISK_NAME"
	edits=$(pv EDITS)
	[ -z "$edits" ] || echo "  not carried, your own edits to: $edits"
	if [ -n "$method" ]; then
		echo "  backups    by $method end; v4 backs up to a Cloud Storage bucket"
		[ "$ASSUME_YES" -eq 0 ] || [ "$DROP_BACKUP_METHOD" -eq 1 ] || die "$INSTANCE sends backups by $method; pass --drop-backup-method to accept"
	fi
	if [ "$tunnel" -eq 1 ]; then
		cat <<EOF

$INSTANCE serves the vault through a Cloudflare tunnel, which v4 does not have.
The upgrade turns the tunnel off. Then:
  - the vault answers on this server's own address, $ip, on ports 80 and 443,
    open to the internet; Cloudflare Access rules no longer apply to it
  - it is unreachable until DNS changes: in Cloudflare, replace the tunnel's
    record for $DOMAIN with an A record to $ip, proxy off (DNS only)
  - Google no longer bills the traffic to Cloudflare, which it charges with no
    free allowance
EOF
		[ "$ASSUME_YES" -eq 0 ] || [ "$DROP_TUNNEL" -eq 1 ] || die "$INSTANCE uses a Cloudflare tunnel; pass --drop-tunnel to turn it off"
	fi
	confirm "Continue?"
	DROP_TUNNEL=1 DROP_BACKUP_METHOD=1
	say "Service account, bucket, secret, firewall"
	ensure_sa; ensure_bucket; ensure_secret; ensure_firewall

	OLD=$INSTANCE OLD_V3=1
	if [ "$kind" = boot-disk ]; then
		say "New data disk $DISK_NAME"
		gc compute disks create "$DISK_NAME" --zone "$ZONE" --size "$DISK_SIZE" --type pd-standard \
			${LABELS:+--labels "$LABELS"} >/dev/null
		RECOVER=v3-stack NEW_DISK=$DISK_NAME
		gc compute instances attach-disk "$INSTANCE" --disk "$DISK_NAME" --device-name "$DISK_NAME" --zone "$ZONE" >/dev/null
	fi
	say "Converting the data on $INSTANCE"
	RECOVER=v3-stack
	out=$(v3_run convert) || true
	case "$out" in *CONVERTED*) ;; *) v3_fail "$out" ;; esac
	printf '%s\n' "$out" | grep -E '^BACKUP '
	bk=$(printf '%s\n' "$out" | sed -n 's/^BACKUP //p')
	mkdir -p bwgc-backups
	gc compute scp --zone "$ZONE" "$INSTANCE:$bk" bwgc-backups/ >/dev/null 2>&1 \
		|| vm_old "$INSTANCE" "sudo cat $bk" > "bwgc-backups/$(basename "$bk")"
	echo "downloaded bwgc-backups/$(basename "$bk")"

	secret_edit set <<EOF
$(pv SECRETS | base64 -d)
EOF
	new_settings
	pv SETTING | merge_settings set "$VS"
	write_cloud_config
	replace_instance "$INSTANCE" "$new" 1 "bwgc-replaces=$INSTANCE${NEW_DISK:+,bwgc-v3-boot-disk=1}"
	rm -f "$CC" "$SETTINGS" "$VS"
	ensure_uptime "$new" || echo "WARNING: the outage alert could not be set up" >&2
	if [ -n "$carried" ]; then
		# A separate run, so set -e holds inside it.
		sh "$0" countries --instance "$new" --zone "$ZONE" ${PROJECT:+--project "$PROJECT"} ${ACCOUNT:+--account "$ACCOUNT"} \
			"$carried" || echo "WARNING: the country block did not carry over; retry with: $0 countries --instance $new --zone $ZONE $(printf '%s' "$carried" | tr ' ' ,)" >&2
	fi
	cat <<EOF

$new runs v4 on $DISK_NAME. $INSTANCE is stopped and keeps its boot disk.
Log in from a client now. To go back:
    $0 rollback --instance $new --to $INSTANCE --zone $ZONE
When you are satisfied, delete the old instance, whose boot disk counts
against the free 30 GB:
    gcloud compute instances delete $INSTANCE --zone $ZONE
EOF
	[ "$tunnel" -eq 0 ] || echo "Remember the DNS change: an A record for $DOMAIN to $ip, proxy off."
}

# --- rollback to the v3 instance -----------------------------------------------
cmd_rollback() {
	need_zone
	[ -n "$INSTANCE" ] && [ -n "$TO_INSTANCE" ] || die "pass --instance NEW --to OLD"
	load_settings "$INSTANCE"
	describe_old "$INSTANCE"; NEW=$TO_INSTANCE OLD_V3=0
	bootcopy=$(gc compute instances describe "$INSTANCE" --zone "$ZONE" --format='value(metadata.items.bwgc-v3-boot-disk)')
	if [ "$bootcopy" = 1 ]; then
		confirm "Stop $INSTANCE and start $TO_INSTANCE with the vault as it was before the upgrade? $DISK_NAME is kept."
	else
		confirm "Stop $INSTANCE and start $TO_INSTANCE on $DISK_NAME?"
	fi
	say "Moving $DISK_NAME back to $TO_INSTANCE"
	RECOVER=replace
	OLD_STOPPED=1; gc compute instances stop "$INSTANCE" --zone "$ZONE" >/dev/null
	DISK_MOVED=1; gc compute instances detach-disk "$INSTANCE" --disk "$DISK_NAME" --zone "$ZONE" >/dev/null
	NEW_MADE=1
	if [ -n "$OLD_NATIP" ]; then
		AC_MOVED=1; gc compute instances delete-access-config "$INSTANCE" --zone "$ZONE" --access-config-name "$OLD_ACNAME" >/dev/null
		gc compute instances add-access-config "$TO_INSTANCE" --zone "$ZONE" --address "$OLD_NATIP" >/dev/null
	fi
	[ "$bootcopy" = 1 ] || gc compute instances attach-disk "$TO_INSTANCE" --disk "$DISK_NAME" --device-name "$DISK_NAME" --zone "$ZONE" >/dev/null
	gc compute instances start "$TO_INSTANCE" --zone "$ZONE" >/dev/null
	printf 'waiting for %s' "$TO_INSTANCE"
	i=0
	until vm_old "$TO_INSTANCE" 'sudo docker exec bitwarden curl -sf -o /dev/null http://localhost:80/alive' >/dev/null 2>&1; do
		i=$((i + 1)); [ "$i" -lt "${BWGC_WAIT_TRIES:-60}" ] || { printf ' no answer\n'; die "$TO_INSTANCE did not serve the vault"; }
		printf '.'; sleep "${BWGC_WAIT_SLEEP:-10}"
	done
	printf ' up\n'
	RECOVER=
	# The v3 instance's cached Vaultwarden may be older than the database v4 ran.
	vm_old "$TO_INSTANCE" "$V3_UP" >/dev/null 2>&1 \
		|| echo "WARNING: could not pull the v3 images on $TO_INSTANCE" >&2
	# v3 runs its own country block; v4's rules go.
	for r in $(gc compute firewall-rules list --filter="name~^$TAG-block-" --format='value(name)' 2>/dev/null); do
		gc compute firewall-rules delete "$r" >/dev/null && echo "deleted firewall rule $r" \
			|| echo "WARNING: could not delete firewall rule $r" >&2
	done
	cb_job_remove "$(gc compute instances describe "$INSTANCE" --zone "$ZONE" --format='value(serviceAccounts[0].email)' 2>/dev/null || true)" "$INSTANCE"
	echo "$TO_INSTANCE serves the vault again on v3. $INSTANCE is stopped."
}

# --- restore -----------------------------------------------------------------
RESTORE='
set -eu
M=/mnt/disks/bwgc; f=/tmp/bwgc-restore; ts=$(date -u +%Y%m%dT%H%M%SZ)
. /var/lib/bwgc/lib.sh
systemctl stop vaultwarden.service
mv $M/data $M/data.before-restore-$ts
trap "rm -rf $M/data $f $f.tar.gz /dev/shm/bwgc-age-key; mv $M/data.before-restore-$ts $M/data; systemctl start vaultwarden.service; echo RESTORE_FAILED: the previous data is back >&2" EXIT
mkdir -p $M/data
case "$NAME" in
*.age)
	[ -s /dev/shm/bwgc-age-key ] || { echo "encrypted backup and no --age-identity" >&2; exit 1; }
	chown 1000 /dev/shm/bwgc-age-key $f
	docker run --rm --network none --user 1000:1000 --read-only --cap-drop ALL -v /dev/shm/bwgc-age-key:/key:ro \
		-v $f:/in:ro --entrypoint age "$(digest_of bwgc)" -d -i /key /in > $f.tar.gz
	rm -f /dev/shm/bwgc-age-key; mv $f.tar.gz $f ;;
esac
tar -xzf $f -C $M/data
rm -f $f $M/data/db.sqlite3-shm
chown -R 1000:1000 $M/data; chmod 700 $M/data
systemctl start vaultwarden.service
wait_healthy vaultwarden 150 || { echo "vaultwarden is not healthy after the restore" >&2; systemctl stop vaultwarden.service; exit 1; }
trap - EXIT
echo RESTORED
echo "previous data kept in $M/data.before-restore-$ts"
'
cmd_restore() {
	need_zone
	[ -n "$INSTANCE" ] && [ -n "$FROM" ] || die "pass --instance and --from gs://BUCKET/OBJECT or a local file"
	tmp=$(mktemp -d)
	case "$FROM" in
	gs://*) gc storage cp "$FROM" "$tmp/" >/dev/null || die "could not download $FROM"; file="$tmp/${FROM##*/}" ;;
	*) [ -f "$FROM" ] || die "no file $FROM"; file=$FROM ;;
	esac
	confirm "Replace the vault on $INSTANCE with $(basename "$file")? Its current data is kept beside it."
	vm "$INSTANCE" 'umask 077; cat > /tmp/bwgc-restore' < "$file"
	if [ -n "$AGE_IDENTITY" ]; then
		vm "$INSTANCE" 'umask 077; sudo sh -c "cat > /dev/shm/bwgc-age-key"' < "$AGE_IDENTITY"
	fi
	printf 'NAME=%s\n%s' "$(sq "$(basename "$file")")" "$RESTORE" | vm "$INSTANCE" 'sudo sh -s'
	rm -rf "$tmp"
}

# --- upgrade-os ---------------------------------------------------------------
cmd_upgrade_os() {
	need_zone
	[ -n "$INSTANCE" ] || die "pass --instance"
	load_settings "$INSTANCE"
	SA=$(gc compute instances describe "$INSTANCE" --zone "$ZONE" --format='value(serviceAccounts[0].email)')
	[ -n "$IMAGE_FAMILY" ] || IMAGE_FAMILY=$(newest_cos_family)
	[ -n "$IMAGE_FAMILY" ] || die "no cos-*-lts image found for $ZONE"
	if [ -z "$BWGC_INITIAL" ]; then
		BWGC_INITIAL=$(vm "$INSTANCE" "sudo cat $MOUNT/state/bwgc.digest" 2>/dev/null | tr -d '\r' || true)
		case "$BWGC_INITIAL" in *@sha256:*) ;; *) BWGC_INITIAL= ;; esac
	fi
	resolve_images
	new=${NAME:-$INSTANCE-$(printf '%s' "$IMAGE_FAMILY" | sed 's/^cos-\([0-9]*\)-lts$/\1/')}
	[ "$new" != "$INSTANCE" ] || die "$INSTANCE already runs $IMAGE_FAMILY; pass --name for the replacement"
	confirm "Replace $INSTANCE with $new on $IMAGE_FAMILY, with this script's host configuration?"
	# The names of the country block's rules, for the new instance's weekly check.
	rules=$(gc compute instances describe "$INSTANCE" --zone "$ZONE" --format='value(metadata.items.bwgc-country-rules)' | sed 's/ *$//')
	read_vault_settings "$INSTANCE"
	[ -s "$VS" ] || { rm -f "$VS"; new_settings; }
	write_cloud_config
	replace_instance "$INSTANCE" "$new" 0 ${rules:+"bwgc-country-rules=$rules"}
	rm -f "$CC" "$SETTINGS" "$VS"
	if [ "$DELETE_OLD" -eq 1 ]; then
		gc compute instances delete "$INSTANCE" --zone "$ZONE" >/dev/null
		echo "deleted $INSTANCE"
	else
		echo "$INSTANCE is stopped. Delete it when $new looks right: gcloud compute instances delete $INSTANCE --zone $ZONE"
	fi
}

# --- status and env ---------------------------------------------------------------
cmd_status() {
	need_zone
	[ -n "$INSTANCE" ] || die "pass --instance"
	if [ -n "$ALERT_TO" ]; then
		load_settings "$INSTANCE"
		ensure_uptime "$INSTANCE" || echo "WARNING: the outage alert could not be set up" >&2
	fi
	vm "$INSTANCE" 'sudo sh -c ". /var/lib/bwgc/lib.sh
echo \"units:   \$(systemctl is-active vaultwarden bwgc bwgc-firewall | tr \"\\n\" \" \")\"
echo \"images:  \$(digest_of vaultwarden)\"; echo \"         \$(digest_of bwgc)\"
for s in last-update-ok last-backup-ok last-upload-ok; do
  [ -s \$STATE/\$s ] && echo \"\$s: \$(date -u -d @\$(cat \$STATE/\$s) +%Y-%m-%dT%H:%MZ)\" || echo \"\$s: never\"
done
[ -s \$STATE/last-check ] && cat \$STATE/last-check
echo \"cos:     \$(sed -n s/^BUILD_ID=//p /etc/os-release)\""'
}

ENV_WAIT='
. /var/lib/bwgc/lib.sh
if [ -z "$WANT" ]; then f=$(mktemp); read_settings "$f" && WANT=$(cksum < "$f"); rm -f "$f"; fi
[ -z "$RESTART" ] || { rm -f "$STATE/settings.rejected"; (lock; systemctl restart vaultwarden.service); }
i=0
while [ $i -lt 40 ]; do
	if [ "$(cat "$USE.seen" 2>/dev/null)" = "$WANT" ]; then
		if [ -s "$STATE/settings.problem" ]; then echo "NOT APPLIED; the vault keeps its last good settings:"; cat "$STATE/settings.problem"; exit 1; fi
		if [ "$(cksum < "$USE")" = "$WANT" ] && healthy vaultwarden; then echo "the vault runs with these settings"; exit 0; fi
	fi
	sleep 5; i=$((i + 1))
done
echo "the vault has not applied the settings after 200 seconds; see: journalctl -u vaultwarden -u bwgc-settings-watch"
exit 1
'
# Keys whose values are secrets live in Secret Manager, the rest in vault-settings.
# Vaultwarden's secret settings all end in one of these words (SHOW_PASSWORD_HINT does not).
is_secret() { case "${1%%=*}" in *TOKEN|*PASSWORD|*KEY|*SECRET|DATABASE_URL) return 0 ;; esac; return 1; }
secret_edit() { # secret_edit set|unset < KEY=value lines: one new version, the older ones destroyed
	cur=$(gc secrets versions access latest --secret "$SECRET")
	while IFS= read -r kv; do
		[ -n "$kv" ] || continue
		k=${kv%%=*}
		case "$k" in ""|*[!A-Z0-9_]*) die "not a variable name: $k" ;; esac
		cur=$(printf '%s\n' "$cur" | grep -v "^$k=" || true)
		[ "$1" = unset ] || cur=$(printf '%s\n%s' "$cur" "$kv")
	done
	printf '%s\n' "$cur" | gc secrets versions add "$SECRET" --data-file - >/dev/null
	for v in $(gc secrets versions list "$SECRET" --filter state=ENABLED --sort-by ~createTime \
		--format 'value(name.basename())' | tail -n +2); do
		gc secrets versions destroy "$v" --secret "$SECRET" >/dev/null
	done
}
cmd_env() {
	need_zone
	[ -n "$INSTANCE" ] || die "pass --instance"
	op=${1:-show}; [ $# -gt 0 ] && shift
	case "$op" in show|set|unset) ;; *) die "env takes show, set or unset" ;; esac
	load_settings "$INSTANCE"; SECRET=$TAG-secrets
	read_vault_settings "$INSTANCE"
	if [ "$op" = show ]; then
		grep -v '^[[:space:]]*\(#\|$\)' "$VS" || true
		rm -f "$VS"
		gc secrets versions access latest --secret "$SECRET" | sed -n 's/^\([A-Z0-9_]*\)=.*/\1=(set, in Secret Manager)/p'
		return 0
	fi
	plain=; secret=
	for a in "$@"; do
		if is_secret "$a"; then secret="$secret$a
"; else plain="$plain$a
"; fi
	done
	if [ -n "$secret" ]; then
		printf '%s' "$secret" | secret_edit "$op"
		echo "updated $SECRET in Secret Manager"
	fi
	if [ -n "$plain" ]; then
		[ -s "$VS" ] || { rm -f "$VS"; new_settings; }
		printf '%s' "$plain" | merge_settings "$op" "$VS"
		gc compute instances add-metadata "$INSTANCE" --zone "$ZONE" --metadata-from-file "vault-settings=$VS" >/dev/null
		echo "updated vault-settings on $INSTANCE"
	fi
	# Unchanged settings: the vault compares with what it reads itself.
	want=; [ -z "$plain" ] || want=$(cksum < "$VS"); rm -f "$VS"
	printf 'WANT=%s\nRESTART=%s\n%s' "$(sq "$want")" "$(sq "$secret")" "$ENV_WAIT" | vm "$INSTANCE" 'sudo sh -s'
}

cmd_countries() {
	need_zone
	[ -n "$INSTANCE" ] || die "pass --instance"
	if [ $# -eq 0 ]; then
		load_settings "$INSTANCE"
		gc compute firewall-rules list --filter="name~^$TAG-block-" --format='value(name)' \
			| sed -n "s/^$TAG-block-\([a-z][a-z]\)-[0-9]*\$/\1/p" | sort -u | paste -sd, - | grep . || echo none
		return 0
	fi
	country_firewall "$INSTANCE" "$*"
}

ask() { # ask <var> <question> [default]: reads from the terminal
	printf '%s%s: ' "$2" "${3:+ [$3]}"
	IFS= read -r ans || die "no answer"
	eval "$1=\${ans:-\${3:-}}"
}
cmd_mail() {
	need_zone
	[ -n "$INSTANCE" ] || die "pass --instance"
	[ -t 0 ] || die "mail asks questions: run it in a terminal"
	load_settings "$INSTANCE"
	[ -n "$ALERT_TO" ] || [ "$EMAIL" = internal ] || ALERT_TO=$EMAIL
	cat <<EOF

The vault sends mail to confirm accounts, for emergency access and for hints,
and the weekly check mails you when something needs attention. Use your mail
provider's SMTP settings; many need an app password rather than your own.

EOF
	edit=1 m_host='' m_port='' m_sec='' m_user='' m_from='' m_to='' got='' again=''
	while :; do
		if [ "$edit" -eq 1 ]; then
			ask m_host "SMTP server, for example smtp.gmail.com"
			[ -n "$m_host" ] || die "no SMTP server given"
			ask m_port "Port (587, or 465 for TLS from the start)" 587
			case "$m_port" in 465) d=force_tls ;; *) d=starttls ;; esac
			ask m_sec "Security: starttls, force_tls or off" "$d"
			case "$m_sec" in starttls|force_tls|off) ;; *) echo "not one of starttls, force_tls, off"; continue ;; esac
			ask m_user "User name (blank for none)"
			if [ "$m_sec" = off ] && [ -n "$m_user" ]; then
				echo "Security 'off' would send the login in clear; use starttls or force_tls."; continue
			fi
			m_pass=
			if [ -n "$m_user" ]; then
				printf 'Password (not shown): '
				trap 'stty echo; exit 130' INT
				stty -echo; IFS= read -r m_pass || true; stty echo; echo
				trap - INT
			fi
			case "$m_user" in *@*) d=$m_user ;; *) d= ;; esac
			ask m_from "Send from address" "$d"
			ask m_to "Send the vault's alerts to" "${ALERT_TO:-$d}"
			set -- SMTP_HOST="$m_host" SMTP_PORT="$m_port" SMTP_SECURITY="$m_sec" SMTP_FROM="$m_from" ALERT_EMAIL="$m_to"
			[ -z "$m_user" ] || set -- "$@" SMTP_USERNAME="$m_user" SMTP_PASSWORD="$m_pass"
			[ -n "$m_user" ] || cmd_env unset SMTP_USERNAME SMTP_PASSWORD >/dev/null || true
			if ! cmd_env set "$@"; then echo "Change the settings and try again."; continue; fi
			edit=0
		fi
		code=$(od -An -N4 -tu4 /dev/urandom | awk '{ printf "%06d", $1 % 1000000 }')
		if vm "$INSTANCE" "sudo sh -c '. /var/lib/bwgc/lib.sh; mail_test $code'"; then
			echo "Sent a code to $m_to. It can take a minute; look in spam too."
			ask got "Code from the mail (blank to send another, e to change the settings)"
			case "$got" in
			"$code") echo "Mail works."; return 0 ;;
			e) edit=1 ;;
			"") ;;
			*) echo "That is not the code in the newest mail." ;;
			esac
		else
			echo "The vault could not send the mail; the lines above say why."
			ask again "Change the settings (e), try again (Enter) or stop (q)"
			case "$again" in q) die "mail is not set up" ;; e) edit=1 ;; esac
		fi
	done
}

cmd_print() {
	[ -n "$DOMAIN" ] || DOMAIN=vault.example.com
	[ -n "$EMAIL" ] || EMAIL=you@example.com
	[ -n "$DISK_NAME" ] || DISK_NAME="${NAME:-bwgc}-data"
	[ -n "$BWGC_INITIAL" ] || BWGC_INITIAL="${BWGC_IMAGE%:*}@sha256:0000000000000000000000000000000000000000000000000000000000000000"
	SECRET=$TAG-secrets
	emit_v4_cloud_config
}

case "$CMD" in
install) cmd_install ;;
migrate) cmd_migrate ;;
rollback) cmd_rollback ;;
restore) cmd_restore ;;
upgrade-os) cmd_upgrade_os ;;
status) cmd_status ;;
env) cmd_env "$@" ;;
countries) cmd_countries "$@" ;;
mail) cmd_mail ;;
print-cloud-config) cmd_print ;;
*) usage 2 ;;
esac
