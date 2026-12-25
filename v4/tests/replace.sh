#!/bin/sh
# bwgc.sh migrate, rollback and upgrade-os against a gcloud stand-in that keeps
# instances, disks and addresses in files, failing one step at a time. Every
# failure must exit non-zero and leave the old instance running with its disk
# and address.
set -eu
V4=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     /' "$T/out" | tail -12; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
mkdir -p "$T/bin"

cat > "$T/bin/gcloud" <<'EOF'
#!/bin/sh
# State: $G/i/<name>/{status,disk,ip,tags,settings}, $G/a/<name> holds an address.
for a; do printf "'%s' " "$(printf '%s' "$a" | sed "s/'/'\\\\''/g")"; done >> "$CALLS"; echo >> "$CALLS"
while [ $# -gt 0 ]; do case "$1" in --project|--account) shift 2 ;; --quiet) shift ;; *) break ;; esac; done
printf '%s\n' "$*" >> "$G/calls"
I=$G/i
arg() { # arg <flag> <args...>: the value of --flag or --flag=
	f=$1; shift
	while [ $# -gt 0 ]; do
		case "$1" in "$f") echo "$2"; return ;; "$f"=*) echo "${1#*=}"; return ;; esac
		shift
	done
}
failing() { # failing <step>: fails the first time FAIL_AT names it
	[ "${FAIL_AT:-}" = "$1" ] && [ ! -e "$G/failed" ] && { : > "$G/failed"; echo "ERROR: (gcloud) injected failure at $1" >&2; return 0; }
	return 1
}
holder() { for d in "$I"/*/; do [ "$(cat "$d/disk" 2>/dev/null)" = "$1" ] && basename "$d"; done; true; }
iphold() { for d in "$I"/*/; do [ "$(cat "$d/ip" 2>/dev/null)" = "$1" ] && basename "$d"; done; true; }
running() { [ "$(cat "$I/$1/status" 2>/dev/null)" = RUNNING ]; }
case "$1 $2 $3" in
"compute instances describe")
	n=$4; [ -d "$I/$n" ] || { echo "ERROR: not found: $n" >&2; exit 1; }
	case "$(arg --format "$@")" in
	"") exit 0 ;;
	*accessConfigs*natIP*) cat "$I/$n/ip" 2>/dev/null || true ;;
	*accessConfigs*name*) [ -s "$I/$n/ip" ] && echo external-nat || true ;;
	*networkTier*) echo PREMIUM ;;
	*network.basename*) echo default ;;
	*tags.items*) cat "$I/$n/tags" ;;
	*labels*) echo "bwgctest=1" ;;
	*status*) cat "$I/$n/status" ;;
	*bwgc-settings*) cat "$I/$n/settings" 2>/dev/null || true ;;
	*vault-settings*) cat "$I/$n/vs" 2>/dev/null || true ;;
	*serviceAccounts*) cat "$I/$n/sa" 2>/dev/null || echo "sa@p.iam.gserviceaccount.com" ;;
	*bwgc-v3-boot-disk*) [ ! -e "$I/$n/bootcopy" ] || echo 1 ;;
	*bwgc-country-rules*) sed -n 's/^bwgc-country-rules=//p' "$I/$n/md" 2>/dev/null || true ;;
	esac ;;
"compute instances stop") failing "stop $4" && exit 1; echo TERMINATED > "$I/$4/status" ;;
"compute instances start") failing "start $4" && exit 1; echo RUNNING > "$I/$4/status" ;;
"compute instances detach-disk")
	failing "detach-disk $4" && exit 1
	[ "$(cat "$I/$4/disk" 2>/dev/null)" = "$(arg --disk "$@")" ] || { echo "ERROR: disk not attached to $4" >&2; exit 1; }
	: > "$I/$4/disk" ;;
"compute instances attach-disk")
	failing "attach-disk $4" && exit 1
	d=$(arg --disk "$@"); [ -z "$(holder "$d")" ] || { echo "ERROR: $d is in use" >&2; exit 1; }
	echo "$d" > "$I/$4/disk" ;;
"compute instances delete-access-config") failing "delete-access-config $4" && exit 1; : > "$I/$4/ip" ;;
"compute instances add-access-config")
	failing "add-access-config $4" && exit 1
	ip=$(arg --address "$@"); [ -z "$(iphold "$ip")" ] && [ ! -s "$I/$4/ip" ] || { echo "ERROR: address in use" >&2; exit 1; }
	echo "$ip" > "$I/$4/ip" ;;
"compute instances create")
	n=$4; failing "create $n" && exit 1
	[ ! -d "$I/$n" ] || { echo "ERROR: $n exists" >&2; exit 1; }
	tags=$(arg --tags "$@")
	case ",$tags," in *,*) printf '%s\n' "$tags" | tr , '\n' | sort | uniq -d | grep -q . && { echo "ERROR: Duplicate tags are not allowed: $tags" >&2; exit 1; } ;; esac
	d=$(arg --disk "$@"); d=${d#name=}; d=${d%%,*}
	[ -z "$(holder "$d")" ] || { echo "ERROR: $d is in use" >&2; exit 1; }
	ip=; a=$(arg --address "$@"); [ -z "$a" ] || ip=$(cat "$G/a/$a")
	[ -z "$ip" ] || [ -z "$(iphold "$ip")" ] || { echo "ERROR: address in use" >&2; exit 1; }
	mkdir -p "$I/$n"; echo RUNNING > "$I/$n/status"; echo "$d" > "$I/$n/disk"; echo "$ip" > "$I/$n/ip"
	echo "$tags" | tr , ';' > "$I/$n/tags"
	m=$(arg --metadata-from-file "$@")
	for kv in $(printf '%s\n' "$m" | tr , ' '); do
		case "$kv" in bwgc-settings=*) cp "${kv#*=}" "$I/$n/settings" ;; vault-settings=*) cp "${kv#*=}" "$I/$n/vs" ;; esac
	done
	arg --metadata "$@" | tr , '\n' | grep '^bwgc-country-rules=' > "$I/$n/md" || rm -f "$I/$n/md"
	arg --metadata "$@" | tr , '\n' | grep -q '^bwgc-v3-boot-disk=1' && : > "$I/$n/bootcopy"; true ;;
"compute instances delete") rm -rf "${I:?}/$4" ;;
"compute addresses list")
	ip=$(arg --filter "$@"); ip=${ip#address=}
	for f in "$G"/a/*; do [ -e "$f" ] && [ "$(cat "$f")" = "$ip" ] && basename "$f"; done; true ;;
"compute addresses create") failing "addresses create" && exit 1; mkdir -p "$G/a"; arg --addresses "$@" > "$G/a/$4" ;;
"compute images list") echo cos-121-lts ;;
"compute images describe-from-family") echo cos-121-x ;;
"compute scp") failing scp && exit 1; exit 1 ;;
"compute ssh "*)
	n=$3; c=$(arg --command "$@")
	running "$n" || { echo "ssh: connect to host $n: Connection refused" >&2; exit 255; }
	disk=$(cat "$I/$n/disk")
	case "$c" in
	*findmnt*) echo "$disk" ;;
	"sudo sh -s")
		in=$(cat)
		case "$in" in
		*STAGE=probe*V3CONVERT_MARK*)
			if [ -e "$G/boot-$n" ]; then echo "KIND boot-disk"; else echo "KIND data-disk"; fi
			printf 'DATA /mnt/disks/bwgc/bitwarden_gcloud/bitwarden\nSIZE_KB 2048\nVW vaultwarden/server:latest-alpine\n'
			[ ! -e "$G/v3-tunnel" ] || echo TUNNEL
			printf 'DOMAIN vault.example.com\nEMAIL me@example.com\nSETTING SIGNUPS_ALLOWED=false\n'
			echo "SECRETS $(printf 'ADMIN_TOKEN=tok\nSMTP_PASSWORD=p w\n' | base64 | tr -d '\n')"
			[ ! -s "$G/v3-countries" ] || echo "COUNTRIES $(cat "$G/v3-countries")"; echo PROBED ;;
		*V3CONVERT_MARK*)
			echo "$in" | grep -x 'DROP_TUNNEL=.' >> "$G/convert-flags"
			failing convert && { echo "tar: write error"; exit 1; }
			printf 'BACKUP /mnt/disks/bwgc/backups/v3-before-v4-x.tar.gz\n'; echo CONVERTED ;;
		*"systemctl is-active vaultwarden bwgc"*)
			failing "health $n" && : > "$G/unhealthy-$n"
			[ -n "$disk" ] && [ ! -e "$G/unhealthy-$n" ] && echo "active active 200" || echo "inactive inactive" ;;
		*'WANT='*)
			printf '%s\n' "$in" | sed -n "s/^RESTART='\(..*\)'\$/restart/p" >> "$G/env-restarts-$n"
			echo "the vault runs with these settings" ;;
		esac ;;
	*mail_test*) [ ! -e "$G/mail-fails" ] || { echo "curl: (67) Login denied" >&2; exit 1; }; echo "${c##*mail_test }" | tr -dc 0-9 > "$G/mail-$n" ;;
	*"healthy vaultwarden && healthy bwgc"*|*"curl -sf -o /dev/null http://localhost:80/alive"*)
		{ [ -n "$disk" ] || [ -e "$G/boot-$n" ]; } && [ ! -e "$G/unhealthy-$n" ] ;;
	*"compose.sh up"*) echo "$n" >> "$G/compose-up" ;;
	*bwgc.digest*) echo "ghcr.io/x/y@sha256:1111111111111111111111111111111111111111111111111111111111111111" ;;
	"sudo cat "*) echo archive ;;
	*) echo "fake gcloud: unknown command for $n: $c" >&2; exit 1 ;;
	esac ;;
"compute firewall-rules describe") case "$4" in *-block-*) [ -e "$G/fw/$4" ] ;; *) exit 0 ;; esac ;;
"compute firewall-rules create"|"compute firewall-rules update")
	case "$4" in *-block-*) ;; *) exit 0 ;; esac
	[ ! -e "$G/fw-broken" ] || exit 1; mkdir -p "$G/fw"; rf=$G/fw/$4
	[ "$3" = update ] || printf '%s %s %s %s\n' "$(arg --direction "$@")" "$(arg --action "$@")" "$(arg --rules "$@")" "$(arg --priority "$@")" > "$rf.head"
	l() { x=$1; v=$(arg "$@"); shift; case " $* " in *" $x "*|*" $x="*) echo "$v" ;; *) sed -n "${N}p" "$rf" 2>/dev/null ;; esac; }
	N=1 a=$(l --target-service-accounts "$@"); N=2 b=$(l --source-ranges "$@"); N=3 c=$(l --description "$@")
	printf '%s\n%s\n%s\n' "$a" "$b" "$c" > "$rf" ;;
"compute firewall-rules delete") rm -f "$G/fw/$4" "$G/fw/$4.head" ;;
"compute firewall-rules list")
	re=$(arg --filter "$@"); re=${re#name~}
	for f in "$G"/fw/*; do
		case "$f" in *.head|*'*') continue ;; esac
		basename "$f" | grep -q -- "$re" || continue
		case "$(arg --format "$@")" in
		*targetServiceAccounts*) sed -n 1p "$f" ;;
		*sourceRanges*) sed -n 2p "$f" ;;
		*description*) sed -n 3p "$f" ;;
		*) basename "$f" ;;
		esac
	done ;;
"services enable "*) echo "$3" >> "$G/apis" ;;
"iam service-accounts create") echo "$4" >> "$G/sas" ;;
"iam service-accounts delete") grep -vx "${4%%@*}" "$G/sas" > "$G/sas.x" || true; mv "$G/sas.x" "$G/sas" ;;
"iam roles describe") [ -e "$G/roles/$4" ] ;;
"iam roles create"|"iam roles update") mkdir -p "$G/roles"; arg --permissions "$@" > "$G/roles/$4" ;;
"projects add-iam-policy-binding "*) echo "$(arg --member "$@") $(arg --role "$@")" >> "$G/pbind"; cat "$(arg --condition-from-file "$@")" >> "$G/pbind.cond" ;;
"projects remove-iam-policy-binding "*) grep -vxF "$(arg --member "$@") $(arg --role "$@")" "$G/pbind" > "$G/pbind.x" || true; mv "$G/pbind.x" "$G/pbind" ;;
"run jobs deploy")
	printf '%s\n' "$(arg --image "$@")" "$(arg --service-account "$@")" "$(arg --args "$@")" > "$G/job"
	arg --set-env-vars "$@" > "$G/job.env" ;;
"run jobs add-iam-policy-binding") echo "$(arg --member "$@") $(arg --role "$@")" >> "$G/job.invoker" ;;
"compute instances add-metadata")
	m=$(arg --metadata-from-file "$@")
	case "$m" in vault-settings=*) cp "${m#*=}" "$I/$4/vs" ;; *) arg --metadata "$@" > "$I/$4/md" ;; esac ;;
"compute instances remove-metadata") rm -f "$I/$4/md" ;;
"run jobs execute")
	[ -e "$G/job" ] || exit 1
	failing "job execute" && exit 1
	cmd=$(sed -n 3p "$G/job")
	( IFS=,; for kv in $(cat "$G/job.env"); do export "$kv"; done; unset IFS; sh -c "${cmd#-c,}" ) >> "$G/job.log" 2>&1 ;;
"auth print-access-token ") failing token && exit 1; exit 0 ;;
"run jobs delete") rm -f "$G/job" "$G/job.env" "$G/job.invoker" ;;
"scheduler jobs describe") [ -e "$G/sched" ] ;;
"scheduler jobs create"|"scheduler jobs update")
	printf '%s\n' "$(arg --schedule "$@")" "$(arg --uri "$@")" "$(arg --oauth-service-account-email "$@")" > "$G/sched" ;;
"scheduler jobs delete") rm -f "$G/sched" ;;
"services list "*) echo secretmanager.googleapis.com ;;
"secrets describe "*) [ -d "$G/sec/$3" ] ;;
"secrets create "*) mkdir -p "$G/sec/$3"; cat > "$G/sec/$3/1" ;;
"secrets add-iam-policy-binding "*) arg --member "$@" > "$G/sec/$3.reader" ;;
"secrets versions access") s=$G/sec/$(arg --secret "$@"); cat "$s/$(ls "$s" | grep -vx '.*\.gone' | sort -n | tail -1)" ;;
"secrets versions add") s=$G/sec/$4; failing "secret add" && exit 1; n=$(ls "$s" | grep -c .); cat > "$s/$((n + 1))" ;;
"secrets versions list") ls "$G/sec/$4" | grep -vx '.*\.gone' | sort -rn ;;
"secrets versions destroy") s=$G/sec/$(arg --secret "$@"); mv "$s/$4" "$s/$4.gone" ;;
"iam service-accounts describe") case "$4" in bwgc-countries@*) grep -qx bwgc-countries "$G/sas" 2>/dev/null ;; *) exit 0 ;; esac ;;
"compute disks describe") [ -e "$G/disks/$4" ] ;;
"compute disks create") failing "disk create" && exit 1; mkdir -p "$G/disks"; [ ! -e "$G/disks/$4" ] && : > "$G/disks/$4" ;;
"compute disks delete") [ -z "$(holder "$4")" ] || { echo "ERROR: $4 is in use" >&2; exit 1; }; rm "$G/disks/$4" ;;
"storage buckets describe") exit 0 ;;
"storage buckets add-iam-policy-binding") exit 0 ;;
*) echo "fake gcloud: unhandled: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/gcloud"
GCLOUD=$(command -v gcloud) || { echo "these tests need gcloud, to parse each call"; exit 1; }
export PATH="$T/bin:$PATH" BWGC_WAIT_SLEEP=0 BWGC_WAIT_TRIES=3 CALLS="$T/calls" GCLOUD
: > "$T/calls"

# The fake knows the conversion script by this marker.
grep -q '^echo CONVERTED$' "$V4/bwgc.sh" || { echo "bwgc.sh no longer ends its conversion with CONVERTED" >&2; exit 1; }
sed 's/^echo CONVERTED$/echo CONVERTED # V3CONVERT_MARK/' "$V4/bwgc.sh" > "$T/bwgc.sh"
cp "$V4/lib-cloud-config.sh" "$V4/release.env" "$V4/vault-settings.env" "$T/"; cp -r "$V4/host" "$T/"

D=sha256:0000000000000000000000000000000000000000000000000000000000000000
COMMON="--project p --zone us-east1-b --account a@example.com --yes --image-digest ghcr.io/x/y@$D --vaultwarden-digest ghcr.io/v/w@$D"
inst() { # inst <name> <status> <disk> <ip> <tags>
	mkdir -p "$G/i/$1"; echo "$2" > "$G/i/$1/status"; echo "$3" > "$G/i/$1/disk"; echo "$4" > "$G/i/$1/ip"; echo "$5" > "$G/i/$1/tags"
}
world() { # a v3 instance with its disk and address
	G=$T/g-$1; export G; rm -rf "$G"; mkdir -p "$G/i" "$G/a" "$G/run"
	inst v3 RUNNING v3data 203.0.113.7 "bwgc;http-server"
}
st() { cat "$G/i/$1/$2" 2>/dev/null || true; }
run() { s=0; ( cd "$G/run" && sh "$T/bwgc.sh" "$@" ) > "$T/out" 2>&1 || s=$?; return "$s"; }
serves() { # serves <instance>: running with the disk and the address
	[ "$(st "$1" status)" = RUNNING ] && [ "$(st "$1" disk)" = v3data ] && [ "$(st "$1" ip)" = 203.0.113.7 ]
}
quiet() { # quiet <instance>: stopped, no disk, no address (or does not exist)
	[ ! -d "$G/i/$1" ] || { [ "$(st "$1" status)" = TERMINATED ] && [ -z "$(st "$1" disk)" ] && [ -z "$(st "$1" ip)" ]; }
}

# --- migrate ------------------------------------------------------------------------
world ok
# shellcheck disable=SC2086
check "migrate succeeds" 'run migrate --instance v3 --name v4 $COMMON'
check "v4 has the disk and the address" 'serves v4'
check "v3 is stopped without them" 'quiet v3 && [ -d "$G/i/v3" ]'
check "tags are not repeated" '[ "$(st v4 tags)" = "bwgc;http-server" ]'
check "it says how to roll back" 'grep -q "rollback --instance v4 --to v3" "$T/out"'
S=$G/sec/bwgc-secrets
check "v3's passwords and tokens go to Secret Manager" '[ "$(grep -c . "$S/2")" = 3 ] && grep -qx "SMTP_PASSWORD=p w" "$S/2" && grep -qx ADMIN_TOKEN=tok "$S/2"'
check "  with one version left to read" '[ -e "$S/1.gone" ] && [ "$(ls "$S" | grep -vc gone)" = 1 ]'
check "  that only the vault's service account may read" '[ "$(cat "$S.reader")" = "serviceAccount:bwgc-vault@p.iam.gserviceaccount.com" ]'
check "  and not in the instance's settings" '! grep -q "=tok$\|p w" "$G/i/v4/settings" "$G/i/v4/vs"'
check "v3's plain settings go to vault-settings, below the hints" 'grep -qx SIGNUPS_ALLOWED=false "$G/i/v4/vs" && [ "$(grep -c "^SIGNUPS_ALLOWED=" "$G/i/v4/vs")" = 1 ] && grep -qx DOMAIN=vault.example.com "$G/i/v4/vs" && grep -qx EMAIL=me@example.com "$G/i/v4/vs"'

for step in "stop v3" "detach-disk v3" "delete-access-config v3" "create v4" "health v4"; do
	world "$(echo "$step" | tr ' ' -)"
	# shellcheck disable=SC2086
	check "migrate failing at '$step' exits non-zero" '! FAIL_AT="$step" run migrate --instance v3 --name v4 $COMMON'
	check "  at that step" '[ -e "$G/failed" ]'
	check "  and v3 serves again with its disk and address" 'serves v3 && grep -q "v3 serves the vault again" "$T/out"'
	check "  and v4 is left stopped with nothing" 'quiet v4'
	check "  and it does not claim success" '! grep -q "runs v4 on" "$T/out"'
	if [ -d "$G/i/v4" ]; then
		check "  and it says v4 is left to look at" 'grep -q "v4 is stopped and has no data disk" "$T/out"'
	else
		check "  and it does not mention a v4 that was never created" '! grep -q "v4 is stopped" "$T/out"'
	fi
done

world convert
# shellcheck disable=SC2086
check "migrate failing in the conversion exits non-zero" '! FAIL_AT=convert run migrate --instance v3 --name v4 $COMMON'
check "  and starts the v3 containers again" '[ -e "$G/failed" ] && grep -qx v3 "$G/compose-up" && serves v3 && [ ! -d "$G/i/v4" ]'

world stuck
: > "$G/unhealthy-v3"
# shellcheck disable=SC2086
check "when v3 cannot be brought back it says what to do by hand" '! FAIL_AT="create v4" run migrate --instance v3 --name v4 $COMMON && grep -q "did not come back on its own" "$T/out" && grep -q "attach-disk v3 --disk v3data" "$T/out"'

# --- rollback --------------------------------------------------------------------------
world rb
# shellcheck disable=SC2086
run migrate --instance v3 --name v4 $COMMON || true
check "rollback succeeds" 'run rollback --instance v4 --to v3 $COMMON && serves v3 && quiet v4'
for step in "detach-disk v4" "add-access-config v3" "attach-disk v3" "start v3"; do
	world "rb-$(echo "$step" | tr ' ' -)"
	# shellcheck disable=SC2086
	run migrate --instance v3 --name v4 $COMMON || true
	rm -f "$G/failed"
	# shellcheck disable=SC2086
	check "rollback failing at '$step' exits non-zero" '! FAIL_AT="$step" run rollback --instance v4 --to v3 $COMMON'
	check "  at that step" '[ -e "$G/failed" ]'
	check "  and v4 serves again" 'serves v4 && grep -q "v4 serves the vault again" "$T/out"'
	check "  and v3 is left stopped with nothing" 'quiet v3'
done

# --- upgrade-os ---------------------------------------------------------------------------
world up
# shellcheck disable=SC2086
run migrate --instance v3 --name v4 $COMMON || true
rm -f "$G/failed"
# shellcheck disable=SC2086
check "upgrade-os failing to create exits non-zero and v4 serves again" '! FAIL_AT="create v4b" run upgrade-os --instance v4 --name v4b $COMMON && [ -e "$G/failed" ] && serves v4 && quiet v4b'
rm -f "$G/failed"
# shellcheck disable=SC2086
echo "bwgc-country-rules=bwgc-block-cn-1 bwgc-block-ru-1" > "$G/i/v4/md"
check "upgrade-os succeeds" 'run upgrade-os --instance v4 --name v4b $COMMON && serves v4b && quiet v4'
check "  and carries vault-settings over unchanged" '[ -s "$G/i/v4b/vs" ] && cmp -s "$G/i/v4/vs" "$G/i/v4b/vs"'
check "  and the new instance names the country block's rules for its weekly check" '[ "$(cat "$G/i/v4b/md")" = "bwgc-country-rules=bwgc-block-cn-1 bwgc-block-ru-1" ]'

# --- country block in VPC firewall rules --------------------------------------------------
Z=$T/zones; mkdir -p "$Z"; export BWGC_CB_URL="file://$Z" BWGC_CB_IMAGE="google/cloud-sdk@$D"
printf '1.0.0.0/24\r\n2.0.0.0/16\r\n' > "$Z/cn-aggregated.zone"
printf '3.0.0.0/8\n' > "$Z/au-aggregated.zone"
awk 'BEGIN { for (i = 0; i < 4500; i++) printf "10.%d.%d.0/24\n", int(i / 256), i % 256 }' > "$Z/ru-aggregated.zone"
world fw
inst v4 RUNNING v3data 203.0.113.7 "bwgc"; echo "TAG='bwgc'" > "$G/i/v4/settings"
F=$G/fw
# shellcheck disable=SC2086
check "countries writes deny rules for HTTPS from those countries" 'run countries --instance v4 $COMMON cn,AU && [ "$(cat "$F/bwgc-block-cn-1.head")" = "INGRESS deny tcp:443 900" ] && [ "$(sed -n 1p "$F/bwgc-block-cn-1")" = sa@p.iam.gserviceaccount.com ] && [ "$(sed -n 2p "$F/bwgc-block-cn-1")" = "1.0.0.0/24,2.0.0.0/16" ] && [ "$(sed -n 2p "$F/bwgc-block-au-1")" = 3.0.0.0/8 ]'
today=$(date -u +%F)
check "  and notes the count and date on each country's first rule, for the weekly check" '[ "$(sed -n 3p "$F/bwgc-block-cn-1")" = "bwgc cn ranges=2 checked=$today changed=$today" ]'
check "  and sets up the weekly job, run by Cloud Scheduler as its own account" '[ "$(sed -n 2p "$G/sched")" = "https://run.googleapis.com/v2/projects/p/locations/us-east1/jobs/bwgc-countries:run" ] && [ "$(sed -n 3p "$G/sched")" = bwgc-countries@p.iam.gserviceaccount.com ] && [ "$(sed -n 2p "$G/job")" = bwgc-countries@p.iam.gserviceaccount.com ] && [ "$(cat "$G/job.invoker")" = "serviceAccount:bwgc-countries@p.iam.gserviceaccount.com roles/run.invoker" ] && [ "$(sed -n 1p "$G/job")" = "google/cloud-sdk@$D" ]'
check "  that alone may change firewall rules, and the vault only read them" 'grep -qx "serviceAccount:bwgc-countries@p.iam.gserviceaccount.com projects/p/roles/bwgcCountryBlock" "$G/pbind" && grep -qx "serviceAccount:sa@p.iam.gserviceaccount.com projects/p/roles/bwgcFirewallReader" "$G/pbind" && [ "$(cat "$G/roles/bwgcFirewallReader")" = compute.firewalls.get ] && [ "$(grep -c . "$G/pbind")" = 2 ]'
check "  both only on rules named bwgc-block-*" '[ "$(sort -u "$G/pbind.cond" | tr "\n" "|")" = "  resource.type != '"'compute.googleapis.com/Firewall'"' || resource.name.startsWith('"'projects/p/global/firewalls/bwgc-block-'"')|expression: >-|title: bwgc-block rules only|" ]'
check "  and the instance names the rules for its weekly check" '[ "$(cat "$G/i/v4/md")" = "bwgc-country-rules=bwgc-block-cn-1 bwgc-block-au-1" ]'
check "  and runs the job once, which works" '! grep -q WARNING "$T/out" && grep -q "the firewall drops HTTPS from cn" "$G/job.log"'
check "  and waits for its account's token when the metadata server is not ready yet" 'rm -f "$G/failed" && FAIL_AT=token gcloud run jobs execute bwgc-countries --region us-east1 && [ -e "$G/failed" ]'
printf '1.0.0.0/24\n2.0.0.0/16\n5.0.0.0/16\n' > "$Z/cn-aggregated.zone"; sed -i "s/changed=[0-9-]*/changed=2000-01-01/" "$F/bwgc-block-au-1"
check "the weekly job takes up a list that moved on" 'gcloud run jobs execute bwgc-countries --region us-east1 && [ "$(sed -n 2p "$F/bwgc-block-cn-1")" = "1.0.0.0/24,2.0.0.0/16,5.0.0.0/16" ] && [ "$(sed -n 3p "$F/bwgc-block-cn-1")" = "bwgc cn ranges=3 checked=$today changed=$today" ]'
check "  and keeps the date of the last change for a list that did not" '[ "$(sed -n 3p "$F/bwgc-block-au-1")" = "bwgc au ranges=1 checked=$today changed=2000-01-01" ]'
printf '0.0.0.0/1\n' > "$Z/cn-aggregated.zone"
check "  but keeps the rules of a list that looks wrong, and says why on them" '! gcloud run jobs execute bwgc-countries --region us-east1 && [ "$(sed -n 2p "$F/bwgc-block-cn-1")" = "1.0.0.0/24,2.0.0.0/16,5.0.0.0/16" ] && [ "$(sed -n 3p "$F/bwgc-block-cn-1")" = "bwgc cn ranges=3 checked=$today changed=$today kept=$today the list for cn covers 50% of all IPv4 addresses" ] && [ -e "$F/bwgc-block-au-1" ]'
printf '1.0.0.0/24\r\n2.0.0.0/16\r\n' > "$Z/cn-aggregated.zone"
# shellcheck disable=SC2086
check "a long list is split over rules of 4000 ranges" 'run countries --instance v4 $COMMON "cn ru" && [ "$(sed -n 2p "$F/bwgc-block-ru-1" | tr , "\n" | wc -l)" = 4000 ] && [ "$(sed -n 2p "$F/bwgc-block-ru-2" | tr , "\n" | wc -l)" = 500 ]'
check "  and a country left out loses its rules" '[ ! -e "$F/bwgc-block-au-1" ] && [ -e "$F/bwgc-block-cn-1" ]'
# shellcheck disable=SC2086
check "countries with no list shows them" 'run countries --instance v4 $COMMON && grep -qx "cn,ru" "$T/out"'
# shellcheck disable=SC2086
check "a code that is not two letters changes nothing" '! run countries --instance v4 $COMMON cn,xyz && [ -e "$F/bwgc-block-ru-2" ]'
# shellcheck disable=SC2086
check "a country whose list cannot be fetched changes nothing" '! run countries --instance v4 $COMMON cn,zz && grep -q "could not fetch" "$T/out" && [ -e "$F/bwgc-block-ru-2" ]'
cp "$Z/ru-aggregated.zone" "$T/ru.keep"; awk 'BEGIN { for (i = 0; i < 2500; i++) printf "11.%d.%d.0/24\n", int(i / 256), i % 256 }' >> "$Z/ru-aggregated.zone"
# shellcheck disable=SC2086
check "a list that grows by more than half is not used" '! run countries --instance v4 $COMMON "cn ru" && grep -q "grew from 4500 to 7000" "$T/out" && [ ! -e "$F/bwgc-block-ru-3" ]'
# shellcheck disable=SC2086
check "  unless asked" 'BWGC_CB_FORCE=1 run countries --instance v4 $COMMON "cn ru" && [ -e "$F/bwgc-block-ru-2" ] && [ "$(sed -n 2p "$F/bwgc-block-ru-2" | tr , "\n" | wc -l)" = 3000 ]'
cp "$T/ru.keep" "$Z/ru-aggregated.zone"; BWGC_CB_FORCE=1 run countries --instance v4 $COMMON "cn ru" || true
printf '0.0.0.0/0\n' > "$Z/xx-aggregated.zone"
# shellcheck disable=SC2086
check "a list that covers half the internet or more is not used" '! run countries --instance v4 $COMMON xx && grep -q "covers 100% of all IPv4" "$T/out" && [ -e "$F/bwgc-block-ru-1" ]'
printf '16.0.0.0/6\n3.0.0.0/8\n' > "$Z/us-aggregated.zone"
# shellcheck disable=SC2086
check "  but a big country's list with a /6, like the US one, is" 'run countries --instance v4 $COMMON us && [ "$(sed -n 2p "$F/bwgc-block-us-1")" = "16.0.0.0/6,3.0.0.0/8" ]'
BWGC_CB_FORCE=1 run countries --instance v4 $COMMON "cn ru" || true
# shellcheck disable=SC2086
check "the block serves one instance: another one is refused" 'inst v4b RUNNING d2 203.0.113.8 "bwgc" && echo "TAG='"'bwgc'"'" > "$G/i/v4b/settings" && echo other@p.iam.gserviceaccount.com > "$G/i/v4b/sa" && ! run countries --instance v4b $COMMON cn && grep -q "one instance per project" "$T/out" && [ "$(sed -n 1p "$F/bwgc-block-cn-1")" = sa@p.iam.gserviceaccount.com ]'
# shellcheck disable=SC2086
check "countries off removes every block rule" 'run countries --instance v4 $COMMON off && [ -z "$(ls "$F")" ]'
check "  and the weekly job, its schedule, its account, both role grants and the instance's rule names" '[ ! -e "$G/job" ] && [ ! -e "$G/sched" ] && ! grep -q . "$G/sas" && ! grep -q . "$G/pbind" && [ ! -e "$G/i/v4/md" ]'
# shellcheck disable=SC2086
check "then another instance may use it" 'run countries --instance v4b $COMMON cn && grep -q other@ "$F/bwgc-block-cn-1"'

world fwmig
echo "CN AU" > "$G/v3-countries"
# shellcheck disable=SC2086
check "migrate carries v3's country block over" 'run migrate --instance v3 --name v4 $COMMON && serves v4 && [ -e "$G/fw/bwgc-block-cn-1" ] && [ -e "$G/fw/bwgc-block-au-1" ]'
# shellcheck disable=SC2086
check "rollback to v3 removes v4's block rules and weekly job" 'run rollback --instance v4 --to v3 $COMMON && serves v3 && [ -z "$(ls "$G/fw")" ] && [ ! -e "$G/job" ] && [ ! -e "$G/sched" ]'
world fwbroken
echo "CN" > "$G/v3-countries"; : > "$G/fw-broken"
# shellcheck disable=SC2086
check "a block that fails to carry over still migrates, with a warning" 'run migrate --instance v3 --name v4 $COMMON && serves v4 && grep -q "did not carry over" "$T/out"'
unset BWGC_CB_URL BWGC_CB_IMAGE
world boot
: > "$G/boot-v3"; : > "$G/i/v3/disk"
# shellcheck disable=SC2086
check "a boot-disk install fails at create, and the copy goes" '! FAIL_AT="create v4" run migrate --instance v3 --name v4 $COMMON && [ ! -e "$G/disks/v4-data" ] && [ "$(st v3 status)" = RUNNING ] && [ -z "$(st v3 disk)" ] && [ "$(st v3 ip)" = 203.0.113.7 ]'
rm -f "$G/failed"
# shellcheck disable=SC2086
check "a boot-disk install migrates onto a new disk with a copy" 'run migrate --instance v3 --name v4 $COMMON && [ "$(st v4 disk)" = v4-data ] && [ "$(st v4 ip)" = 203.0.113.7 ] && [ "$(st v3 status)" = TERMINATED ] && grep -q "as it is now" "$T/out"'
check "  and v4 knows its old instance kept the original" 'grep -q "bwgc-v3-boot-disk=1" "$G/calls"'
# shellcheck disable=SC2086
check "rollback starts the old instance without the copy" 'run rollback --instance v4 --to v3 $COMMON && [ "$(st v3 status)" = RUNNING ] && [ -z "$(st v3 disk)" ] && [ "$(st v3 ip)" = 203.0.113.7 ] && [ -e "$G/disks/v4-data" ]'
world tunnel
: > "$G/v3-tunnel"
# shellcheck disable=SC2086
check "a tunnel install stops a run without prompts, changing nothing" '! run migrate --instance v3 --name v4 $COMMON && grep -q "pass --drop-tunnel" "$T/out" && serves v3 && [ ! -e "$G/convert-flags" ]'
check "  after saying what turning the tunnel off means" 'grep -q "A record to 203.0.113.7, proxy off" "$T/out"'
# shellcheck disable=SC2086
check "  and with --drop-tunnel it migrates" 'run migrate --instance v3 --name v4 $COMMON --drop-tunnel && serves v4 && grep -qx DROP_TUNNEL=1 "$G/convert-flags"'

# --- mail setup ----------------------------------------------------------------------------
mkdir -p "$T/od"; printf '#!/bin/sh\necho " 1000482913"\n' > "$T/od/od"; chmod +x "$T/od/od"
mail() { # mail <answers>: bwgc.sh mail on a terminal
	s=0; ( cd "$G/run" && printf "$1" | PATH="$T/od:$PATH" script -qec "sh '$T/bwgc.sh' mail --instance v4 $COMMON" /dev/null ) > "$T/out" 2>&1 || s=$?
	return "$s"
}
world mail
inst v4 RUNNING v3data 203.0.113.7 "bwgc"; echo "TAG='bwgc'" > "$G/i/v4/settings"; echo "EMAIL='me@example.com'" >> "$G/i/v4/settings"; echo "DOMAIN='vault.example.com'" >> "$G/i/v4/settings"
mkdir -p "$G/sec/bwgc-secrets"; echo "# x" > "$G/sec/bwgc-secrets/1"
check "mail asks for the settings and stops at the right code" 'mail "smtp.example.com\n\n\nme@example.com\np w\n\n\n482913\n" && grep -q "Mail works" "$T/out"'
check "  the password goes to Secret Manager, not the instance" 'grep -qx "SMTP_PASSWORD=p w" "$G/sec/bwgc-secrets/2" && ! grep -q "p w" "$G/i/v4/vs"'
check "  the rest to the vault's settings" '[ "$(grep -E "^(SMTP|ALERT)" "$G/i/v4/vs" | sort | tr "\n" " ")" = "ALERT_EMAIL=me@example.com SMTP_FROM=me@example.com SMTP_HOST=smtp.example.com SMTP_PORT=587 SMTP_SECURITY=starttls SMTP_USERNAME=me@example.com " ]'
check "  which start from the hints, with the vault's domain" 'grep -q "^# Settings of your bitwarden_gcloud v4 vault" "$G/i/v4/vs" && grep -qx DOMAIN=vault.example.com "$G/i/v4/vs"'
check "  and Vaultwarden restarted for the new password" 'grep -qx restart "$G/env-restarts-v4"'
check "  and the code went out through the vault" '[ "$(cat "$G/mail-v4")" = 482913 ]'
check "security off with a login is refused at the prompt" 'mail "smtp.example.com\n25\noff\nme@example.com\nsmtp.example.com\n\n\n\nme@example.com\np w\n\n\n482913\n" && grep -q "would send the login in clear" "$T/out" && grep -q "Mail works" "$T/out"'
check "a wrong code asks again" 'mail "smtp.example.com\n465\n\n\n\nme@example.com\n111111\n482913\n" && grep -q "not the code" "$T/out" && grep -q "Mail works" "$T/out" && grep -qx SMTP_SECURITY=force_tls "$G/i/v4/vs"'
check "  with no user name, none is kept" '! grep -q "^SMTP_USERNAME=" "$G/i/v4/vs" && ! grep -q "^SMTP_PASSWORD=" "$G/sec/bwgc-secrets/$(ls "$G/sec/bwgc-secrets" | grep -v gone | sort -n | tail -1)"'
: > "$G/mail-fails"
check "a send that fails says so and can stop" '! mail "smtp.example.com\n\n\n\n\nme@example.com\nq\n" && grep -q "could not send" "$T/out" && grep -q "Login denied" "$T/out"'
check "mail needs a terminal" '! ( cd "$G/run" && sh "$T/bwgc.sh" mail --instance v4 $COMMON < /dev/null ) > "$T/out" 2>&1 && grep -q "in a terminal" "$T/out"'

check "gcloud accepts every call made here" '"$V4"/tests/gcloud-parse.sh check "$T/calls" > "$T/out" 2>&1'
check "  and every call written in v4" '"$V4"/tests/gcloud-parse.sh audit "$V4"/bwgc.sh "$V4"/host/*.sh "$V4"/tests/gce/*.sh "$V4"/tests/gce/*.md "$V4"/docs/*.md "$V4"/README.md "$V4"/../.github/workflows/v4.yml > "$T/out" 2>&1'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
