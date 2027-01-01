#!/bin/sh
# End-to-end test of v4 on real Google Cloud, run from a Mac (or any machine
# with gcloud and gh), or from GitHub Actions (CI.md). Uses only sh, curl and ssh.
#
#   v4/tests/gce/v4-gce-test.sh --project bwgc-e2e --zone us-east1-b --account YOU@example.com
#
# Options:
#   --images FILE     test image list (BWGCTEST_*=...) instead of fetching it
#                     from the newest successful v4 workflow run with gh
#   --instance-sa EMAIL    the test instances run as this existing account
#                     instead of one the run creates and deletes (CI.md)
#   --countries-sa EMAIL   the same for the country list refresh job
#   --only fresh|migrate   run one of the two scenarios
#   --keep            leave everything up; clean later with --cleanup-only
#   --acme NAME --acme-email ADDR
#                     fresh install serves NAME with a Let's Encrypt staging
#                     certificate. With CF_DNS_TOKEN and CF_ZONE_ID set, the
#                     script creates the A record and always deletes it;
#                     otherwise point one at the address it prints (TTL 60).
#                     It waits 20 minutes for the record, then the certificate.
#   --old KIND        the migrate scenario starts from an earlier install
#                     instead of master on a data disk; KIND is one of the
#                     names in OLD_KINDS below, newest first
#   --week VMIMAGE    with --old v3.3.0 and --acme: v3 gets a production
#                     certificate, and after the rollback v3 is upgraded again
#                     onto an older Vaultwarden and VMIMAGE (NAME@sha256:...,
#                     following NAME:24h, re-pushed daily); v3 is deleted and
#                     the rest kept
#   --terraform       the fresh install, and its country changes, through
#                     v4/terraform instead of bwgc.sh (needs terraform,
#                     --instance-sa and --countries-sa; no --acme); ends with
#                     a drift check and terraform destroy
#   --cleanup-only ID delete what the run with that id created
#
# Every resource is named bwgctest-v4-<id>... and labelled bwgctest=<id>, and
# is deleted when the script exits, whatever happened. After a failure the
# instances' logs are saved to ./v4-gce-logs-<id> first.
#
# APIs the project needs enabled: compute.googleapis.com iap.googleapis.com
#   oslogin.googleapis.com storage.googleapis.com iam.googleapis.com
# The run creates one service account, bwgctest-v4-<id>, with no project
# roles (object creator on its own test bucket only), and deletes it.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../../.." && pwd)
V4=$ROOT/v4
REPO=dadatuputi/bitwarden_gcloud
BRANCH=v4
VW_OLD=ghcr.io/dani-garcia/vaultwarden@sha256:bbe684a02d6b0db54256ff88eac9754f4519284a7b26314afc241fd7d0918191
PROJECT='' ZONE='' ACCOUNT='' INSTANCE_SA='' CB_SA='' IMAGES='' ONLY='' KEEP=0 CLEAN_ID='' ACME='' ACME_EMAIL='' OLD='' WEEK='' TF=0

while [ $# -gt 0 ]; do
	case "$1" in
	--project) PROJECT=$2; shift 2 ;;
	--zone) ZONE=$2; shift 2 ;;
	--account) ACCOUNT=$2; shift 2 ;;
	--images) IMAGES=$2; shift 2 ;;
	--instance-sa) INSTANCE_SA=$2; shift 2 ;;
	--countries-sa) CB_SA=$2; shift 2 ;;
	--only) ONLY=$2; shift 2 ;;
	--keep) KEEP=1; shift ;;
	--acme) ACME=$2; shift 2 ;;
	--acme-email) ACME_EMAIL=$2; shift 2 ;;
	--old) OLD=$2; shift 2 ;;
	--week) WEEK=$2; shift 2 ;;
	--terraform) TF=1; shift ;;
	--cleanup-only) CLEAN_ID=$2; shift 2 ;;
	-h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done
[ -n "$PROJECT" ] && [ -n "$ZONE" ] && [ -n "$ACCOUNT" ] || { echo "--project, --zone and --account are required" >&2; exit 2; }
[ "$PROJECT" = bwgc-e2e ] || { echo "this test runs only in the bwgc-e2e project" >&2; exit 2; }
case "$ZONE" in us-central1-*) echo "pick a zone outside us-central1; the production vault lives there" >&2; exit 2 ;; esac
[ -z "$ACME" ] || [ -n "$ACME_EMAIL" ] || { echo "--acme needs --acme-email" >&2; exit 2; }
case "$ONLY" in ""|fresh|migrate) ;; *) echo "--only takes fresh or migrate" >&2; exit 2 ;; esac
case "$WEEK" in ""|ttl.sh/bwgc-v4-vm-*@sha256:*) ;; *) echo "--week takes ttl.sh/bwgc-v4-vm-NAME@sha256:DIGEST" >&2; exit 2 ;; esac
[ -z "$WEEK" ] || { [ "$OLD" = v3.3.0 ] && [ -n "$ACME" ]; } || { echo "--week needs --old v3.3.0 and --acme" >&2; exit 2; }
if [ "$TF" -eq 1 ]; then
	[ -n "$INSTANCE_SA" ] && [ -n "$CB_SA" ] && [ -z "$ACME" ] && [ -z "$OLD" ] && [ "$ONLY" != migrate ] \
		|| { echo "--terraform needs --instance-sa and --countries-sa, and runs the fresh scenario without --acme" >&2; exit 2; }
	command -v terraform >/dev/null || { echo "--terraform needs terraform" >&2; exit 2; }
	ONLY=fresh
fi
REGION=${ZONE%-*}
# kind: ref, the Vaultwarden image it starts on (- keeps the file's), data
# disk (1: utilities/migrate-to-data-disk.sh first), tunnel overlay
OLD_KINDS='
v3.3.0          v3.3.0   -                                   1 0
v3.3.0-tunnel   v3.3.0   -                                   1 1
v3.3.0-oldvw    v3.3.0   vaultwarden/server:1.30.1-alpine    1 0
2026-01         26afb58  vaultwarden/server:1.35.1-alpine    0 0
2023-11         3126460  vaultwarden/server:1.30.1-alpine    0 0
2023-04         df14647  vaultwarden/server:1.28.1-alpine    0 0
2021-04         a0b1c16  vaultwarden/server:1.21.0-alpine    0 0
2020-06         9095f00  bitwardenrs/server:1.15.1-alpine    0 0
'
V3_REF='' V3_VW='-' V3_DISK=1 V3_TUNNEL=0
if [ -n "$OLD" ]; then
	# shellcheck disable=SC2046
	set -- $(printf '%s\n' "$OLD_KINDS" | awk -v k="$OLD" '$1 == k')
	[ $# -eq 5 ] || { echo "--old takes one of: $(printf '%s\n' "$OLD_KINDS" | awk 'NF {printf "%s ", $1}')" >&2; exit 2; }
	V3_REF=$2 V3_VW=$3 V3_DISK=$4 V3_TUNNEL=$5
fi

# Every gcloud this script or its children run goes to this project and account.
export CLOUDSDK_CORE_PROJECT="$PROJECT" CLOUDSDK_CORE_ACCOUNT="$ACCOUNT" CLOUDSDK_COMPUTE_ZONE="$ZONE" \
	CLOUDSDK_COMPUTE_REGION="$REGION" CLOUDSDK_CORE_DISABLE_PROMPTS=1
g() { gcloud --project "$PROJECT" --account "$ACCOUNT" --quiet "$@"; }

# --- reporting -------------------------------------------------------------------
RUN=0 FAILED=0
pass() { RUN=$((RUN + 1)); printf '  ok   %s\n' "$1"; }
fail() { RUN=$((RUN + 1)); FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$1"; [ -z "${2:-}" ] || printf '       %s\n' "$2"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3" "expected '$2', got '$1'"; fi; }
expect_in() { case "$1" in *"$2"*) pass "$3" ;; *) fail "$3" "'$2' not in: $(printf '%s' "$1" | head -c 300)" ;; esac; }
must() { d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; exit 1; fi; }
try() { d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; return 1; fi; }
say() { printf '\n=== %s  (%s)\n' "$1" "$(date +%H:%M:%S)"; }

# --- names ---------------------------------------------------------------------
new_id() { printf '%s%s' "$(date -u +%m%d%H%M)" "$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"; }
ID=${CLEAN_ID:-$(new_id)}
case "$ID" in *[!a-z0-9]*|"") echo "bad id: $ID" >&2; exit 2 ;; esac
P=bwgctest-v4-$ID
SA_EMAIL=${INSTANCE_SA:-$P@$PROJECT.iam.gserviceaccount.com}
CB_EMAIL=${CB_SA:-$(printf '%s' "$P-countries" | cut -c1-30 | sed 's/-*$//')@$PROJECT.iam.gserviceaccount.com}
[ -z "$CB_SA" ] || export BWGC_CB_SA=$CB_SA
BUCKET=$P
WORK=$(mktemp -d)

mine() { case "$1" in "$P"|"$P"-*) return 0 ;; *) echo "refusing to touch $1: not this run's" >&2; return 1 ;; esac; }
del() { # del <what> <name> <gcloud args...>
	what=$1; name=$2; shift 2
	mine "$name" || return 0
	echo "deleting $what $name"
	g "$@" >/dev/null 2>&1 || echo "  could not delete $what $name" >&2
}
cf() { curl -sf -H "Authorization: Bearer $CF_DNS_TOKEN" -H "Content-Type: application/json" "$@"; }
CFAPI=https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID:-}/dns_records
dns_del() { # every A record named $ACME
	[ -n "$ACME" ] && [ -n "${CF_DNS_TOKEN:-}" ] && [ -n "${CF_ZONE_ID:-}" ] || return 0
	for r in $(cf "$CFAPI?type=A&name=$ACME" | sed 's/"id":"\([0-9a-f]*\)"/\n\1\n/g' | grep -x '[0-9a-f]\{32\}'); do
		if cf -X DELETE "$CFAPI/$r" >/dev/null; then echo "deleted DNS record $ACME"; else DNSLEFT="DNS record $ACME"; fi
	done
}
dns_set() { # dns_set <ip>
	dns_del
	cf -X POST "$CFAPI" -d "{\"type\":\"A\",\"name\":\"$ACME\",\"content\":\"$1\",\"ttl\":60,\"proxied\":false}" >/dev/null
}
cleanup() {
	say "Cleaning up $P"
	dns_del
	for i in $(g compute instances list --filter="name~^$P" --format='value(name)' 2>/dev/null); do
		del instance "$i" compute instances delete "$i" --zone "$ZONE"
	done
	for d in $(g compute disks list --filter="name~^$P" --format='value(name)' 2>/dev/null); do
		del disk "$d" compute disks delete "$d" --zone "$ZONE"
	done
	for a in $(g compute addresses list --filter="name~^$P" --format='value(name)' 2>/dev/null); do
		del address "$a" compute addresses delete "$a" --region "$REGION"
	done
	for f in $(g compute firewall-rules list --filter="name~^$P" --format='value(name)' 2>/dev/null); do
		del "firewall rule" "$f" compute firewall-rules delete "$f"
	done
	apis=$(g services list --enabled --format='value(config.name)' 2>/dev/null || true)
	for j in $(printf '%s\n' "$apis" | grep -qx cloudscheduler.googleapis.com && g scheduler jobs list --location "$REGION" --format='value(name.basename())' 2>/dev/null | grep "^$P" || true); do
		del schedule "$j" scheduler jobs delete "$j" --location "$REGION"
	done
	for j in $(printf '%s\n' "$apis" | grep -qx run.googleapis.com && g run jobs list --region "$REGION" --format='value(metadata.name)' 2>/dev/null | grep "^$P" || true); do
		del "Cloud Run job" "$j" run jobs delete "$j" --region "$REGION"
	done
	for m in "$SA_EMAIL:bwgcFirewallReader" "$CB_EMAIL:bwgcCountryBlock"; do
		g projects remove-iam-policy-binding "$PROJECT" --member "serviceAccount:${m%%:*}" \
			--role "projects/$PROJECT/roles/${m#*:}" --all >/dev/null 2>&1 || true
	done
	if [ -z "$CB_SA" ] && g iam service-accounts describe "$CB_EMAIL" >/dev/null 2>&1; then
		del "service account" "$CB_EMAIL" iam service-accounts delete "$CB_EMAIL"
	fi
	for x in $({ g secrets list --format='value(name.basename())' 2>/dev/null | grep "^$P" || true; }); do
		del secret "$x" secrets delete "$x"
	done
	# Named "bwgc INSTANCE (DOMAIN)" by bwgc.sh; the instance name says whose it is.
	g monitoring policies list --filter="displayName~$P" --format='value(name,displayName)' 2>/dev/null \
		| while read -r u _ who _; do mine "$who" && del "alert policy" "$who" monitoring policies delete "$u"; done
	g monitoring uptime list-configs --filter="displayName~$P" --format='value(name,displayName)' 2>/dev/null \
		| while read -r u _ who _; do mine "$who" && del "uptime check" "$who" monitoring uptime delete "$u"; done
	for u in $(g beta monitoring channels list --filter='displayName="bwgc alerts"' --format='value(name)' 2>/dev/null); do
		case " ${CH0:-} " in *" $u "*) ;; *) del "notification channel" "$u" beta monitoring channels delete "$u" ;; esac
	done
	if g storage buckets describe "gs://$BUCKET" >/dev/null 2>&1; then
		del bucket "$BUCKET" storage rm -r "gs://$BUCKET"
	fi
	if [ -z "$INSTANCE_SA" ] && g iam service-accounts describe "$SA_EMAIL" >/dev/null 2>&1; then
		del "service account" "$P" iam service-accounts delete "$SA_EMAIL"
	fi
	left=$(
		g compute instances list --filter="name~^$P" --format='value(name)' 2>/dev/null
		g compute disks list --filter="name~^$P" --format='value(name)' 2>/dev/null
		g compute addresses list --filter="name~^$P" --format='value(name)' 2>/dev/null
		g compute firewall-rules list --filter="name~^$P" --format='value(name)' 2>/dev/null
		{ g secrets list --format='value(name.basename())' 2>/dev/null | grep "^$P" || true; }
		{ g scheduler jobs list --location "$REGION" --format='value(name.basename())' 2>/dev/null | grep "^$P" || true; }
		{ g run jobs list --region "$REGION" --format='value(metadata.name)' 2>/dev/null | grep "^$P" || true; }
		g monitoring policies list --filter="displayName~$P" --format='value(name)' 2>/dev/null
		g monitoring uptime list-configs --filter="displayName~$P" --format='value(name)' 2>/dev/null
		echo "${DNSLEFT:-}"
	)
	left=$(printf '%s\n' "$left" | grep . || true)
	if [ -n "$left" ]; then echo "LEFT BEHIND: $left" >&2; FAILED=$((FAILED + 1)); else echo "nothing left behind"; fi
}
if [ -n "$CLEAN_ID" ]; then cleanup; [ "$FAILED" -eq 0 ]; exit; fi
CH0=$(g beta monitoring channels list --filter='displayName="bwgc alerts"' --format='value(name)' 2>/dev/null | tr '\n' ' ' || true)

JOURNAL='sudo journalctl -b --no-pager -n 400 -u vaultwarden -u bwgc -u bwgc-update -u bwgc-backup -u bwgc-check -u bwgc-firewall -u cloud-init -u cloud-final; sudo docker ps -a; sudo ls -la /mnt/disks/bwgc/state'
save_logs() { # instance logs into ./v4-gce-logs-<id>, before cleanup deletes them
	LOGS=$PWD/v4-gce-logs-$ID
	mkdir -p "$LOGS" || return 0
	for i in $(g compute instances list --filter="name~^$P" --format='value(name)' 2>/dev/null); do
		mine "$i" || continue
		echo "saving logs of $i"
		g compute instances get-serial-port-output "$i" --zone "$ZONE" > "$LOGS/$i-serial.log" 2>&1 || true
		case "$i" in
		"$P-v3") c='sudo journalctl -b --no-pager -n 400; sudo docker ps -a'; f= ;;
		*) c=$JOURNAL; f=--tunnel-through-iap ;;
		esac
		# shellcheck disable=SC2086
		on "$i" "$c" $f > "$LOGS/$i-journal.log" 2>&1 || cat "$WORK/err" >> "$LOGS/$i-journal.log" 2>/dev/null || true
	done
	echo "instance logs are in $LOGS"
}
finish() {
	st=$?
	if [ "$FAILED" -gt 0 ] || [ "$st" -ne 0 ]; then save_logs || true; fi
	if [ "$KEEP" -eq 1 ]; then echo "--keep: clean up with $0 --project $PROJECT --zone $ZONE --account $ACCOUNT --cleanup-only $ID"
	else cleanup; fi
	rm -rf "$WORK"
	printf '\n%s: %d checks, %d failed\n' "$P" "$RUN" "$FAILED"
	[ "$FAILED" -eq 0 ] || exit 1
	exit "$st"
}
trap finish EXIT
trap 'exit 130' INT TERM

# --- helpers ---------------------------------------------------------------------
B() { cmd=$1; shift; ( cd "$WORK" && "$V4/bwgc.sh" "$cmd" --project "$PROJECT" --zone "$ZONE" --account "$ACCOUNT" --yes "$@" ); }
on() { # on <instance> <command> [gcloud ssh flags]; stdin goes to the command
	i=$1; c=$2; shift 2
	if [ -t 0 ]; then : > "$WORK/in"; else cat > "$WORK/in"; fi
	for try in 1 2; do
		if g compute ssh "$i" --zone "$ZONE" "$@" --command "$c" -- -o LogLevel=ERROR -o ConnectTimeout=30 < "$WORK/in" > "$WORK/out" 2>"$WORK/err"; then s=0; else s=$?; fi
		[ "$s" -eq 255 ] && [ "$try" -eq 1 ] || break
		echo "  (ssh to $i failed, once more: $(tail -1 "$WORK/err"))" >&2; sleep 10
	done
	tr -d '\r' < "$WORK/out"
	return "$s"
}
on4() { on "$1" "$2" --tunnel-through-iap; }	# OS Login over IAP
on3() { on "$1" "$2"; }				# v3: metadata key, port 22
SLEEP=10
wait_for() { # wait_for <what> <seconds> <command...>
	what=$1; n=$(($2 / SLEEP)); shift 2
	printf 'waiting for %s' "$what"
	while [ "$n" -gt 0 ]; do
		if "$@" >/dev/null 2>&1; then echo " ok"; return 0; fi
		printf .; sleep "$SLEEP"; n=$((n - 1))
	done
	echo " timed out"; return 1
}
ip_of() { g compute instances describe "$1" --zone "$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)'; }
code() { # code <url> [curl args...]: HTTP status from this machine, 000 when refused
	u=$1; shift
	c=$(curl -sk --max-time 15 -o /dev/null -w '%{http_code}' "$@" "$u" 2>/dev/null) || true
	printf '%s' "${c:-000}"
}
alive4() { [ "$(code "https://$DOMAIN/alive" --resolve "$DOMAIN:443:$1")" = 200 ]; }
blocked4() { [ "$(code "https://$DOMAIN/alive" --resolve "$DOMAIN:443:$1" --max-time 5)" = 000 ]; }
# Register an account through the API: the two-step flow, keys as fixtures.
# The KDF iteration count marks the account: prelogin returns 600000 for an
# address with no account.
REGISTER='e=$1; it=$2; base=$3
t=$(curl -s -X POST "$base/identity/accounts/register/send-verification-email" -H "Content-Type: application/json" -d "{\"email\":\"$e\",\"name\":\"t\"}")
curl -s -o /dev/null -w "%{http_code}" -X POST "$base/identity/accounts/register/finish" -H "Content-Type: application/json" \
 -d "{\"email\":\"$e\",\"emailVerificationToken\":\"$t\",\"masterPasswordHash\":\"fixture-not-a-hash-0000000000000000\",\"userSymmetricKey\":\"2.fx|fx|fx\",\"userAsymmetricKeys\":{\"publicKey\":\"fx\",\"encryptedPrivateKey\":\"2.fx|fx|fx\"},\"kdf\":0,\"kdfIterations\":$it}"'
PRELOGIN='curl -s -X POST "$2/identity/accounts/prelogin" -H "Content-Type: application/json" -d "{\"email\":\"$1\"}"'

# --- preflight -------------------------------------------------------------------
say "Preflight: $P in $PROJECT ($ZONE) as $ACCOUNT"
for t in gcloud curl ssh; do command -v "$t" >/dev/null 2>&1 || { echo "$t not found" >&2; exit 1; }; done
g projects describe "$PROJECT" --format='value(projectId)' >/dev/null || { echo "$ACCOUNT cannot read $PROJECT" >&2; exit 1; }
enabled=$(g services list --enabled --format='value(config.name)')
missing=
for api in compute.googleapis.com iap.googleapis.com oslogin.googleapis.com storage.googleapis.com iam.googleapis.com; do
	printf '%s\n' "$enabled" | grep -qx "$api" || missing="$missing $api"
done
[ -z "$missing" ] || { echo "enable these APIs first: gcloud services enable$missing --project $PROJECT --account $ACCOUNT" >&2; exit 1; }
pass "account, project and APIs"

if [ -z "$IMAGES" ]; then
	command -v gh >/dev/null 2>&1 || { echo "gh not found; pass --images FILE" >&2; exit 1; }
	run=$(gh run list -R "$REPO" --workflow v4.yml --branch "$BRANCH" --event push --status success -L 1 --json databaseId --jq '.[0].databaseId')
	[ -n "$run" ] || { echo "no successful v4 workflow run on $BRANCH" >&2; exit 1; }
	IMAGES=$WORK/images.env
	gh run view "$run" -R "$REPO" --log | tr -d '\r' | sed -n 's/.*@@v4test@@ //p' | sort -u > "$IMAGES"
	echo "test images from run https://github.com/$REPO/actions/runs/$run"
fi
TAGBASE='' A='' Bimg='' BAD='' UNSIGNED='' SIGNER='' COMMIT='' EXPIRES=''
while IFS= read -r line; do
	v=${line#*=}
	case "$line" in
	BWGCTEST_TAG=ttl.sh/bwgctest-v4-*) TAGBASE=$v ;;
	BWGCTEST_A=ttl.sh/*@sha256:*) A=$v ;;
	BWGCTEST_B=ttl.sh/*@sha256:*) Bimg=$v ;;
	BWGCTEST_BAD=ttl.sh/*@sha256:*) BAD=$v ;;
	BWGCTEST_UNSIGNED=ttl.sh/*@sha256:*) UNSIGNED=$v ;;
	BWGCTEST_SIGNER=*) SIGNER=$v ;;
	BWGCTEST_COMMIT=*) COMMIT=$v ;;
	BWGCTEST_EXPIRES=*) EXPIRES=$v ;;
	esac
done < "$IMAGES"
[ -n "$TAGBASE" ] && [ -n "$A" ] && [ -n "$Bimg" ] && [ -n "$BAD" ] && [ -n "$UNSIGNED" ] && [ -n "$SIGNER" ] \
	|| { echo "incomplete image list in $IMAGES" >&2; cat "$IMAGES" >&2; exit 1; }
case "$SIGNER" in '^https://github\.com/dadatuputi/bitwarden_gcloud/\.github/workflows/v4\.yml@refs/heads/'*) ;; *) echo "unexpected signer: $SIGNER" >&2; exit 1 ;; esac
now=$(date -u +%Y-%m-%dT%H:%MZ)
[ -z "$EXPIRES" ] || expr "$now" \< "$EXPIRES" >/dev/null || { echo "the test images expired at $EXPIRES; rerun the v4 workflow" >&2; exit 1; }
head=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || true)
[ "$head" = "$COMMIT" ] || echo "note: this checkout is $head, the images were built from $COMMIT"
pass "test images $TAGBASE (expire $EXPIRES)"

COMMON="--tag $P --service-account $SA_EMAIL --bucket $BUCKET --bucket-retention-days 0 --labels bwgctest=$ID
 --image $TAGBASE:a-24h --image-digest $A --signer $SIGNER --vaultwarden-delay-days 0"
DOMAIN=vault-$ID.e2e.invalid
STAGING=https://acme-staging-v02.api.letsencrypt.org/directory
resolves_to() { [ "$(dig +short A "$1" @1.1.1.1 | tail -1)" = "$2" ]; }
issuer_of() { openssl s_client -connect "$2:443" -servername "$1" </dev/null 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null; }
staging_cert() { issuer_of "$1" "$2" | grep -q STAGING; }
real_cert() { issuer_of "$1" "$2" | grep "Let's Encrypt" | grep -vq STAGING; }

# The install as Terraform makes it, from a copy of v4 with local state; the
# test's own names, accounts and images, and nothing kept from destroy.
TFD=$WORK/v4/terraform
CBY="bwgc.sh countries"
[ "$TF" -eq 0 ] || CBY="terraform apply with countries"
tf() {
	GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token --account "$ACCOUNT") \
		terraform -chdir="$TFD" "$@" -input=false >>"$WORK/tf.log" 2>&1 || { tail -40 "$WORK/tf.log"; return 1; }
}
tf_init() {
	cp -R "$V4" "$WORK/v4" && rm -rf "$TFD/.terraform" "$TFD"/*.tfstate*
	cat > "$TFD/test_override.tf" <<'EOF'
terraform {
  backend "local" {}
}
resource "google_storage_bucket" "backups" {
  force_destroy = true
  lifecycle {
    prevent_destroy = false
  }
}
resource "google_compute_disk" "data" {
  lifecycle {
    prevent_destroy = false
  }
}
EOF
	export TF_VAR_project="$PROJECT" TF_VAR_zone="$ZONE" TF_VAR_name="$P-fresh" TF_VAR_tag="$P" TF_VAR_domain="$DOMAIN" \
		TF_VAR_email=internal TF_VAR_service_account="$SA_EMAIL" TF_VAR_countries_service_account="$CB_EMAIL" \
		TF_VAR_manage_apis=false TF_VAR_manage_roles=false TF_VAR_backup_bucket="$BUCKET" TF_VAR_bucket_retention_days=0 \
		TF_VAR_labels="{bwgctest = \"$ID\"}" TF_VAR_bwgc_image="$TAGBASE:a-24h" TF_VAR_bwgc_initial="$A" \
		TF_VAR_bwgc_signer="$SIGNER" TF_VAR_vaultwarden_initial="$VW_OLD" TF_VAR_vaultwarden_delay_days=0
	tf init
}
tf_apply() { TF_VAR_countries=$1 tf apply -auto-approve; } # tf_apply '["cn"]'
cset() { # cset cn|cn,ru|off: the country block, by bwgc.sh or Terraform
	if [ "$TF" -eq 0 ]; then B countries --instance "$I" "$1"; return; fi
	case "$1" in off) tf_apply '[]' ;; *) tf_apply "[\"$(printf '%s' "$1" | sed 's/,/","/g')\"]" ;; esac
}
tf_end() {
	say "Terraform: drift and destroy"
	rc=0; tf plan -detailed-exitcode || rc=$?
	expect "$rc" 0 "terraform plan finds nothing to change after the test"
	must "terraform destroy" tf destroy -auto-approve
	left=$(
		g compute instances list --filter="name~^$P" --format='value(name)'
		g compute disks list --filter="name~^$P" --format='value(name)'
		g compute addresses list --filter="name~^$P" --format='value(name)'
		g compute firewall-rules list --filter="name~^$P" --format='value(name)'
		g secrets list --format='value(name.basename())' | grep "^$P" || true
		g storage buckets list --format='value(name)' --filter="name=$BUCKET"
	)
	expect "$(printf '%s\n' "$left" | grep . | tr '\n' ' ' || true)" "" "terraform destroy leaves nothing behind"
}

# =================================================================================
fresh() {
	I=$P-fresh
	say "Fresh install: $I"
	tls="--email internal"
	if [ -n "$ACME" ]; then DOMAIN=$ACME; tls="--email $ACME_EMAIL --acme-ca $STAGING"; fi
	# shellcheck disable=SC2086
	if [ "$TF" -eq 1 ]; then
		must "terraform init" tf_init
		must "terraform apply" tf_apply '[]'
		must "the vault answers (terraform apply returns before the first boot ends)" wait_for "the vault" 900 alive4 "$(ip_of "$I")"
	else
		must "bwgc.sh install" B install --name "$I" --disk-name "$I-data" --domain "$DOMAIN" $tls \
			--vaultwarden-digest "$VW_OLD" $COMMON
	fi
	IP=$(ip_of "$I")
	if [ -n "$ACME" ]; then
		if [ -n "${CF_DNS_TOKEN:-}" ] && [ -n "${CF_ZONE_ID:-}" ]; then
			must "A record $DOMAIN -> $IP" dns_set "$IP"
		else
			say "Let's Encrypt staging: point an A record for $DOMAIN at $IP now"
		fi
		wait_for "$DOMAIN to resolve to $IP" 1200 resolves_to "$DOMAIN" "$IP" || fail "DNS record for $DOMAIN"
		if wait_for "a staging certificate" 1200 staging_cert "$DOMAIN" "$IP"; then
			pass "Let's Encrypt staging certificate: $(issuer_of "$DOMAIN" "$IP")"
		else
			fail "Let's Encrypt staging certificate (got: $(issuer_of "$DOMAIN" "$IP"))"
		fi
		must "bwgc.sh status sets up the outage alert once the name answers" B status --instance "$I" --alert-email "$ACME_EMAIL"
		expect "$(g monitoring uptime list-configs --filter="displayName~$I" --format='value(httpCheck.path)')" /alive "an uptime check on /alive"
		expect_in "$(g monitoring policies list --filter="displayName~$I" --format='value(displayName)')" "is down" "an alert policy for it"
	fi

	say "Host and containers"
	cat > "$WORK/probe" <<'EOF'
echo units $(systemctl is-active vaultwarden bwgc bwgc-firewall)
echo ue $(systemctl is-active update-engine)
echo timers $(systemctl is-active bwgc-update.timer bwgc-backup.timer bwgc-check.timer cos-update-reboot.timer)
for c in vaultwarden bwgc; do
	echo inspect-$c $(docker inspect $c --format '{{.Config.User}} {{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}}')
	echo md-$c $(docker exec $c curl -s -m 5 -o /dev/null -w '%{http_code}' -H Metadata-Flavor:Google http://169.254.169.254/computeMetadata/v1/ || true)
	echo dns-$c $(docker exec $c curl -s -m 10 -o /dev/null -w '%{http_code}' https://ghcr.io/v2/ || true)
done
echo md-host $(curl -s -m 5 -o /dev/null -w '%{http_code}' -H Metadata-Flavor:Google http://169.254.169.254/computeMetadata/v1/instance/id)
echo vw $(docker inspect vaultwarden --format '{{.Config.Image}}')
echo version $(docker exec bwgc cat /etc/bwgc-version)
echo ports $(ss -Hltn | awk '$4 !~ /^(127\.|\[::1\])/ {n = split($4, a, ":"); print a[n]}' | sort -un | tr '\n' ' ')
EOF
	out=$(on4 "$I" 'sudo sh -s' < "$WORK/probe")
	field() { printf '%s\n' "$out" | sed -n "s/^$1 //p"; }
	expect "$(field units)" "active active active" "vaultwarden, bwgc and the firewall unit are active"
	expect "$(field ue)" active "COS update-engine runs"
	expect "$(field timers)" "active active active active" "update, backup, check and reboot timers are active"
	expect "$(field inspect-vaultwarden)" "1000:1000 true [ALL] [no-new-privileges]" "vaultwarden: uid 1000, read-only, no capabilities"
	expect "$(field inspect-bwgc)" "1000:1000 true [ALL] [no-new-privileges]" "bwgc: uid 1000, read-only, no capabilities"
	expect "$(field md-vaultwarden)" 000 "vaultwarden cannot reach the metadata server"
	expect "$(field md-bwgc)" 000 "bwgc cannot reach the metadata server"
	expect "$(field md-host)" 200 "the host still reaches the metadata server"
	expect "$(field dns-vaultwarden)" 401 "vaultwarden resolves names and reaches the internet"
	expect "$(field dns-bwgc)" 401 "bwgc resolves names and reaches the internet"
	expect "$(field vw)" "$VW_OLD" "vaultwarden runs the pinned digest"
	expect "$(field version)" a "bwgc runs image A"
	expect "$(field ports)" "22 80 443" "listening on 22, 80 and 443 only"

	say "From outside"
	curl -sk --max-time 15 -D "$WORK/h" -o /dev/null --resolve "$DOMAIN:443:$IP" "https://$DOMAIN/" || true
	expect_in "$(tr 'A-Z' 'a-z' < "$WORK/h")" "strict-transport-security: max-age=" "HSTS from outside"
	if grep -qi '^server:' "$WORK/h"; then fail "no Server header"; else pass "no Server header"; fi
	expect "$(code "https://$DOMAIN/alive" --resolve "$DOMAIN:443:$IP")" 200 "https /alive by name"
	expect "$(code "http://$DOMAIN/" --resolve "$DOMAIN:80:$IP")" 308 "http redirects to https"
	expect "$(code "https://$IP/")" 000 "https by bare address is refused"
	expect "$(code "http://$IP/")" 000 "http by bare address is dropped"
	expect "$(code "http://$IP:8080/")" 000 "nothing else reachable (8080)"

	md=$(g compute instances describe "$I" --zone "$ZONE" --format='value(metadata.items.enable-oslogin,metadata.items.block-project-ssh-keys,metadata.items.cos-update-strategy,shieldedInstanceConfig.enableSecureBoot,serviceAccounts[0].email)' | tr '\t' ' ')
	expect "$md" "TRUE TRUE update_enabled False $SA_EMAIL" "OS Login, no project keys, COS updates, Secure Boot off (COS updates need it off), own service account"
	roles=$(g projects get-iam-policy "$PROJECT" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:$SA_EMAIL" --format='value(bindings.role)')
	expect "$roles" "" "the instance's service account has no project roles"
	addr=$(g compute addresses list --filter="address=$IP" --format='value(name)')
	expect "$addr" "$I-ip" "the address is reserved"

	say "Seed"
	E1=a-$ID@example.test E2=b-$ID@example.test
	r=$(printf '%s\n' "$REGISTER" | on4 "$I" "sudo docker exec -i vaultwarden sh -s $E1 612345 http://localhost:8080")
	expect "$r" 200 "account registered"
	on4 "$I" "sudo sh -c 'mkdir -p /mnt/disks/bwgc/data/attachments/v4test && echo $ID > /mnt/disks/bwgc/data/attachments/v4test/marker && chown -R 1000:1000 /mnt/disks/bwgc/data/attachments'" >/dev/null
	prelogin() { printf '%s\n' "$PRELOGIN" | on4 "$I" "sudo docker exec -i vaultwarden sh -s $1 http://localhost:8080"; }
	expect_in "$(prelogin "$E1")" 612345 "the account is in the vault"

	say "Backup to the bucket"
	must "bwgc-backup.service runs" on4 "$I" 'sudo systemctl start bwgc-backup.service'
	obj=$(g storage ls "gs://$BUCKET/**" | head -1)
	case "$obj" in gs://*/bwgc-*.tar.gz) pass "backup uploaded: $obj" ;; *) fail "backup uploaded" "got '$obj'" ;; esac
	name=${obj#gs://"$BUCKET"/}
	enc=$(printf '%s' "$name" | sed 's#/#%2F#g')
	out=$(on4 "$I" "set +e; tok=\$(curl -s -H Metadata-Flavor:Google http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token | sed -n 's/.*\"access_token\":\"\\([^\"]*\\)\".*/\\1/p')
echo put \$(echo x | curl -s -o /dev/null -w %{http_code} -X POST -H \"Authorization: Bearer \$tok\" --data-binary @- 'https://storage.googleapis.com/upload/storage/v1/b/$BUCKET/o?uploadType=media&ifGenerationMatch=0&name=$enc')
echo get \$(curl -s -o /dev/null -w %{http_code} -H \"Authorization: Bearer \$tok\" 'https://storage.googleapis.com/storage/v1/b/$BUCKET/o/$enc?alt=media')
echo list \$(curl -s -o /dev/null -w %{http_code} -H \"Authorization: Bearer \$tok\" 'https://storage.googleapis.com/storage/v1/b/$BUCKET/o')
echo del \$(curl -s -o /dev/null -w %{http_code} -X DELETE -H \"Authorization: Bearer \$tok\" 'https://storage.googleapis.com/storage/v1/b/$BUCKET/o/$enc')")
	expect "$(field put)" 412 "the instance cannot overwrite a backup"
	expect "$(field get)" 403 "the instance cannot read backups"
	expect "$(field list)" 403 "the instance cannot list backups"
	expect "$(field del)" 403 "the instance cannot delete backups"
	SM=https://secretmanager.googleapis.com/v1/projects/$PROJECT
	out=$(on4 "$I" "set +e; tok=\$(curl -s -H Metadata-Flavor:Google http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token | sed -n 's/.*\"access_token\":\"\\([^\"]*\\)\".*/\\1/p')
echo read \$(curl -s -o /dev/null -w %{http_code} -H \"Authorization: Bearer \$tok\" '$SM/secrets/$P-secrets/versions/latest:access')
echo list \$(curl -s -o /dev/null -w %{http_code} -H \"Authorization: Bearer \$tok\" '$SM/secrets')
echo add \$(curl -s -o /dev/null -w %{http_code} -X POST -H \"Authorization: Bearer \$tok\" -H 'Content-Type: application/json' -d '{\"payload\":{\"data\":\"eA==\"}}' '$SM/secrets/$P-secrets:addVersion')
echo compute \$(curl -s -o /dev/null -w %{http_code} -H \"Authorization: Bearer \$tok\" 'https://compute.googleapis.com/compute/v1/projects/$PROJECT/zones/$ZONE/instances')")
	expect "$(field read)" 200 "the instance can read its own secret"
	expect "$(field list)" 403 "  but cannot list secrets"
	expect "$(field add)" 403 "  or change its secret"
	expect "$(field compute)" 403 "  and the cloud-platform scope gives it nothing beyond its two grants"
	try "bwgc.sh env stores a long mail password" B env --instance "$I" set SMTP_USERNAME=v4test "SMTP_PASSWORD=v4-$ID-long-test-password" || true
	try "  and the vault still starts" wait_for "the vault" 180 alive4 "$IP" || true
	g secrets versions access latest --secret "$P-secrets" | sed -n 's/^[A-Z_]*=//p' | awk 'length >= 12' > "$WORK/vals"
	if [ ! -s "$WORK/vals" ]; then fail "no secret on the disks" "no secret value of 12 characters or more to look for"
	else expect "$(on4 "$I" 'sudo grep -rlsF -f /dev/stdin /mnt/disks/bwgc /var/lib/bwgc | head -3; echo searched' < "$WORK/vals")" searched "no secret on the disks"; fi
	expect "$(on4 "$I" 'sudo stat -c %a:%u /run/bwgc-secrets')" 500:1000 "the secrets in memory are readable by the vault's user only"
	expect "$(on4 "$I" 'sudo docker inspect vaultwarden --format "{{range .Config.Env}}{{println .}}{{end}}" | grep -c -e "^ADMIN_TOKEN=" -e "^SMTP_PASSWORD="')" 0 "  and docker's container config holds no secret value"
	try "bwgc.sh env unsets them" B env --instance "$I" unset SMTP_USERNAME SMTP_PASSWORD || true

	say "Restore"
	r=$(printf '%s\n' "$REGISTER" | on4 "$I" "sudo docker exec -i vaultwarden sh -s $E2 623456 http://localhost:8080")
	expect "$r" 200 "a second account registered after the backup"
	on4 "$I" 'sudo rm -rf /mnt/disks/bwgc/data/attachments/v4test' >/dev/null
	must "bwgc.sh restore from the bucket" B restore --instance "$I" --from "$obj"
	expect_in "$(prelogin "$E1")" 612345 "restored: the first account is back"
	case "$(prelogin "$E2")" in *623456*) fail "restored: the later account is gone" ;; *) pass "restored: the later account is gone" ;; esac
	expect "$(on4 "$I" 'sudo cat /mnt/disks/bwgc/data/attachments/v4test/marker')" "$ID" "restored: the attachment is back"
	expect "$(code "https://$DOMAIN/alive" --resolve "$DOMAIN:443:$IP")" 200 "restored: served from outside"

	say "Vaultwarden update (delay 0)"
	on4 "$I" 'sudo systemctl start bwgc-update.service' >/dev/null || true
	vw=$(on4 "$I" 'sudo docker inspect vaultwarden --format {{.Config.Image}}')
	case "$vw" in ghcr.io/dani-garcia/vaultwarden@sha256:*) [ "$vw" != "$VW_OLD" ] && pass "vaultwarden moved to $vw" || fail "vaultwarden updated" "still $vw" ;; *) fail "vaultwarden updated" "$vw" ;; esac
	expect_in "$(prelogin "$E1")" 612345 "the account survives the update"
	expect "$(on4 "$I" 'sudo ls /mnt/disks/bwgc/state/last-update-ok >/dev/null && echo yes')" yes "the update recorded success"

	setimg() { on4 "$I" "sudo sed -i 's#^BWGC_IMAGE=.*#BWGC_IMAGE='\\''$TAGBASE:$1-24h'\\''#' /var/lib/bwgc/config && sudo grep -c '$1-24h' /var/lib/bwgc/config"; }
	upd() { on4 "$I" 'sudo systemctl start bwgc-update.service >/dev/null 2>&1; sudo cat /mnt/disks/bwgc/state/bwgc.digest'; }

	say "bwgc update A to B"
	expect "$(setimg b)" 1 "image tag set to b"
	expect "$(upd)" "$Bimg" "bwgc runs B"
	expect "$(on4 "$I" 'sudo docker exec bwgc cat /etc/bwgc-version')" b "B is serving"
	expect "$(code "https://$DOMAIN/alive" --resolve "$DOMAIN:443:$IP")" 200 "served from outside on B"

	say "A broken image goes back"
	setimg bad >/dev/null
	expect "$(upd)" "$Bimg" "BAD was reverted to B"
	expect "$(on4 "$I" 'sudo cat /mnt/disks/bwgc/state/bwgc.rejected')" "$BAD" "BAD is remembered as rejected"
	expect "$(code "https://$DOMAIN/alive" --resolve "$DOMAIN:443:$IP")" 200 "served from outside after the revert"

	say "An unsigned image is refused"
	setimg unsigned >/dev/null
	expect "$(upd)" "$Bimg" "UNSIGNED was not adopted"
	expect_in "$(on4 "$I" 'sudo journalctl -u bwgc-update.service --no-pager -n 30')" "REFUSED $UNSIGNED" "the refusal is logged"

	say "Reboot"
	boot=$(on4 "$I" 'cat /proc/sys/kernel/random/boot_id')
	on4 "$I" 'sudo systemctl reboot' >/dev/null 2>&1 || true
	sleep 30
	rebooted() { b=$(on4 "$I" 'cat /proc/sys/kernel/random/boot_id'); [ -n "$b" ] && [ "$b" != "$boot" ]; }
	must "the instance came back" wait_for "the reboot" 300 rebooted
	must "the vault is served after the reboot" wait_for "the vault" 300 alive4 "$IP"
	cat > "$WORK/probe" <<'EOF'
echo units $(systemctl is-active vaultwarden bwgc bwgc-firewall)
echo md $(docker exec vaultwarden curl -s -m 5 -o /dev/null -w '%{http_code}' http://169.254.169.254/ || true)
EOF
	out=$(on4 "$I" 'sudo sh -s' < "$WORK/probe")
	expect "$(field units)" "active active active" "units active after the reboot"
	expect "$(field md)" 000 "metadata still blocked after the reboot"
	expect_in "$(prelogin "$E1")" 612345 "the account survives the reboot"

	say "Weekly check"
	out=$(on4 "$I" 'sudo systemctl start bwgc-check.service >/dev/null 2>&1; sudo cat /mnt/disks/bwgc/state/last-check')
	expect_in "$out" "sign-ups are open" "the check flags open sign-ups"
	must "bwgc.sh env closes sign-ups" B env --instance "$I" set SIGNUPS_ALLOWED=false
	out=$(on4 "$I" 'sudo systemctl start bwgc-check.service >/dev/null 2>&1; sudo cat /mnt/disks/bwgc/state/last-check')
	expect "$out" "bwgc check: all good" "then the check finds nothing wrong"

	say "Settings edited in the console"
	vsf=$WORK/vs
	setvs() { g compute instances add-metadata "$I" --zone "$ZONE" --metadata-from-file "vault-settings=$vsf" >/dev/null; }
	g compute instances describe "$I" --zone "$ZONE" --format='value(metadata.items.vault-settings)' > "$vsf"
	expect "$(grep -c '^# ' "$vsf" | awk '{ print ($1 > 20) ? "hints" : $1 }')" hints "vault-settings holds the hints"
	expect "$(grep -c '^SIGNUPS_ALLOWED=false$' "$vsf")" 1 "  and the setting bwgc.sh env changed, once"
	envof() { on4 "$I" 'sudo docker inspect vaultwarden --format "{{range .Config.Env}}{{println .}}{{end}}"' | grep "^$1=" || true; }
	started() { on4 "$I" "sudo docker inspect $1 --format {{.State.StartedAt}}"; }
	bstart=$(started bwgc)
	sed -i 's/^LOG_LEVEL=.*/LOG_LEVEL=info/' "$vsf"
	sed -i '/^ACME_CA=/d' "$vsf"; echo "ACME_CA=https://acme-v02.api.letsencrypt.org/directory" >> "$vsf"
	setvs
	lvl() { [ "$(envof LOG_LEVEL)" = LOG_LEVEL=info ]; }
	try "a console edit reaches Vaultwarden on its own" wait_for "the new setting" 120 lvl || true
	newb() { [ "$(started bwgc)" != "$bstart" ]; }
	try "  and a new ACME_CA restarts Caddy" wait_for "Caddy" 120 newb || true
	try "  and the vault serves" wait_for "the vault" 180 alive4 "$IP" || true
	cp "$vsf" "$WORK/vs.good"
	printf 'SMTP_PASSWORD=v4-%s-typo\nnot a setting\n' "$ID" >> "$vsf"
	setvs
	prob() { on4 "$I" 'sudo cat /mnt/disks/bwgc/state/settings.problem' | grep -q "not KEY=value"; }
	try "a typo saved in the console is refused" wait_for "the problem" 120 prob || true
	expect "$(envof LOG_LEVEL)" LOG_LEVEL=info "  the vault keeps its last good settings"
	try "  and serves" wait_for "the vault" 180 alive4 "$IP" || true
	expect "$(on4 "$I" "sudo grep -rlsF v4-$ID-typo /mnt/disks/bwgc /run/bwgc-settings.env /run/bwgc-vaultwarden.env; echo searched")" searched "  and the refused value reaches no file"
	out=$(on4 "$I" 'sudo systemctl start bwgc-check.service >/dev/null 2>&1; sudo cat /mnt/disks/bwgc/state/last-check')
	expect_in "$out" "vault-settings metadata was not applied" "  and the weekly check reports it"
	expect_in "$out" "SMTP_PASSWORD belongs in Secret Manager" "  with what is wrong"
	cp "$WORK/vs.good" "$vsf"; setvs
	fixed() { ! on4 "$I" 'sudo test -e /mnt/disks/bwgc/state/settings.problem'; }
	try "the fix is applied" wait_for "the fix" 120 fixed || true
	out=$(on4 "$I" 'sudo systemctl start bwgc-check.service >/dev/null 2>&1; sudo cat /mnt/disks/bwgc/state/last-check')
	expect "$out" "bwgc check: all good" "  and the check finds nothing wrong"
	expect_in "$(B env --instance "$I" set LOG_LEVEL=warn 2>&1)" "the vault runs with these settings" "bwgc.sh env waits until the vault runs with its change"

	say "Country block in VPC firewall rules"
	today=$(date -u +%F)
	desc() { g compute firewall-rules describe "$1" --format='value(description)' 2>/dev/null || true; }
	try "$CBY blocks CN, a long list" cset cn || true
	n=$(g compute firewall-rules list --filter="name~^$P-block-cn-" --format='value(sourceRanges.list())' | tr ',;' '\n\n' | grep -c . || true)
	if [ "$n" -gt 4000 ]; then pass "  CN's $n ranges, over several rules"; else fail "  CN's ranges, over several rules" "got $n"; fi
	expect_in "$(desc "$P-block-cn-1")" "bwgc cn ranges=$n checked=$today" "  and the first CN rule carries its status line"
	expect "$(g scheduler jobs describe "$P-countries" --location "$REGION" --format='value(schedule)' || true)" "17 3 * * 0" "Cloud Scheduler runs the refresh job weekly"
	expect "$(g run jobs describe "$P-countries" --region "$REGION" --format='value(spec.template.spec.template.spec.serviceAccountName)' || true)" "$CB_EMAIL" "  as its own service account"
	only="resource.type != 'compute.googleapis.com/Firewall' || resource.name.startsWith('projects/$PROJECT/global/firewalls/$P-block-')"
	bind() { g projects get-iam-policy "$PROJECT" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:$1" --format="value($2)" || true; }
	# Runs in parallel share these accounts, one binding per run.
	expect "$(bind "$CB_EMAIL" bindings.role | sort -u)" "projects/$PROJECT/roles/bwgcCountryBlock" "  which holds only the country block role in the project"
	expect_in "$(bind "$CB_EMAIL" bindings.condition.expression)" "$only" "  on rules named $P-block-* only"
	expect "$(bind "$SA_EMAIL" bindings.role | sort -u)" "projects/$PROJECT/roles/bwgcFirewallReader" "the vault's account may only read the block rules"
	expect_in "$(bind "$SA_EMAIL" bindings.condition.expression)" "$only" "  on rules named $P-block-* only"
	r2=$P-block-cn-2
	if g compute firewall-rules delete "$r2" >/dev/null 2>&1; then pass "  (deleted $r2, for the job to make again)"; else fail "  (deleted $r2, for the job to make again)"; fi
	try "the refresh job runs on Cloud Run" g run jobs execute "$P-countries" --region "$REGION" --wait || true
	expect "$(g compute firewall-rules list --filter="name=$r2" --format='value(name)' || true)" "$r2" "  and creates a missing rule"
	expect_in "$(desc "$P-block-cn-1")" "checked=$today changed=$today" "  and leaves the status line current"
	out=$(on4 "$I" 'sudo systemctl start bwgc-check.service >/dev/null 2>&1; sudo cat /mnt/disks/bwgc/state/last-check' || true)
	expect "$(printf '%s\n' "$out" | sed -n 1p)" "bwgc check: all good" "the weekly check finds the lists current"
	expect_in "$out" "the address list for cn changed on $today" "  and reports the change"
	here=$(curl -s --max-time 10 https://www.cloudflare.com/cdn-cgi/trace | sed -n 's/^loc=//p' | tr A-Z a-z)
	if [ -z "$here" ]; then
		fail "this machine's country" "the Cloudflare trace gave none"
	elif try "$CBY adds this machine's country ($here)" cset "$here,cn"; then
		expect_in "$(g compute firewall-rules list --filter="name~^$P-block-$here-" --format='value(name)')" "$P-block-$here-1" "  as deny rules named for the country"
		try "HTTPS from a blocked country gets no answer" wait_for "HTTPS from here to be dropped" 180 blocked4 "$IP" || true
		expect "$(code "http://$DOMAIN/" --resolve "$DOMAIN:80:$IP")" 308 "port 80 still answers, for Let's Encrypt"
	fi
	try "$CBY off" cset off || true
	expect "$(g compute firewall-rules list --filter="name~^$P-block-" --format='value(name)')" "" "  which removes every block rule"
	expect "$(g run jobs list --region "$REGION" --format='value(metadata.name)' | grep "^$P" || true)" "" "  and the refresh job"
	expect "$(g scheduler jobs list --location "$REGION" --format='value(name.basename())' | grep "^$P" || true)" "" "  and its schedule"
	roles=$(g projects get-iam-policy "$PROJECT" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:$SA_EMAIL" --format='value(bindings.role)')
	expect "$roles" "" "  and the vault's firewall read right"
	try "served again with no country blocked" wait_for "the vault" 180 alive4 "$IP" || true
}

# =================================================================================
migrate() {
	V3=$P-v3 M4=$P-mig D3=$P-v3data DOMAIN=vault-$ID.e2e.invalid
	[ -z "$WEEK" ] || DOMAIN=$ACME
	say "v3 install: $V3"
	family=$(g compute images list --project cos-cloud --filter='family~^cos-[0-9]+-lts$' --format='value(family)' | sort -t- -k2 -n | tail -1)
	myip=$(curl -s --max-time 10 https://checkip.amazonaws.com | tr -d '\n')
	case "$myip" in *.*.*.*) ;; *) echo "could not find this machine's address for the ssh rule" >&2; exit 1 ;; esac
	must "ssh rule for this machine only" g compute firewall-rules create "$P-v3-ssh" --allow tcp:22 --source-ranges "$myip/32" --target-tags "$P-v3" --format=none
	must "v3 instance created" g compute instances create "$V3" --zone "$ZONE" --machine-type e2-micro \
		--image-family "$family" --image-project cos-cloud --boot-disk-size 10GB --boot-disk-type pd-standard \
		--tags "$P-v3,$P" --labels "bwgctest=$ID" --metadata enable-oslogin=FALSE,block-project-ssh-keys=TRUE \
		--no-service-account --no-scopes --format=none
	sshok() { [ "$(on3 "$V3" 'echo up')" = up ]; }
	must "ssh to the v3 instance" wait_for "ssh" 300 sshok
	SMTP_PW='pa ss"w$rd#1'	# as in v3-env.sh
	sh "$V4/tests/v3-env.sh" "$DOMAIN" > "$WORK/v3.env"
	if [ -n "$WEEK" ]; then
		sed -i "s/^EMAIL=.*/EMAIL=$ACME_EMAIL/" "$WORK/v3.env"
		must "v3 open on 80 and 443" g compute firewall-rules create "$P-v3-web" --allow tcp:80,tcp:443 --target-tags "$P-v3" --format=none
		must "A record $DOMAIN -> $(ip_of "$V3")" dns_set "$(ip_of "$V3")"
		wait_for "$DOMAIN to resolve to the v3 instance" 1200 resolves_to "$DOMAIN" "$(ip_of "$V3")" || fail "DNS record for $DOMAIN"
	fi
	on3 "$V3" "git clone -q https://github.com/$REPO ~/bitwarden_gcloud${V3_REF:+ && git -C ~/bitwarden_gcloud checkout -q $V3_REF}" >/dev/null
	if [ "$V3_TUNNEL" = 1 ]; then
		printf 'COMPOSE_FILE=docker-compose.yml:docker-compose.tunnel.yml\nTUNNEL_TOKEN=not-a-real-token\n' >> "$WORK/v3.env"
	fi
	on3 "$V3" 'cat > ~/bitwarden_gcloud/.env' < "$WORK/v3.env"
	if [ "$V3_VW" != - ]; then
		on3 "$V3" "cd ~/bitwarden_gcloud && awk -v img='$V3_VW' '/^  bitwarden:/ {s=1} s && /^ *image:/ {sub(/image:.*/, \"image: \" img); s=0} {print}' docker-compose.yml > dc && cat dc > docker-compose.yml && rm dc"
	fi
	# Each era's own way to run compose on COS.
	on3 "$V3" 'cd ~/bitwarden_gcloud
if grep -q bwgc-compose utilities/install-alias.sh; then sh utilities/install-alias.sh >/dev/null; . ~/.bwgc-compose.sh; docker-compose up -d
elif grep -q "docker compose" utilities/install-alias.sh; then docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD:$PWD" -w="$PWD" docker compose up -d
else docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD:$PWD" -w="$PWD" docker/compose up -d; fi > ~/compose.log 2>&1' || true
	# docker/compose (Compose 1.26) may no longer talk to the Docker on current
	# COS; containers it made years ago still run, so make the same ones with
	# Compose v2.
	if [ -z "$(on3 "$V3" 'docker ps -aq --filter name=^bitwarden$')" ]; then
		echo "  this era's compose did not start the stack: $(on3 "$V3" 'tail -3 ~/compose.log' | tr '\n' ' ')"
		echo "  starting the same compose file with Compose v2 instead"
		on3 "$V3" 'cd ~/bitwarden_gcloud && docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD:$PWD" -w="$PWD" docker compose up -d >/dev/null 2>&1' || true
	fi
	[ "$V3_VW" = - ] || on3 "$V3" 'docker stop watchtower >/dev/null 2>&1; true' >/dev/null
	cv() { on3 "$V3" "docker run --rm -i --network container:bitwarden curlimages/curl:8.11.1 $1"; }
	v3alive() { [ "$(cv '-s -o /dev/null -w %{http_code} http://localhost:80/alive')" = 200 ]; }
	# Vaultwarden 1.33 moved these from /api to /identity; old ones have only /api.
	prelogin3() { printf '{"email":"%s"}' "$1" | cv "-sf -X POST http://localhost:80/identity/accounts/prelogin -H Content-Type:application/json -d @-" \
		|| printf '{"email":"%s"}' "$1" | cv "-s -X POST http://localhost:80/api/accounts/prelogin -H Content-Type:application/json -d @-"; }
	must "v3 vault up" wait_for "the v3 vault" 600 v3alive
	V3_PW=$(on3 "$V3" 'docker inspect bitwarden --format "{{range .Config.Env}}{{println .}}{{end}}" | sed -n "s/^SMTP_PASSWORD=//p"')
	if [ "$V3_PW" = "$SMTP_PW" ]; then pass "v3 container has the awkward password"
	elif [ -n "$V3_PW" ]; then pass "v3 container has the awkward password, as this era's compose reads it: $V3_PW"
	else fail "v3 container has a mail password"; fi
	echo "  v3 runs $(on3 "$V3" 'docker inspect bitwarden --format {{.Config.Image}}')"
	E3=c-$ID@example.test
	r=$(printf '%s\n' "$REGISTER" | on3 "$V3" "docker run --rm -i --network container:bitwarden --entrypoint sh curlimages/curl:8.11.1 -s $E3 634567 http://localhost:80")
	if [ "$r" != 200 ]; then
		r=$(cv "-s -o /dev/null -w %{http_code} -X POST http://localhost:80/api/accounts/register -H Content-Type:application/json -d @-" <<EOF
{"name":"t","email":"$E3","masterPasswordHash":"fixture-not-a-hash-0000000000000000","masterPasswordHint":null,"key":"2.fx|fx|fx","kdf":0,"kdfIterations":634567,"keys":{"publicKey":"fx","encryptedPrivateKey":"2.fx|fx|fx"}}
EOF
)
	fi
	expect "$r" 200 "v3 account registered"
	v3data() { on3 "$V3" 'docker inspect bitwarden --format "{{range .Mounts}}{{if eq .Destination \"/data\"}}{{.Source}}{{end}}{{end}}"'; }
	DATA3=$(v3data)
	on3 "$V3" "d=$DATA3/attachments/v4test; sudo mkdir -p \$d && echo $ID | sudo tee \$d/marker" >/dev/null

	if [ "$V3_DISK" = 1 ]; then
		say "v3 onto a data disk (utilities/migrate-to-data-disk.sh)"
		must "migrate-to-data-disk.sh" sh -c "cd '$WORK' && '$ROOT/utilities/migrate-to-data-disk.sh' --instance '$V3' --zone '$ZONE' --disk-name '$D3' --yes >'$WORK/m2dd.log' 2>&1" \
			|| { tail -20 "$WORK/m2dd.log"; exit 1; }
		must "v3 vault up on the data disk" wait_for "the v3 vault" 300 v3alive
		DATA3=$(v3data)
	fi
	IP3=$(ip_of "$V3")
	if [ -n "$WEEK" ]; then
		if wait_for "a Let's Encrypt certificate on v3" 1200 real_cert "$DOMAIN" "$IP3"; then pass "v3 serves a Let's Encrypt certificate: $(issuer_of "$DOMAIN" "$IP3")"
		else fail "v3 serves a Let's Encrypt certificate" "$(issuer_of "$DOMAIN" "$IP3")"; fi
	fi

	[ "$V3_TUNNEL" = 0 ] || COMMON="$COMMON --drop-tunnel"
	say "A migration that fails after v3 is stopped puts v3 back"
	# No such image family: only the instance create fails, once v3 has been
	# stopped and its disk and address moved.
	# shellcheck disable=SC2086
	if B migrate --instance "$V3" --name "$P-migfail" $COMMON --image-family cos-0-lts > "$WORK/migfail.log" 2>&1; then
		fail "the forced migration failure exits non-zero"
	else
		pass "the forced migration failure exits non-zero"
	fi
	expect_in "$(cat "$WORK/migfail.log")" "$V3 serves the vault again" "it says v3 is back"
	expect "$(g compute instances describe "$V3" --zone "$ZONE" --format='value(status)')" RUNNING "v3 is running again"
	expect "$(ip_of "$V3")" "$IP3" "v3 has its address again"
	if wait_for "the v3 vault" 300 v3alive; then pass "v3 serves again after the failed migration"; else fail "v3 serves again after the failed migration"; fi
	expect_in "$(prelogin3 "$E3")" 634567 "after the failed migration: the account is there"
	tail -5 "$WORK/migfail.log" | sed 's/^/       /'

	say "v3 to v4 (bwgc.sh migrate)"
	# shellcheck disable=SC2086
	must "bwgc.sh migrate" B migrate --instance "$V3" --name "$M4" $COMMON
	expect "$(ip_of "$M4")" "$IP3" "v4 took over the v3 address"
	expect "$(g compute instances describe "$V3" --zone "$ZONE" --format='value(status)')" TERMINATED "the v3 instance is stopped, not deleted"
	if ls "$WORK"/bwgc-backups/v3-before-v4-*.tar.gz >/dev/null 2>&1; then pass "the pre-migration backup was downloaded"; else fail "the pre-migration backup was downloaded"; fi
	if wait_for "the vault" 300 alive4 "$IP3"; then pass "v4 serves the migrated vault"; else fail "v4 serves the migrated vault"; fi
	out=$(printf '%s\n' "$PRELOGIN" | on4 "$M4" "sudo docker exec -i vaultwarden sh -s $E3 http://localhost:8080")
	expect_in "$out" 634567 "migrated: the account is there"
	expect "$(on4 "$M4" 'sudo cat /mnt/disks/bwgc/data/attachments/v4test/marker')" "$ID" "migrated: the attachment is there"
	expect "$(g secrets versions access latest --secret "$P-secrets" | sed -n 's/^SMTP_PASSWORD=//p')" "$V3_PW" "migrated: the awkward password is in Secret Manager byte for byte"
	g compute instances describe "$M4" --zone "$ZONE" --format='value(metadata.items.vault-settings)' > "$WORK/vs-m4"
	expect "$(grep -c '^SMTP_PASSWORD=' "$WORK/vs-m4")" 0 "  and not in vault-settings"
	# The old checkout stays on a v3 data disk for rollback, .env and all.
	expect "$(on4 "$M4" 'sudo grep -rlsF --exclude-dir=bitwarden_gcloud -f /dev/stdin /mnt/disks/bwgc; echo searched' <<EOF
$V3_PW
EOF
)" searched "  or on the disk outside the old checkout"
	expect "$(on4 "$M4" 'sudo docker exec vaultwarden cat /run/secrets/SMTP_PASSWORD')" "$V3_PW" "migrated: vaultwarden reads the same password from its file"
	expect "$(grep '^DOMAIN=' "$WORK/vs-m4")" "DOMAIN=$DOMAIN" "migrated: the domain carried over into vault-settings"
	expect "$(grep -c '^SMTP_HOST=.' "$WORK/vs-m4")" 1 "migrated: the mail settings too"
	[ -z "$WEEK" ] || try "migrated: v4 serves v3's Let's Encrypt certificate" real_cert "$DOMAIN" "$IP3" || true

	say "Rollback to v3"
	try "a country block on the migrated vault (AQ)" B countries --instance "$M4" AQ || true
	must "bwgc.sh rollback" B rollback --instance "$M4" --to "$V3"
	expect "$(g compute firewall-rules list --filter="name~^$P-block-" --format='value(name)')" "" "rollback removes the v4 country block"
	expect "$(g run jobs list --region "$REGION" --format='value(metadata.name)' | grep "^$P" || true)" "" "  and its refresh job"
	expect "$(g compute instances describe "$M4" --zone "$ZONE" --format='value(status)')" TERMINATED "v4 is stopped"
	expect "$(ip_of "$V3")" "$IP3" "v3 has its address back"
	must "v3 vault up again" wait_for "the v3 vault" 420 v3alive
	expect_in "$(prelogin3 "$E3")" 634567 "rolled back: the account is there"
	expect "$(on3 "$V3" "sudo cat $DATA3/attachments/v4test/marker")" "$ID" "rolled back: the attachment is there"
	[ -z "$WEEK" ] || week
}

# The upgraded vault that stays up for a week to watch unattended updates.
week() {
	W4=$P-week
	say "Week-long vault: $W4"
	[ "$FAILED" -eq 0 ] || { echo "not starting the week: $FAILED checks failed"; return 0; }
	g compute instances delete "$M4" --zone "$ZONE" --quiet >/dev/null 2>&1 || true
	# The first upgrade pinned the newest Vaultwarden on this data disk; start older.
	on3 "$V3" 'sudo rm -f /mnt/disks/bwgc/state/vaultwarden.digest /mnt/disks/bwgc/state/vaultwarden.prev' >/dev/null
	# shellcheck disable=SC2086
	must "bwgc.sh migrate onto an older Vaultwarden" B migrate --instance "$V3" --name "$W4" $COMMON \
		--image "${WEEK%@*}:24h" --image-digest "$WEEK" --vaultwarden-digest "$VW_OLD" --vaultwarden-delay-days 3 --alert-email "$ACME_EMAIL"
	must "the week's vault serves" wait_for "the vault" 300 alive4 "$IP3"
	try "  with v3's Let's Encrypt certificate" real_cert "$DOMAIN" "$IP3" || true
	out=$(printf '%s\n' "$PRELOGIN" | on4 "$W4" "sudo docker exec -i vaultwarden sh -s $E3 http://localhost:8080")
	expect_in "$out" 634567 "  and the v3 account"
	expect "$(on4 "$W4" 'sudo cat /mnt/disks/bwgc/state/vaultwarden.digest')" "$VW_OLD" "  on the older Vaultwarden"
	must "the stopped v3 server is deleted" g compute instances delete "$V3" --zone "$ZONE" --quiet
	g compute firewall-rules delete "$P-v3-web" "$P-v3-ssh" --quiet >/dev/null 2>&1 || true
	[ "$FAILED" -gt 0 ] || KEEP=1
}

case "$ONLY" in
fresh) fresh; [ "$TF" -eq 0 ] || tf_end ;;
migrate) migrate ;;
*) fresh; migrate ;;
esac
