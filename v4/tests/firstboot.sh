#!/bin/sh
# Runs the host scripts exactly as the cloud-config ships them, on an empty
# data disk, with docker, systemctl and the other host commands as shims.
set -eu
V4=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'chmod -R u+w "$T"; rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [ ! -s "$T/out" ] || sed 's/^/     /' "$T/out" | tail -15; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

R=ghcr.io/dadatuputi/bitwarden_gcloud
VR=ghcr.io/dani-garcia/vaultwarden
d() { printf '%s@sha256:%064d' "$1" "$2"; }
B1=$(d $R 1) B2=$(d $R 2) V1=$(d $VR 1) V2=$(d $VR 2)

"$V4/bwgc.sh" print-cloud-config --domain vault.example.com --email me@example.com \
	--image "$R:4" --image-digest "$B1" --vaultwarden-image "$VR:latest-alpine" > "$T/cc.yaml"
mkdir -p "$T/lib" "$T/bin"
python3 - "$T/cc.yaml" "$T/lib" <<'EOF'
import sys, yaml, os
d = yaml.safe_load(open(sys.argv[1]))
for f in d["write_files"]:
    if f["path"].startswith("/var/lib/bwgc/"):
        open(os.path.join(sys.argv[2], os.path.basename(f["path"])), "w").write(f["content"])
EOF
for f in "$T"/lib/*; do sed -i "s#/var/lib/bwgc/#$T/lib/#g" "$f"; done

# --- shims -----------------------------------------------------------------------
cat > "$T/bin/docker" <<'EOF'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$FB/calls"
for a; do [ -n "$a" ] || { echo "docker: empty argument" >&2; exit 125; }; done
case "$1" in
network)
	case "$2" in
	inspect) [ -e "$FB/net" ] ;;
	create) mkdir "$FB/net" 2>/dev/null || { echo "network with name bwgc already exists" >&2; exit 1; } ;;
	esac ;;
pull) [ ! -e "$FB/pull-fails" ] ;;
image) cat "$FB/tag-$(printf '%s' "$3" | tr '/:' '__')" ;;
exec)
	case "$*" in
	*"/vaultwarden backup") [ ! -e "$FB/backup-fails" ] && : > "$MNT/data/db_20261224_000000.sqlite3" ;;
	*" curl "*) [ "$(cat "$FB/health")" = ok ] && [ ! -e "$FB/vw-down" ] ;;
	esac ;;
run)
	shift; cmd=
	while [ $# -gt 0 ]; do
		case "$1" in *@sha256:*) shift; cmd="$*"; break ;; --env-file) cat "$2" > "$FB/envfile"; cat "$2" >> "$FB/envfiles" ;; -v) case "$2" in *:/fw:ro) cat "${2%%:*}" > "$FB/fw"; ls -l "${2%%:*}" | cut -c1-10 > "$FB/fw-mode" ;; esac ;; esac
		shift
	done
	case "$cmd" in
	"") ;;
	"bwgc verify-"*) [ ! -e "$FB/verify-fails" ] ;;
	"verify "*) [ ! -e "$FB/initial-fails" ] ;;
	"bwgc backup") echo x > "$MNT/backups/bwgc-20261224.tar.gz"; echo bwgc-20261224.tar.gz ;;
	"bwgc check") echo "all checks passed" ;;
	"bwgc mail-test "*) echo "sent ${cmd#bwgc mail-test }" ;;
	*) echo "docker shim: unknown job $cmd" >&2; exit 1 ;;
	esac ;;
esac
EOF
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
*--resolve*) [ "$(cat "$FB/health")" = ok ] && printf 200 || printf 502 ;;
*service-accounts/default/token*) [ ! -e "$FB/sm-down" ] && echo '{"access_token": "ya29.x", "expires_in": 3599}' ;;
*project/project-id*) echo p ;;
*secretmanager.googleapis.com*/bwgc-secrets/versions/latest:access*)
	[ ! -e "$FB/sm-down" ] || exit 22
	printf '{\n  "name": "x",\n  "payload": {\n    "data": "%s"\n  }\n}\n' "$(printf '# a comment\nSMTP_PASSWORD=s3 cret\nADMIN_TOKEN=t=x' | base64 | tr -d '\n')" ;;
*instance/attributes/bwgc-country-rules*)
	if [ -e "$FB/md-down" ]; then printf '\n000'; elif [ -e "$FB/fw-rules" ]; then printf 'bwgc-block-cn-1 bwgc-block-ru-1 \n200'; else printf 'not found\n404'; fi ;;
*compute.googleapis.com/compute/v1/projects/p/global/firewalls/bwgc-block-cn-1?fields=description*)
	printf '{\n  "description": "%s"\n}\n' "$(cat "$FB/fw-rules")" ;;
*compute.googleapis.com/compute/v1/projects/p/global/firewalls/*) exit 22 ;;
*instance/attributes/vault-settings*)
	o=; while [ $# -gt 0 ]; do [ "$1" != -o ] || o=$2; shift; done
	if [ -e "$FB/md-down" ]; then printf 000; exit 7
	elif [ -e "$FB/vs" ]; then cat "$FB/vs" > "$o"; printf 200
	else printf 'not found' > "$o"; printf 404; fi ;;
*access-configs/0/external-ip*) [ -e "$FB/extip" ] && cat "$FB/extip" || exit 22 ;;
*metadata*) exit 22 ;;
*) exit 7 ;;
esac
EOF
cat > "$T/bin/getent" <<'EOF'
#!/bin/sh
[ -e "$FB/dns-$2" ] && printf '%s STREAM %s\n' "$(cat "$FB/dns-$2")" "$2"
EOF
cat > "$T/bin/find" <<'EOF'
#!/bin/sh
case " $* " in *" -uid "*) exit 0 ;; esac
exec /usr/bin/find "$@"
EOF
cat > "$T/bin/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\n' "\$*" >> "\$FB/calls"
[ "\$1:\$2" != restart:vaultwarden.service ] || rm -f "\$FB/vw-down"
if [ "\$*" = "is-active update-engine" ]; then [ ! -e "\$FB/ue-down" ] || { echo inactive; exit 3; }; echo active; exit 0; fi
case "\$1:\$2" in
start:vaultwarden.service|restart:vaultwarden.service|start:bwgc.service|restart:bwgc.service)
	sh "$T/lib/run.sh" pre "\${2%.service}" >> "\$FB/pre.log" 2>&1 ;;
esac
EOF
printf '#!/bin/sh\necho 1000\n' > "$T/bin/stat"
printf '#!/bin/sh\n[ ! -e "$FB/cp-fails" ] || exit 1\nexec /bin/cp "$@"\n' > "$T/bin/cp"
for c in mountpoint chown sleep; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
chmod +x "$T"/bin/*
PATH=$T/bin:$PATH
export PATH

# new_disk <name> [config edits...]: an empty disk and its own config and fake state.
new_disk() {
	n=$1; shift
	MNT=$T/$n/disk FB=$T/$n/fb BWGC_CONFIG=$T/$n/config BWGC_RUN=$T/$n/run
	export MNT FB BWGC_CONFIG BWGC_RUN
	mkdir -p "$MNT" "$FB" "$BWGC_RUN"
	sed "s#^MOUNT=.*#MOUNT='$MNT'#" "$T/lib/config" > "$BWGC_CONFIG"
	for e; do printf '%s\n' "$e" >> "$BWGC_CONFIG"; done
	echo ok > "$FB/health"
	sed 's/^DOMAIN=$/DOMAIN=vault.example.com/; s/^EMAIL=$/EMAIL=me@example.com/' "$V4/vault-settings.env" > "$FB/vs"
	tag "$R:4" "$B1"; tag "$VR:latest-alpine" "$V1"
}
tag() { printf '%s\n' "$2" > "$FB/tag-$(printf '%s' "$1" | tr '/:' '__')"; }
host() { sh "$T/lib/$1" "$2" "$3" > "$T/out" 2>&1; }
run_() { f=$1; shift; s=0; sh "$T/lib/$f" "$@" > "$T/out" 2>&1 || s=$?; return "$s"; }
st() { cat "$MNT/state/$1" 2>/dev/null || true; }
called() { grep -q -- "$1" "$FB/calls"; }

# --- a new disk, both units starting at once -------------------------------------
new_disk fresh "VW_INITIAL='$V1'"
s1=0; s2=0
sh "$T/lib/run.sh" pre bwgc > "$T/pre-bwgc" 2>&1 & p1=$!
sh "$T/lib/run.sh" pre vaultwarden > "$T/pre-vw" 2>&1 & p2=$!
wait "$p1" || s1=$?; wait "$p2" || s2=$?
cat "$T/pre-bwgc" "$T/pre-vw" > "$T/out"
check "run.sh pre bwgc succeeds on an empty disk" '[ "$s1" = 0 ]'
check "run.sh pre vaultwarden succeeds at the same time" '[ "$s2" = 0 ]'
check "bwgc is pinned to the install digest" '[ "$(st bwgc.digest)" = "$B1" ]'
check "vaultwarden is pinned to the install digest" '[ "$(st vaultwarden.digest)" = "$V1" ]'
check "the install digest of vaultwarden was verified" 'called "bwgc verify-vaultwarden $V1"'
check "the vault-settings metadata is in use" 'cmp -s "$FB/vs" "$BWGC_RUN/bwgc-settings.env"'
check "run.sh start bwgc runs the pinned digest" 'host run.sh start bwgc && called "docker run --rm --name bwgc .* $B1\$"'
check "  with the domain and e-mail from vault-settings, and no empty ACME_CA" '[ "$(cat "$FB/envfile")" = "$(printf "DOMAIN=vault.example.com\nEMAIL=me@example.com")" ]'
check "run.sh start vaultwarden runs the pinned digest" 'host run.sh start vaultwarden && called "docker run --rm --name vaultwarden .* $V1\$"'
check "  with Vaultwarden's settings and its https domain, not Caddy's" 'grep -qx SIGNUPS_ALLOWED=true "$FB/envfile" && grep -qx DOMAIN=https://vault.example.com "$FB/envfile" && [ "$(grep -c "^DOMAIN=" "$FB/envfile")" = 1 ] && ! grep -q "^EMAIL=" "$FB/envfile"'
check "pre again (a restart) succeeds" 'host run.sh pre bwgc && host run.sh pre vaultwarden'
S=$BWGC_RUN/bwgc-secrets
check "pre vaultwarden puts each secret in its own file in memory" '[ "$(cat "$S/SMTP_PASSWORD")" = "s3 cret" ] && [ "$(cat "$S/ADMIN_TOKEN")" = t=x ] && [ "$(ls "$S" | wc -l)" = 2 ] && [ "$(/usr/bin/stat -c %a "$S" "$S/ADMIN_TOKEN" | tr "\n" " ")" = "500 400 " ] && ! grep -rq s3 "$MNT"'
: > "$FB/calls"
check "  and vaultwarden reads them as files, with no value on its command line" 'host run.sh start vaultwarden && called "docker run .*-e ADMIN_TOKEN_FILE=/run/secrets/ADMIN_TOKEN -e SMTP_PASSWORD_FILE=/run/secrets/SMTP_PASSWORD -v $S:/run/secrets:ro" && ! grep -q "s3 cret\|t=x" "$FB/calls"'
touch "$FB/sm-down"
check "a restart while Secret Manager is out of reach uses this boot's copy" 'host run.sh pre vaultwarden && grep -q "read earlier this boot" "$T/out" && [ -f "$S/SMTP_PASSWORD" ]'
chmod -R u+w "$S"; rm -rf "$S" "$BWGC_RUN/bwgc-secrets.fails"
check "with no copy yet, vaultwarden does not start" '! host run.sh pre vaultwarden && grep -q "no secrets yet" "$T/out" && [ ! -e "$S" ]'
check "  and the next try waits longer" '[ "$(cat "$BWGC_RUN/bwgc-secrets.fails")" = 1 ]'
rm -f "$FB/sm-down"
check "  and it starts once Secret Manager answers" 'host run.sh pre vaultwarden && [ -f "$S/SMTP_PASSWORD" ] && [ ! -e "$BWGC_RUN/bwgc-secrets.fails" ]'
: > "$FB/calls"
check "the mail test sends the code with the vault's mail settings" 'sh -c ". \"$T/lib/lib.sh\"; mail_test 482913" > "$T/out" 2>&1 && grep -qx "sent 482913" "$T/out" && grep -qx "SMTP_PASSWORD_FILE=/run/secrets/SMTP_PASSWORD" "$FB/envfile" && called "$S/SMTP_PASSWORD:/run/secrets/SMTP_PASSWORD:ro" && ! grep -q "ADMIN\|s3 cret" "$FB/envfile"'

# --- vault-settings edited in the console ------------------------------------------
U=$BWGC_RUN/bwgc-settings.env
check "settings Vaultwarden is healthy with become the last good ones" 'host run.sh started vaultwarden && cmp -s "$U" "$MNT/state/settings.good"'
echo bad > "$FB/health"; cp "$U" "$T/u0"; echo LOG_LEVEL=x >> "$U"
check "  and not while it is unhealthy" 'host run.sh started vaultwarden && cmp -s "$T/u0" "$MNT/state/settings.good"'
echo ok > "$FB/health"; cp "$T/u0" "$U"
sed -i 's/^DOMAIN=.*/DOMAIN=new.example.com/; s/^LOG_LEVEL=.*/LOG_LEVEL=info/' "$FB/vs"
echo 203.0.113.9 > "$FB/extip"; echo 198.51.100.1 > "$FB/dns-new.example.com"
check "a new domain whose A record points elsewhere is held back" 'host run.sh pre vaultwarden && cmp -s "$U" "$T/u0" && grep -q "does not point at this vault" "$MNT/state/settings.problem" && [ "$(cat "$MNT/state/settings.dns")" = new.example.com ]'
echo 203.0.113.9 > "$FB/dns-new.example.com"
check "a new domain reaches both containers" 'host run.sh pre vaultwarden && host run.sh start vaultwarden && grep -qx DOMAIN=https://new.example.com "$FB/envfile" && host run.sh start bwgc && grep -qx DOMAIN=new.example.com "$FB/envfile"'
check "  and the host's own checks" '[ "$(sh -c ". \"$T/lib/lib.sh\"; echo \$DOMAIN")" = new.example.com ]'
cp "$FB/vs" "$T/vs-good"; host run.sh started vaultwarden
printf 'SMTP_PASSWORD=hunter2\nnot a setting\n' >> "$FB/vs"
check "a wrong line keeps the last good settings" 'host run.sh pre vaultwarden && cmp -s "$U" "$T/vs-good"'
check "  and records each problem by line, never the value" 'grep -q "SMTP_PASSWORD belongs in Secret Manager" "$MNT/state/settings.problem" && grep -q "not KEY=value" "$MNT/state/settings.problem" && ! grep -rq hunter2 "$MNT" "$T/out"'
check "  which the weekly check reports" 'run_ check.sh && called "SETTINGS_PROBLEM=line [0-9]*: SMTP_PASSWORD belongs in Secret Manager;line"'
cp "$T/vs-good" "$FB/vs"; echo "SMTP_HOST=smtp.example.com" >> "$FB/vs"
check "settings that pass the check are used" 'host run.sh pre vaultwarden && cmp -s "$U" "$FB/vs" && [ ! -e "$MNT/state/settings.problem" ]'
check "  until Vaultwarden refuses them (exit 12)" 'EXIT_STATUS=12 host run.sh post vaultwarden && host run.sh pre vaultwarden && cmp -s "$U" "$T/vs-good" && grep -q "would not start" "$MNT/state/settings.problem"'
check "  and they are not tried again" 'host run.sh pre vaultwarden && cmp -s "$U" "$T/vs-good"'
echo "SMTP_FROM=v@example.com" >> "$FB/vs"
check "a fixed version is used and clears the problem" 'host run.sh pre vaultwarden && cmp -s "$U" "$FB/vs" && [ ! -e "$MNT/state/settings.problem" ]'
touch "$FB/md-down"
check "the metadata server out of reach keeps the settings in use" 'host run.sh pre vaultwarden && cmp -s "$U" "$FB/vs"'
rm -f "$U"
check "  or, after a reboot, the last good ones" 'host run.sh pre vaultwarden && cmp -s "$U" "$T/vs-good"'
rm -f "$U" "$MNT/state/settings.good"
check "  and with neither, Vaultwarden waits" '! host run.sh pre vaultwarden && grep -q "could not read vault-settings" "$T/out"'
rm -f "$FB/md-down" "$FB/vs"
check "with no vault-settings, the install's domain and Vaultwarden's defaults" 'host run.sh pre vaultwarden && [ ! -s "$U" ] && host run.sh start vaultwarden && [ "$(cat "$FB/envfile")" = DOMAIN=https://vault.example.com ]'
cp "$T/vs-good" "$FB/vs"; host run.sh pre vaultwarden

check "update.sh with nothing new succeeds" 'run_ update.sh'
check "it stamps last-update-ok" '[ -n "$(st last-update-ok)" ]'
check "backup.sh succeeds on the first day" 'run_ backup.sh'
check "it stamps last-backup-ok" '[ -n "$(st last-backup-ok)" ] && [ -s "$MNT/backups/bwgc-20261224.tar.gz" ]'
check "it leaves no snapshot behind" '! ls "$MNT/data"/db_*.sqlite3 >/dev/null 2>&1'
check "check.sh succeeds on a new disk" 'run_ check.sh && grep -q "all checks passed" "$T/out" && [ ! -s "$FB/fw" ]'
check "  with the mail password from Secret Manager as a file, and no other secret" 'grep -qx "SMTP_PASSWORD_FILE=/run/secrets/SMTP_PASSWORD" "$FB/envfile" && called "/run/secrets/SMTP_PASSWORD:ro" && ! grep -q "ADMIN\|s3 cret" "$FB/envfile"'
echo "bwgc cn ranges=5515 checked=2026-12-20 changed=2026-12-13" > "$FB/fw-rules"
check "  and it hands the check the status line of each blocked country, read from the rules the instance names" 'run_ check.sh && [ "$(cat "$FB/fw")" = "bwgc cn ranges=5515 checked=2026-12-20 changed=2026-12-13
bwgc ru unreadable" ]'
check "  in a file the check's user (1000, not root) can read" '[ "$(cat "$FB/fw-mode")" = -rw-r--r-- ]'
: > "$FB/md-down"
check "  and says so when it cannot read which rules the instance names" 'run_ check.sh && [ "$(cat "$FB/fw")" = "bwgc ? unreadable" ]'
rm -f "$FB/fw-rules" "$FB/md-down"
printf '{\n  "signups_allowed": false,\n  "admin_token": "x"\n}\n' > "$MNT/data/config.json"
check "the check takes the sign-up setting from the admin page, not the vault's other settings" 'run_ check.sh && [ "$(tail -1 "$FB/envfile")" = SIGNUPS_ALLOWED=false ] && ! grep -q admin_token "$FB/envfile"'
touch "$FB/ue-down"; : > "$FB/calls"
check "the check hears when COS update-engine is not running" 'run_ check.sh; called "UPDATE_ENGINE=inactive"'
rm -f "$FB/ue-down"
rm -f "$MNT/data/config.json"

# --- updates -----------------------------------------------------------------------
tag "$R:4" "$B2"
check "a healthy new bwgc is adopted" 'run_ update.sh && [ "$(st bwgc.digest)" = "$B2" ] && [ "$(st bwgc.prev)" = "$B1" ]'
tag "$R:4" "$B1"; echo bad > "$FB/health"
check "an unhealthy new bwgc is reverted" '! run_ update.sh && [ "$(st bwgc.digest)" = "$B2" ] && [ "$(st bwgc.rejected)" = "$B1" ]'
echo ok > "$FB/health"
check "a rejected digest is not tried again" 'run_ update.sh && [ "$(st bwgc.digest)" = "$B2" ]'
tag "$R:4" "$B2"

tag "$VR:latest-alpine" "$V2"
check "a new vaultwarden waits out the delay" 'run_ update.sh && [ "$(st vaultwarden.digest)" = "$V1" ] && grep -q "adopting it in" "$T/out"'
echo $(( $(date -u +%s) - 3 * 86400 + 3600 )) > "$MNT/state/seen/$(printf %064d 2)"
echo "db on v1" > "$MNT/data/db.sqlite3"
check "after the delay (on the third daily run, whatever the timer's random start) it is backed up and adopted" 'run_ update.sh && [ "$(st vaultwarden.digest)" = "$V2" ] && grep -q "archived" "$T/out"'
check "  the restart it makes (run.sh pre) does not undo it" 'grep -q "systemctl restart vaultwarden" "$FB/calls" && ! ls "$MNT"/state/failed-update-* >/dev/null 2>&1 && [ ! -e "$MNT/state/vaultwarden.updating" ] && [ ! -e "$BWGC_RUN/bwgc-vaultwarden.adopting" ]'
check "  and the copy taken before it is cleared" '[ ! -e "$MNT/state/precopy" ] && [ ! -e "$MNT/state/vaultwarden.updating" ]'

V3=$(d $VR 3); tag "$VR:latest-alpine" "$V3"; echo 0 > "$MNT/state/seen/$(printf %064d 3)"
echo "db on v2" > "$MNT/data/db.sqlite3"
touch "$FB/backup-fails"; : > "$FB/calls"
check "no Vaultwarden update when the backup before it fails" '! run_ update.sh && [ "$(st vaultwarden.digest)" = "$V2" ] && grep -q "not updating" "$T/out" && ! called "systemctl stop vaultwarden"'
rm -f "$FB/backup-fails"; echo bad > "$FB/health"; : > "$FB/calls"
check "an unhealthy new vaultwarden is reverted" '! run_ update.sh && [ "$(st vaultwarden.digest)" = "$V2" ] && [ "$(st vaultwarden.rejected)" = "$V3" ]'
check "  with the database from before it put back, the replaced one kept aside" '[ "$(cat "$MNT/data/db.sqlite3")" = "db on v2" ] && [ "$(cat "$MNT"/state/failed-update-*/db.sqlite3)" = "db on v2" ] && [ ! -e "$MNT/state/vaultwarden.updating" ]'
check "  and a bwgc rejection is still remembered" '[ "$(st bwgc.rejected)" = "$B1" ]'
echo ok > "$FB/health"
rm -f "$MNT/state/vaultwarden.rejected"

touch "$FB/vw-down" "$FB/backup-fails"; : > "$FB/calls"
check "a Vaultwarden that is down is updated without a live backup" 'run_ update.sh && [ "$(st vaultwarden.digest)" = "$V3" ] && ! called "vaultwarden backup" && grep -q "not healthy; updating" "$T/out"'
rm -f "$FB/vw-down" "$FB/backup-fails"
printf '%s\n' "$V3" > "$MNT/state/vaultwarden.digest"; tag "$VR:latest-alpine" "$V3"
b=$(st bwgc.digest); printf '%s\n' "$b" > "$MNT/state/bwgc.updating"; : > "$FB/calls"
check "update.sh first finishes an update that was cut off, with the unit stopped" 'run_ update.sh; grep -q "did not finish" "$T/out" && [ ! -e "$MNT/state/bwgc.updating" ] && [ "$(grep -m2 "systemctl [a-z]* bwgc" "$FB/calls" | tr "\n" " ")" = "systemctl stop bwgc.service systemctl start bwgc.service " ]'
v=$(st vaultwarden.digest); printf '%s\n' "$v" > "$MNT/state/vaultwarden.updating"
mkdir -p "$MNT/state/precopy"; echo "db before" > "$MNT/state/precopy/db.sqlite3"; echo "db live" > "$MNT/data/db.sqlite3"
touch "$FB/cp-fails"; rm -rf "$MNT"/state/failed-update-*; : > "$FB/calls"
check "when the database can't be put back, the marker stays and the unit stays stopped" '! run_ update.sh; [ -s "$MNT/state/vaultwarden.updating" ] && grep -q "COULD NOT PUT" "$T/out" && ! called "systemctl start vaultwarden"'
check "  and the replaced database is kept aside" '[ "$(cat "$MNT"/state/failed-update-*/db.sqlite3)" = "db live" ]'
rm -f "$FB/cp-fails" "$MNT/state/vaultwarden.updating"; rm -rf "$MNT/state/precopy" "$MNT"/state/failed-update-*
echo "db live" > "$MNT/data/db.sqlite3"
printf '%s\n' "$V2" > "$MNT/state/vaultwarden.digest"; tag "$VR:latest-alpine" "$V2"
mkdir -p "$MNT/state/failed-update-old" "$MNT/state/failed-update-new"; touch -d '40 days ago' "$MNT/state/failed-update-old"
run_ update.sh || true
check "old failed-update copies are pruned, newer ones kept" '[ ! -e "$MNT/state/failed-update-old" ] && [ -d "$MNT/state/failed-update-new" ]'

mkdir -p "$MNT/state/precopy"; echo "db before the cut" > "$MNT/state/precopy/db.sqlite3"
echo "db half migrated" > "$MNT/data/db.sqlite3"
printf '%s\n' "$V2" > "$MNT/state/vaultwarden.updating"; printf '%s\n' "$V3" > "$MNT/state/vaultwarden.digest"
check "pre finishes an update a reboot cut off: the image before it" 'host run.sh pre vaultwarden && [ "$(st vaultwarden.digest)" = "$V2" ] && [ ! -e "$MNT/state/vaultwarden.updating" ]'
check "  and the database from before it" '[ "$(cat "$MNT/data/db.sqlite3")" = "db before the cut" ]'
tag "$VR:latest-alpine" "$V2"

touch "$FB/verify-fails"; tag "$R:4" "$(d $R 3)"
check "an image that fails verification is refused" '! run_ update.sh && [ "$(st bwgc.digest)" = "$B2" ] && grep -q REFUSED "$T/out"'
rm -f "$FB/verify-fails"; tag "$R:4" "$B2"

rm -f "$MNT/state/bwgc.digest"; tag "$R:4" "$(d $R 4)"; : > "$FB/calls"
check "update.sh with no bwgc digest fails" '! run_ update.sh'
check "and neither verifies nor records anything" '! called "verify-bwgc" && [ ! -e "$MNT/state/bwgc.digest" ]'
check "the next pre pins the install digest again" 'host run.sh pre bwgc && [ "$(st bwgc.digest)" = "$B1" ]'
tag "$R:4" "$B1"


# --- first boot without a pinned Vaultwarden, vaultwarden unit first ----------------
new_disk unsigned-initial
touch "$FB/initial-fails"
check "pre refuses an install digest without a valid signature" '! host run.sh pre bwgc && [ ! -e "$MNT/state/bwgc.digest" ] && grep -q REFUSED "$T/out"'

new_disk bootstrap
check "run.sh pre vaultwarden alone succeeds on an empty disk" 'host run.sh pre vaultwarden'
check "it pins the verified tag digest" '[ "$(st vaultwarden.digest)" = "$V1" ] && called "bwgc verify-vaultwarden $V1"'
check "and the bwgc install digest" '[ "$(st bwgc.digest)" = "$B1" ]'
new_disk bootstrap-refused
touch "$FB/verify-fails"
check "an unverified first Vaultwarden stops the unit" '! host run.sh pre vaultwarden && [ ! -e "$MNT/state/vaultwarden.digest" ]'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
