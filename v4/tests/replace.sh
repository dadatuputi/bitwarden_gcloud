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
	*serviceAccounts*) cat "$I/$n/sa" 2>/dev/null || echo "sa@p.iam.gserviceaccount.com" ;;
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
	m=$(arg --metadata-from-file "$@"); cp "${m##*bwgc-settings=}" "$I/$n/settings" ;;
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
		*V3CONVERT_MARK*|*ALREADY_CONVERTED*)
			failing convert && { echo "tar: write error"; exit 1; }
			printf 'BACKUP /mnt/disks/bwgc/backups/v3-before-v4-x.tar.gz\nDOMAIN vault.example.com\nEMAIL me@example.com\n'
			echo "SECRETS $(printf 'ADMIN_TOKEN=tok\nSMTP_PASSWORD=p w\n' | base64 | tr -d '\n')"
			[ ! -s "$G/v3-countries" ] || echo "COUNTRIES $(cat "$G/v3-countries")"; echo CONVERTED ;;
		*'systemctl restart "$TARGET.service"'*)
			printf '%s\n' "$in" | sed -n 's/^OP=//p' >> "$G/env-ops-$n"
			printf '%s\n' "$in" | sed -n 's/^ARGS=//p' | base64 -d >> "$G/env-$n" ;;
		esac ;;
	*mail_test*) [ ! -e "$G/mail-fails" ] || { echo "curl: (67) Login denied" >&2; exit 1; }; echo "${c##*mail_test }" | tr -dc 0-9 > "$G/mail-$n" ;;
	*"systemctl is-active vaultwarden bwgc"*)
		failing "health $n" && : > "$G/unhealthy-$n"
		[ -n "$disk" ] && [ ! -e "$G/unhealthy-$n" ] && echo "active active 200" || echo "inactive inactive" ;;
	*"healthy vaultwarden && healthy bwgc"*|*"curl -sf -o /dev/null http://localhost:80/alive"*)
		[ -n "$disk" ] && [ ! -e "$G/unhealthy-$n" ] ;;
	*"compose.sh up"*) echo "$n" >> "$G/compose-up" ;;
	*firewall-ranges*) cat > "$G/fw-ranges-$n" ;;
	*bwgc.digest*) echo "ghcr.io/x/y@sha256:1111111111111111111111111111111111111111111111111111111111111111" ;;
	"sudo cat "*) echo archive ;;
	*) echo "fake gcloud: unknown command for $n: $c" >&2; exit 1 ;;
	esac ;;
"compute firewall-rules describe") case "$4" in *-block-*) [ -e "$G/fw/$4" ] ;; *) exit 0 ;; esac ;;
"compute firewall-rules create"|"compute firewall-rules update")
	case "$4" in *-block-*) ;; *) exit 0 ;; esac
	[ ! -e "$G/fw-broken" ] || exit 1; mkdir -p "$G/fw"
	[ "$3" = update ] || printf '%s %s %s %s\n' "$(arg --direction "$@")" "$(arg --action "$@")" "$(arg --rules "$@")" "$(arg --priority "$@")" > "$G/fw/$4.head"
	printf '%s\n%s\n' "$(arg --target-service-accounts "$@")" "$(arg --source-ranges "$@")" > "$G/fw/$4" ;;
"compute firewall-rules delete") rm -f "$G/fw/$4" "$G/fw/$4.head" ;;
"compute firewall-rules list")
	re=$(arg --filter "$@"); re=${re#name~}
	for f in "$G"/fw/*; do
		case "$f" in *.head|*'*') continue ;; esac
		basename "$f" | grep -q -- "$re" || continue
		case "$(arg --format "$@")" in
		*targetServiceAccounts*) sed -n 1p "$f" ;;
		*sourceRanges*) sed -n 2p "$f" ;;
		*) basename "$f" ;;
		esac
	done ;;
"services list "*) echo secretmanager.googleapis.com ;;
"secrets describe "*) [ -d "$G/sec/$3" ] ;;
"secrets create "*) mkdir -p "$G/sec/$3"; cat > "$G/sec/$3/1" ;;
"secrets add-iam-policy-binding "*) arg --member "$@" > "$G/sec/$3.reader" ;;
"secrets versions access") s=$G/sec/$(arg --secret "$@"); cat "$s/$(ls "$s" | grep -vx '.*\.gone' | sort -n | tail -1)" ;;
"secrets versions add") s=$G/sec/$4; failing "secret add" && exit 1; n=$(ls "$s" | grep -c .); cat > "$s/$((n + 1))" ;;
"secrets versions list") ls "$G/sec/$4" | grep -vx '.*\.gone' | sort -rn ;;
"secrets versions destroy") s=$G/sec/$(arg --secret "$@"); mv "$s/$4" "$s/$4.gone" ;;
"iam service-accounts describe"|"storage buckets describe") exit 0 ;;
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
cp "$V4/lib-cloud-config.sh" "$V4/release.env" "$T/"; cp -r "$V4/host" "$T/"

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
check "  and not in the instance's settings" '! grep -q "tok\|p w" "$G/i/v4/settings"'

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
check "upgrade-os succeeds" 'run upgrade-os --instance v4 --name v4b $COMMON && serves v4b && quiet v4'

# --- country block in VPC firewall rules --------------------------------------------------
Z=$T/zones; mkdir -p "$Z"; export BWGC_CB_URL="file://$Z"
printf '1.0.0.0/24\r\n2.0.0.0/16\r\n' > "$Z/cn-aggregated.zone"
printf '3.0.0.0/8\n' > "$Z/au-aggregated.zone"
awk 'BEGIN { for (i = 0; i < 4500; i++) printf "10.%d.%d.0/24\n", int(i / 256), i % 256 }' > "$Z/ru-aggregated.zone"
world fw
inst v4 RUNNING v3data 203.0.113.7 "bwgc"; echo "TAG='bwgc'" > "$G/i/v4/settings"
F=$G/fw
# shellcheck disable=SC2086
check "countries writes deny rules for HTTPS from those countries" 'run countries --instance v4 $COMMON cn,AU && [ "$(cat "$F/bwgc-block-cn-1.head")" = "INGRESS deny tcp:443 900" ] && [ "$(sed -n 1p "$F/bwgc-block-cn-1")" = sa@p.iam.gserviceaccount.com ] && [ "$(sed -n 2p "$F/bwgc-block-cn-1")" = "1.0.0.0/24,2.0.0.0/16" ] && [ "$(sed -n 2p "$F/bwgc-block-au-1")" = 3.0.0.0/8 ]'
check "  and records the ranges on the instance for the weekly check" '[ "$(sed -n 1p "$G/fw-ranges-v4")" = "# countries: cn au" ] && [ "$(wc -l < "$G/fw-ranges-v4")" = 4 ]'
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
check "a list with a range wider than /8 is not used" '! run countries --instance v4 $COMMON xx && grep -q "wider than /8" "$T/out" && [ -e "$F/bwgc-block-ru-1" ]'
# shellcheck disable=SC2086
check "the block serves one instance: another one is refused" 'inst v4b RUNNING d2 203.0.113.8 "bwgc" && echo "TAG='"'bwgc'"'" > "$G/i/v4b/settings" && echo other@p.iam.gserviceaccount.com > "$G/i/v4b/sa" && ! run countries --instance v4b $COMMON cn && grep -q "one instance per project" "$T/out" && [ "$(sed -n 1p "$F/bwgc-block-cn-1")" = sa@p.iam.gserviceaccount.com ]'
# shellcheck disable=SC2086
check "countries off removes every block rule" 'run countries --instance v4 $COMMON off && [ -z "$(ls "$F")" ] && [ "$(cat "$G/fw-ranges-v4")" = "# countries: " ]'
# shellcheck disable=SC2086
check "then another instance may use it" 'run countries --instance v4b $COMMON cn && grep -q other@ "$F/bwgc-block-cn-1"'

world fwmig
echo "CN AU" > "$G/v3-countries"
# shellcheck disable=SC2086
check "migrate carries v3's country block over" 'run migrate --instance v3 --name v4 $COMMON && serves v4 && [ -e "$G/fw/bwgc-block-cn-1" ] && [ -e "$G/fw/bwgc-block-au-1" ]'
# shellcheck disable=SC2086
check "rollback to v3 removes v4's block rules" 'run rollback --instance v4 --to v3 $COMMON && serves v3 && [ -z "$(ls "$G/fw")" ]'
world fwbroken
echo "CN" > "$G/v3-countries"; : > "$G/fw-broken"
# shellcheck disable=SC2086
check "a block that fails to carry over still migrates, with a warning" 'run migrate --instance v3 --name v4 $COMMON && serves v4 && grep -q "did not carry over" "$T/out"'
unset BWGC_CB_URL

# --- mail setup ----------------------------------------------------------------------------
mkdir -p "$T/od"; printf '#!/bin/sh\necho " 1000482913"\n' > "$T/od/od"; chmod +x "$T/od/od"
mail() { # mail <answers>: bwgc.sh mail on a terminal
	s=0; ( cd "$G/run" && printf "$1" | PATH="$T/od:$PATH" script -qec "sh '$T/bwgc.sh' mail --instance v4 $COMMON" /dev/null ) > "$T/out" 2>&1 || s=$?
	return "$s"
}
world mail
inst v4 RUNNING v3data 203.0.113.7 "bwgc"; echo "TAG='bwgc'" > "$G/i/v4/settings"; echo "EMAIL='me@example.com'" >> "$G/i/v4/settings"
mkdir -p "$G/sec/bwgc-secrets"; echo "# x" > "$G/sec/bwgc-secrets/1"
check "mail asks for the settings and stops at the right code" 'mail "smtp.example.com\n\n\nme@example.com\np w\n\n\n482913\n" && grep -q "Mail works" "$T/out"'
check "  the password goes to Secret Manager, not the instance" 'grep -qx "SMTP_PASSWORD=p w" "$G/sec/bwgc-secrets/2" && ! grep -q "p w" "$G/env-v4"'
check "  the rest to the vault's settings" '[ "$(sort "$G/env-v4" | tr "\n" " ")" = "ALERT_EMAIL=me@example.com SMTP_FROM=me@example.com SMTP_HOST=smtp.example.com SMTP_PORT=587 SMTP_SECURITY=starttls SMTP_USERNAME=me@example.com " ]'
check "  and the code went out through the vault" '[ "$(cat "$G/mail-v4")" = 482913 ]'
check "security off with a login is refused at the prompt" 'mail "smtp.example.com\n25\noff\nme@example.com\nsmtp.example.com\n\n\n\nme@example.com\np w\n\n\n482913\n" && grep -q "would send the login in clear" "$T/out" && grep -q "Mail works" "$T/out"'
check "a wrong code asks again" 'mail "smtp.example.com\n465\n\n\n\nme@example.com\n111111\n482913\n" && grep -q "not the code" "$T/out" && grep -q "Mail works" "$T/out" && grep -qx SMTP_SECURITY=force_tls "$G/env-v4"'
check "  with no user name, none is kept" 'grep -qx unset "$G/env-ops-v4" && ! grep -q "^SMTP_PASSWORD=" "$G/sec/bwgc-secrets/$(ls "$G/sec/bwgc-secrets" | grep -v gone | sort -n | tail -1)"'
: > "$G/mail-fails"
check "a send that fails says so and can stop" '! mail "smtp.example.com\n\n\n\n\nme@example.com\nq\n" && grep -q "could not send" "$T/out" && grep -q "Login denied" "$T/out"'
check "mail needs a terminal" '! ( cd "$G/run" && sh "$T/bwgc.sh" mail --instance v4 $COMMON < /dev/null ) > "$T/out" 2>&1 && grep -q "in a terminal" "$T/out"'

check "gcloud accepts every call made here" '"$V4"/tests/gcloud-parse.sh check "$T/calls" > "$T/out" 2>&1'
check "  and every call written in v4" '"$V4"/tests/gcloud-parse.sh audit "$V4"/bwgc.sh "$V4"/host/*.sh "$V4"/tests/gce/*.sh "$V4"/tests/gce/*.md "$V4"/docs/*.md "$V4"/README.md "$V4"/../.github/workflows/v4.yml > "$T/out" 2>&1'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
