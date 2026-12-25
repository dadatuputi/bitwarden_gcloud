#!/bin/sh
# Every earlier install the v4 upgrade may meet: for each commit that changed
# docker-compose.yml, .env.template or the tunnel overlay, newest first, it
# renders that commit's compose file with a filled .env, stands a fake docker
# in front of what those containers would hold, and runs bwgc.sh's probe and
# conversion on it, as a boot-disk install and (once data disks exist) as a
# data-disk one.
#   v4/tests/legacy.sh [REV]   (default v3.3.0; needs git history and docker compose)
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
V4=$ROOT/v4
REV=${1:-v3.3.0}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL $c ($when, $kind): $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

eval "$(sed -n "/^V3_CONVERT='/,/^'\$/p" "$V4/bwgc.sh")"
eval "$(sed -n '/^merge_settings() {/,/^}/p' "$V4/bwgc.sh")"
eval "$(sed -n '/^settings_problems() {/,/^}/p' "$V4/host/lib.sh")"
die() { echo "$*" >&2; exit 1; }

mkdir -p "$T/bin"
for f in mountpoint systemctl chown sync mkfs.ext4 mount blkid umount git; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$f"; done
printf '#!/bin/sh\nexit 1\n' > "$T/bin/blkid"
printf '#!/bin/sh\n[ "$MOUNTED" = 1 ]\n' > "$T/bin/mountpoint"
# docker as the rendered compose file says those containers would be.
cat > "$T/bin/docker" <<'EOF'
#!/bin/sh
C=$FAKE/c
case "$1" in
ps) case "$*" in *Names*) cat "$FAKE/names" ;; *) sed 's/^/id-/' "$FAKE/names" ;; esac; exit 0 ;;
stop|rm|start) exit 0 ;;
exec) [ "$3" = /vaultwarden ] || exit 1; cp "$FAKE/data/db.sqlite3" "$FAKE/data/db_20261224_000000.sqlite3"; exit 0 ;;
inspect)
	n=$2; [ -d "$C/$n" ] || exit 1
	case "$*" in
	*Config.Env*) cat "$C/$n/env" ;;
	*Config.Image*) cat "$C/$n/image" ;;
	*Mounts*) cat "$C/$n/data" 2>/dev/null || true ;;
	esac; exit 0 ;;
esac
exit 0
EOF
chmod +x "$T/bin/"*

setenv() { # setenv <file> KEY value: replace or append
	if grep -q "^#\{0,1\} *$2=" "$1"; then
		awk -v k="$2" -v v="$3" '$0 ~ "^#? *" k "=" && !done { print k "=" v; done = 1; next } { print }' "$1" > "$1.n" && mv "$1.n" "$1"
	else printf '%s=%s\n' "$2" "$3" >> "$1"; fi
}
SMTP_PW='pa ss"w$rd#1'

paths="docker-compose.yml .env.template .env docker-compose.tunnel.yml"
# shellcheck disable=SC2086
commits=$(git -C "$ROOT" rev-list "$REV" -- $paths)
total=$(printf '%s\n' "$commits" | grep -c .)
echo "$total commits from $REV back"
for c in $commits; do
	when=$(git -C "$ROOT" log -1 --format=%ad --date=short "$c")
	has() { git -C "$ROOT" cat-file -e "$c:$1" 2>/dev/null; }
	has docker-compose.yml || continue
	kinds=boot-disk
	has utilities/migrate-to-data-disk.sh && kinds="boot-disk data-disk"
	tunnels=0; has docker-compose.tunnel.yml && tunnels="0 1"
	for kind in $kinds; do for tun in $tunnels; do
		[ "$tun" = 0 ] || [ "$kind" = data-disk ] || continue
		W=$T/w; rm -rf "$W"; mkdir -p "$W"
		if [ "$kind" = data-disk ]; then M=$W/disk; MOUNTED=1; else M=$W/mnt; MOUNTED=0; fi
		D=$W/home/u/bitwarden_gcloud; [ "$kind" = boot-disk ] || D=$M/bitwarden_gcloud
		mkdir -p "$D"
		for f in docker-compose.yml docker-compose.tunnel.yml; do has "$f" && git -C "$ROOT" show "$c:$f" > "$D/$f"; done
		if has .env.template; then git -C "$ROOT" show "$c:.env.template" > "$D/.env"
		elif has .env; then git -C "$ROOT" show "$c:.env" > "$D/.env"
		else : > "$D/.env"; fi
		e=$D/.env
		setenv "$e" DOMAIN vault.example.test; setenv "$e" EMAIL me@example.test
		setenv "$e" SMTP_HOST smtp.example.test; setenv "$e" SMTP_FROM vault@example.test
		setenv "$e" SMTP_USERNAME vault; setenv "$e" SMTP_PASSWORD "'$SMTP_PW'"
		setenv "$e" ADMIN_TOKEN admintok; setenv "$e" SIGNUPS_ALLOWED false
		setenv "$e" COUNTRIES "CN RU"
		[ "$tun" = 0 ] || { setenv "$e" COMPOSE_FILE docker-compose.yml:docker-compose.tunnel.yml; setenv "$e" TUNNEL_TOKEN tuntok; }
		# Old files name build contexts and env files that only a full checkout has.
		for b in $(sed -n 's/^ *build: *\([^ #]*\).*/\1/p' "$D/docker-compose.yml"); do mkdir -p "$D/$b"; done
		if ! ( cd "$D" && PWD=$D docker compose config --format json ) > "$W/cfg.json" 2>"$W/cfg.err"; then
			bad "docker compose config: $(tail -1 "$W/cfg.err")"; continue
		fi
		FAKE=$W/fake; mkdir -p "$FAKE/c"
		python3 - "$W/cfg.json" "$FAKE" <<'PY'
import json, os, sys
cfg = json.load(open(sys.argv[1])); out = sys.argv[2]
names = []
for svc, s in cfg.get("services", {}).items():
	name = s.get("container_name") or svc
	names.append(name)
	d = os.path.join(out, "c", name); os.makedirs(d)
	env = s.get("environment") or {}
	with open(os.path.join(d, "env"), "w") as f:
		for k, v in env.items():
			f.write(k + "\n" if v is None else k + "=" + str(v).replace("$$", "$") + "\n")
	open(os.path.join(d, "image"), "w").write(s.get("image", "built-" + svc) + "\n")
	for v in s.get("volumes") or []:
		if v.get("target") == "/data" and v.get("type") == "bind":
			open(os.path.join(d, "data"), "w").write(v["source"] + "\n")
open(os.path.join(out, "names"), "w").write("\n".join(names) + "\n")
PY
		[ "$tun" = 0 ] || echo cloudflared >> "$FAKE/names"
		data=$(cat "$FAKE/c/bitwarden/data" 2>/dev/null || true)
		check "the vault's /data is a folder on the host" '[ -n "$data" ]' || continue
		mkdir -p "$data/attachments/a"
		echo db > "$data/db.sqlite3"; echo key > "$data/rsa_key.pem"; echo att > "$data/attachments/a/f"
		ln -s "$data" "$FAKE/data"
		conv() { # conv <stage> <output>
			printf 'STAGE=%s\nNEWDISK=nd\nDROP_TUNNEL=1\nDROP_BACKUP_METHOD=1\n%s' "$1" "$V3_CONVERT" \
				| sed "s#^M=/mnt/disks/bwgc\$#M=$M#; s#/dev/disk/by-id/google-\$NEWDISK#$W/dev#; s#\[ -b #[ -e #; s#/var/lib/bwgc/compose.sh#/dev/null#" \
				| ( cd "$D" && FAKE=$FAKE MOUNTED=$MOUNTED PATH="$T/bin:$PATH" sh -s ) > "$2" 2>&1 || true
		}
		: > "$W/dev"
		conv probe "$W/probe"
		check "the probe completes" 'grep -q PROBED "$W/probe"' || { sed 's/^/     /' "$W/probe"; continue; }
		pv() { sed -n "s/^$1 //p" "$W/probe"; }
		check "it sees a $kind install" '[ "$(pv KIND)" = $kind ]'
		check "it reads the domain" '[ "$(pv DOMAIN)" = vault.example.test ]'
		[ "$tun" = 1 ] || check "it reads the certificate email" '[ "$(pv EMAIL)" = me@example.test ]'
		[ "$tun" = 0 ] || check "it sees the tunnel" 'grep -qx TUNNEL "$W/probe"'
		pv SECRETS | base64 -d > "$W/secrets"
		check "the admin token goes to Secret Manager" 'grep -qx ADMIN_TOKEN=admintok "$W/secrets"'
		check "the mail password, byte for byte" 'grep -qxF "SMTP_PASSWORD=$SMTP_PW" "$W/secrets"'
		check "the mail server is a setting" 'pv SETTING | grep -qx SMTP_HOST=smtp.example.test'
		check "sign-ups stay closed" 'pv SETTING | grep -qx SIGNUPS_ALLOWED=false'
		grep -qx countryblock "$FAKE/names" && check "the country block carries" '[ "$(pv COUNTRIES)" = "CN RU" ]'
		cp "$V4/vault-settings.env" "$W/vs"
		{ printf 'DOMAIN=%s\nEMAIL=%s\n' "$(pv DOMAIN)" "$(pv EMAIL)"; pv SETTING; } | merge_settings set "$W/vs"
		check "the settings make a vault-settings the host accepts" 'settings_problems < "$W/vs" >/dev/null' || settings_problems < "$W/vs" | sed 's/^/     /'
		check "the probe changed nothing" '[ ! -e "$M/data" ] && [ ! -e "$M/backups" ]'
		conv convert "$W/convert"
		check "the conversion completes" 'grep -q CONVERTED "$W/convert"' || { sed 's/^/     /' "$W/convert"; continue; }
		check "the vault's data is on the disk" '[ "$(cat "$M/data/rsa_key.pem")" = key ] && [ -f "$M/data/attachments/a/f" ]'
		bk=$(sed -n 's/^BACKUP //p' "$W/convert")
		check "the backup holds the database and key" 'tar -tzf "$bk" | grep -qx db.sqlite3 && tar -tzf "$bk" | grep -qx rsa_key.pem'
		[ "$kind" = data-disk ] || check "the old copy is left in place" '[ "$(cat "$data/db.sqlite3")" = db ]'
	done; done
done
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
