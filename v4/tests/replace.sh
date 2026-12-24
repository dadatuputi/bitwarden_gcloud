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
	*tags.items*) cat "$I/$n/tags" ;;
	*labels*) echo "bwgctest=1" ;;
	*status*) cat "$I/$n/status" ;;
	*bwgc-settings*) cat "$I/$n/settings" 2>/dev/null || true ;;
	*serviceAccounts*) echo "sa@p.iam.gserviceaccount.com" ;;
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
			[ ! -s "$G/v3-countries" ] || echo "COUNTRIES $(cat "$G/v3-countries")"; echo CONVERTED ;;
		esac ;;
	*"systemctl is-active vaultwarden bwgc"*)
		failing "health $n" && : > "$G/unhealthy-$n"
		[ -n "$disk" ] && [ ! -e "$G/unhealthy-$n" ] && echo "active active 200" || echo "inactive inactive" ;;
	*"healthy vaultwarden && healthy bwgc"*|*"curl -sf -o /dev/null http://localhost:80/alive"*)
		[ -n "$disk" ] && [ ! -e "$G/unhealthy-$n" ] ;;
	*"compose.sh up"*) echo "$n" >> "$G/compose-up" ;;
	*"s/^COUNTRIES=//p"*) cat "$G/countries" 2>/dev/null || true ;;
	*firewall-ranges*) cat > "$I/$n/firewall-ranges" ;;
	*bwgc.digest*) echo "ghcr.io/x/y@sha256:1111111111111111111111111111111111111111111111111111111111111111" ;;
	"sudo cat "*) echo archive ;;
	*) echo "fake gcloud: unknown command for $n: $c" >&2; exit 1 ;;
	esac ;;
"compute firewall-rules describe") case "$4" in *-block-*) [ -e "$G/fw/$4" ] ;; esac ;;
"compute firewall-rules create")
	mkdir -p "$G/fw"
	printf '%s %s %s %s\n' "$(arg --action "$@")" "$(arg --rules "$@")" "$(arg --priority "$@")" "$(arg --target-tags "$@")" > "$G/fw/$4"
	arg --source-ranges "$@" | tr , '\n' >> "$G/fw/$4" ;;
"compute firewall-rules update") head -1 "$G/fw/$4" > "$G/fw.x"; arg --source-ranges "$@" | tr , '\n' >> "$G/fw.x"; mv "$G/fw.x" "$G/fw/$4" ;;
"compute firewall-rules list") ls "$G/fw" 2>/dev/null || true ;;
"compute firewall-rules delete") rm -f "$G/fw/$4" ;;
"iam service-accounts describe"|"storage buckets describe") exit 0 ;;
"storage buckets add-iam-policy-binding") exit 0 ;;
*) echo "fake gcloud: unhandled: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/gcloud"
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
for u; do :; done
c=${u##*/}; c=${c%%-*}
n=$(cat "$G/zone-$c" 2>/dev/null || echo 0)
[ "$n" -gt 0 ] || exit 22
i=0; while [ "$i" -lt "$n" ]; do echo "10.$((i / 256)).$((i % 256)).0/24"; i=$((i + 1)); done
EOF
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" BWGC_WAIT_SLEEP=0 BWGC_WAIT_TRIES=3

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

# --- country block in Google's firewall ---------------------------------------------------
world fw
inst v4 RUNNING v3data 203.0.113.7 "bwgc"; echo "TAG='bwgc'" > "$G/i/v4/settings"
echo 9000 > "$G/zone-cn"; echo 10 > "$G/zone-au"
echo "CN, au" > "$G/countries"
rule() { sed -n 1p "$G/fw/$1" 2>/dev/null; }
size() { echo $(( $(wc -l < "$G/fw/$1") - 1 )); }
rules() { ls "$G/fw" 2>/dev/null | tr '\n' ' '; }
# shellcheck disable=SC2086
check "env --bwgc set COUNTRIES writes deny rules" 'run env --instance v4 --bwgc $COMMON set COUNTRIES=CN,au && [ "$(rules)" = "bwgc-block-au-1 bwgc-block-cn-1 bwgc-block-cn-2 bwgc-block-cn-3 " ]'
check "  that deny HTTPS only, ahead of the allow rule, on the vault's tag" '[ "$(rule bwgc-block-cn-1)" = "deny tcp:443 900 bwgc" ]'
check "  at most 4000 ranges a rule, every range once" '[ "$(size bwgc-block-cn-1)" = 4000 ] && [ "$(size bwgc-block-cn-3)" = 1000 ] && [ "$(cat "$G"/fw/bwgc-block-cn-* | grep -c /)" = 9000 ]'
check "  and tells the instance what it blocks" '[ "$(head -1 "$G/i/v4/firewall-ranges")" = "# countries: cn au" ] && [ "$(grep -c / "$G/i/v4/firewall-ranges")" = 9010 ]'
echo 3000 > "$G/zone-cn"; echo cn > "$G/countries"
# shellcheck disable=SC2086
check "fewer ranges and countries remove the rules no longer needed" 'run env --instance v4 --bwgc $COMMON set COUNTRIES=cn && [ "$(rules)" = "bwgc-block-cn-1 " ] && [ "$(size bwgc-block-cn-1)" = 3000 ]'
: > "$G/countries"
# shellcheck disable=SC2086
check "unset COUNTRIES removes them all" 'run env --instance v4 --bwgc $COMMON unset COUNTRIES && [ -z "$(rules)" ] && [ "$(cat "$G/i/v4/firewall-ranges")" = "# countries: " ]'
echo xx > "$G/countries"
# shellcheck disable=SC2086
check "a country with no list fails and changes no rule" '! run env --instance v4 --bwgc $COMMON set COUNTRIES=xx && [ -z "$(rules)" ] && grep -q "could not fetch" "$T/out"'
# shellcheck disable=SC2086
check "env on Vaultwarden leaves the firewall alone" 'run env --instance v4 $COMMON set COUNTRIES=cn && [ -z "$(rules)" ]'

world fwmig
echo 20 > "$G/zone-cn"; echo cn > "$G/v3-countries"; echo cn > "$G/countries"
# shellcheck disable=SC2086
check "migrate carries the country block into the firewall" 'run migrate --instance v3 --name v4 $COMMON && [ "$(size bwgc-block-cn-1)" = 20 ] && serves v4'
world fwmigbad
echo cn > "$G/v3-countries"; echo cn > "$G/countries"
# shellcheck disable=SC2086
check "  and a failed firewall step still finishes the migration with a warning" 'run migrate --instance v3 --name v4 $COMMON && serves v4 && grep -q "WARNING: the firewall country block failed" "$T/out"'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
