#!/bin/sh
# Offline tests for bwgc.sh and the host scripts. Needs python3 with PyYAML;
# uses cloud-init's schema check when cloud-init is installed.
set -eu
V4=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- cloud-config render ------------------------------------------------------
"$V4/bwgc.sh" print-cloud-config --domain vault.example.com --email "o'brien@example.com" \
	--signer "^https://github\.com/x/y/\.github/workflows/v4\.yml@refs/heads/(master|it's)" \
	--age-recipient age1qqqq > "$T/cc.yaml"
check "cloud-config starts with #cloud-config" '[ "$(head -1 "$T/cc.yaml")" = "#cloud-config" ]'
python3 - "$T/cc.yaml" > "$T/cc.out" 2>&1 <<'EOF' && ok "cloud-config is valid YAML with the expected files" || { bad "cloud-config YAML"; cat "$T/cc.out"; }
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
paths = {f["path"]: f for f in d["write_files"]}
need = ["/var/lib/bwgc/config", "/var/lib/bwgc/lib.sh", "/var/lib/bwgc/run.sh", "/var/lib/bwgc/update.sh",
        "/var/lib/bwgc/backup.sh", "/var/lib/bwgc/check.sh", "/var/lib/bwgc/firewall.sh",
        "/etc/systemd/system/vaultwarden.service", "/etc/systemd/system/bwgc.service",
        "/etc/systemd/system/bwgc-update.timer", "/etc/systemd/system/bwgc-backup.timer",
        "/etc/systemd/system/bwgc-check.timer", "/etc/systemd/system/bwgc-firewall.service",
        "/etc/systemd/system/cos-update-reboot.timer"]
missing = [p for p in need if p not in paths]
assert not missing, missing
assert paths["/var/lib/bwgc/config"]["permissions"] == "0600"
assert d["bootcmd"], "no bootcmd"
assert any("vaultwarden" in str(c) for c in d["runcmd"])
EOF
if command -v cloud-init >/dev/null 2>&1; then
	if cloud-init schema --config-file "$T/cc.yaml" > "$T/schema.out" 2>&1; then ok "cloud-init schema"
	else bad "cloud-init schema"; cat "$T/schema.out"; fi
else
	echo "skip cloud-init schema (cloud-init not installed)"
fi

# The config file must source back to the values given, quotes and all.
python3 - "$T/cc.yaml" "$T/config" <<'EOF'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
open(sys.argv[2], "w").write(next(f["content"] for f in d["write_files"] if f["path"] == "/var/lib/bwgc/config"))
EOF
( . "$T/config"
  [ "$EMAIL" = "o'brien@example.com" ] &&
  [ "$BWGC_SIGNER" = "^https://github\.com/x/y/\.github/workflows/v4\.yml@refs/heads/(master|it's)" ] &&
  [ "$BACKUP_AGE_RECIPIENT" = age1qqqq ] && [ "$DOMAIN" = vault.example.com ] ) \
	&& ok "host config round-trips awkward values" || bad "host config round-trip"

# Every embedded script must parse.
python3 - "$T/cc.yaml" "$T" <<'EOF'
import sys, yaml, os
d = yaml.safe_load(open(sys.argv[1]))
for f in d["write_files"]:
    if f["path"].endswith(".sh"):
        open(os.path.join(sys.argv[2], "emb-" + os.path.basename(f["path"])), "w").write(f["content"])
EOF
for f in "$T"/emb-*.sh; do check "embedded $(basename "$f") parses" "sh -n '$f'"; done

# --- settings round-trip ------------------------------------------------------
lib_fn() { sed -n "/^$1() {/,/^}/p" "$V4/bwgc.sh"; }
eval "$(sed -n '/^SETTINGS_KEYS=/p' "$V4/bwgc.sh")"
eval "$(lib_fn emit_settings)"
. "$V4/lib-cloud-config.sh"
( DOMAIN=v.example.com EMAIL="a 'b' \$c" BWGC_SIGNER='^x\.(a|b)$' BACKUP_PREFIX='p/q r' TAG=bwgc
  emit_settings > "$T/settings"
  gc() { cat "$T/settings"; }; die() { echo "$*" >&2; exit 1; }; ZONE=z
  eval "$(lib_fn load_settings)"
  DOMAIN='' EMAIL='' BWGC_SIGNER='' BACKUP_PREFIX='' TAG=''
  load_settings x
  [ "$EMAIL" = "a 'b' \$c" ] && [ "$BWGC_SIGNER" = '^x\.(a|b)$' ] && [ "$BACKUP_PREFIX" = 'p/q r' ] && [ "$DOMAIN" = v.example.com ] && [ "$TAG" = bwgc ]
) && ok "settings metadata round-trips awkward values" || bad "settings round-trip"

# --- v3 conversion: env allow-list --------------------------------------------
M="$T/disk"; D="$M/bitwarden_gcloud"; mkdir -p "$D/bitwarden/attachments/a" "$D/caddy/data/x" "$T/bin"
touch "$D/docker-compose.yml" "$D/bitwarden/db.sqlite3" "$D/bitwarden/rsa_key.pem" "$D/bitwarden/attachments/a/f" "$D/caddy/data/x/cert"
echo "COMPOSE_FILE=docker-compose.yml" > "$D/.env"
cat > "$T/env.bitwarden" <<'EOF'
PATH=/usr/bin
ADMIN_TOKEN=$argon2id$v=19$m=65540,t=3,p=4$abc$def
SMTP_PASSWORD=pa ss"word'$HOME `x`
SMTP_HOST=smtp.example.com
SIGNUPS_ALLOWED=false
DOMAIN=https://vault.example.com
ROCKET_PORT=80
WEBSOCKET_ENABLED=true
EMPTY_ONE=
INVITATIONS_ALLOWED=
YUBICO_CLIENT_ID
YUBICO_SECRET_KEY
SHOW_PASSWORD_HINT=false
EOF
printf 'BACKUP=local\nBACKUP_EMAIL_TO=me@example.com\n' > "$T/env.backup"
printf 'DOMAIN=vault.example.com\nEMAIL=me@example.com\n' > "$T/env.proxy"
cat > "$T/bin/docker" <<EOF
#!/bin/sh
case "\$1 \$2" in
"ps --format") exit 0 ;;
"ps -aq") exit 0 ;;
"inspect bitwarden") [ \$# -gt 2 ] && cat "$T/env.bitwarden"; exit 0 ;;
"inspect backup") cat "$T/env.backup"; exit 0 ;;
"inspect proxy") cat "$T/env.proxy"; exit 0 ;;
"inspect countryblock") printf 'COUNTRIES=CN AU\nTZ=UTC\n'; exit 0 ;;
"exec bitwarden") cp "$D/bitwarden/db.sqlite3" "$D/bitwarden/db_20261224_000000.sqlite3"; exit 0 ;;
esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$T/bin/mountpoint"; cp "$T/bin/mountpoint" "$T/bin/systemctl"; cp "$T/bin/mountpoint" "$T/bin/chown"; cp "$T/bin/mountpoint" "$T/bin/sync"
chmod +x "$T/bin"/*
eval "$(sed -n "/^V3_CONVERT='/,/^'\$/p" "$V4/bwgc.sh")"
printf 'DROP_TUNNEL=0\nDROP_BACKUP_METHOD=0\n%s' "$V3_CONVERT" | sed "s#^M=/mnt/disks/bwgc;#M=$M;#; s#/var/lib/bwgc/compose.sh#/dev/null#" \
	| PATH="$T/bin:$PATH" sh -s > "$T/convert.out" 2>&1 || true
check "v3 conversion completes" 'grep -q CONVERTED "$T/convert.out"'
[ -f "$M/vaultwarden.env" ] || { cat "$T/convert.out"; : > "$M/vaultwarden.env"; }
cat > "$T/want.secrets" <<'EOF'
ADMIN_TOKEN=$argon2id$v=19$m=65540,t=3,p=4$abc$def
SMTP_PASSWORD=pa ss"word'$HOME `x`
EOF
cat > "$T/want.env" <<'EOF'
SMTP_HOST=smtp.example.com
SIGNUPS_ALLOWED=false
DOMAIN=https://vault.example.com
SHOW_PASSWORD_HINT=false
ALERT_EMAIL=me@example.com
EOF
check "v3 env keeps allow-listed values byte for byte, and drops names with no value" 'cmp -s "$T/want.env" "$M/vaultwarden.env"'
check "  and passes its secrets out, byte for byte, for Secret Manager" 'sed -n "s/^SECRETS //p" "$T/convert.out" | base64 -d | cmp -s "$T/want.secrets" -'
check "  leaving none on the disk" '! grep -rq "pa ss" "$M/vaultwarden.env" "$M/bwgc.env"'
check "v3 bwgc.env has domain and email" '[ "$(cat "$M/bwgc.env" 2>/dev/null)" = "$(printf "DOMAIN=vault.example.com\nEMAIL=me@example.com")" ]'
check "v3 country list is reported for the firewall" 'grep -qx "COUNTRIES CN AU" "$T/convert.out"'
check "v3 data moved and linked back" '[ -f "$M/data/rsa_key.pem" ] && [ -L "$D/bitwarden" ]'
check "v3 caddy certificates copied" '[ -f "$M/caddy/data/x/cert" ]'
check "v3 backup has the db and keys" 'tar -tzf "$M"/backups/v3-before-v4-*.tar.gz | grep -qx db.sqlite3 && tar -tzf "$M"/backups/v3-before-v4-*.tar.gz | grep -q rsa_key.pem'
check "v3 snapshot not left in data" '! ls "$M"/data/db_*.sqlite3 >/dev/null 2>&1'
# Again on a disk whose v3 already runs from data/ (a failed migration put back).
echo again > "$M/data/rsa_key.pem"
printf 'DROP_TUNNEL=0\nDROP_BACKUP_METHOD=0\n%s' "$V3_CONVERT" | sed "s#^M=/mnt/disks/bwgc;#M=$M;#; s#/var/lib/bwgc/compose.sh#/dev/null#" \
	| PATH="$T/bin:$PATH" sh -s > "$T/convert2.out" 2>&1 || true
check "v3 conversion runs again after a migration was put back" 'grep -q CONVERTED "$T/convert2.out" && [ "$(cat "$M/data/rsa_key.pem")" = again ] && [ -L "$D/bitwarden" ] && [ ! -e "$M/data/data" ]'
rm "$D/bitwarden"; mkdir "$D/bitwarden"; cp "$M/data/db.sqlite3" "$D/bitwarden/"
printf 'DROP_TUNNEL=0\nDROP_BACKUP_METHOD=0\n%s' "$V3_CONVERT" | sed "s#^M=/mnt/disks/bwgc;#M=$M;#" \
	| PATH="$T/bin:$PATH" sh -s > "$T/convert3.out" 2>&1 || true
check "v3 conversion refuses when data/ exists beside a real v3 folder" 'grep -q ALREADY_CONVERTED "$T/convert3.out"'

# --- env edit -------------------------------------------------------------------
eval "$(sed -n "/^ENV_EDIT='/,/^'\$/p" "$V4/bwgc.sh")"
mkdir -p "$T/m"; printf 'SMTP_HOST=old\nADMIN_TOKEN=secret\n' > "$T/m/vaultwarden.env"
printf 'MOUNT=%s\n' "$T/m" > "$T/lib.sh"
run_edit() { # run_edit op args...
	op=$1; shift
	b64=$(for a in "$@"; do printf '%s\n' "$a"; done | base64 | tr -d '\n')
	printf 'TARGET=vaultwarden\nOP=%s\nARGS=%s\n%s' "$op" "$b64" "$ENV_EDIT" | sed "s#/var/lib/bwgc/lib.sh#$T/lib.sh#" | PATH="$T/bin:$PATH" sh -s
}
run_edit set 'SMTP_HOST=smtp.new' "SMTP_PASSWORD=a'b\"c \$d" >/dev/null
check "env set replaces and adds with exact values" '[ "$(cat "$T/m/vaultwarden.env")" = "$(printf "ADMIN_TOKEN=secret\nSMTP_HOST=smtp.new\nSMTP_PASSWORD=a'"'"'b\"c \$d")" ]'
check "env show masks secrets" 'run_edit show | grep -qx "ADMIN_TOKEN=(set)" && ! run_edit show | grep -q secret'
run_edit unset SMTP_HOST >/dev/null
check "env unset removes the key" '! grep -q ^SMTP_HOST= "$T/m/vaultwarden.env"'
check "env refuses a bad name" '! run_edit set "bad name=x" >/dev/null 2>&1'

# --- resolve_digest against a mock registry -----------------------------------
eval "$(lib_fn resolve_digest)"
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
for a; do case "$a" in *token*) echo '{"token": "tkn"}'; exit 0 ;; esac; done
case "$*" in
*"Bearer tkn"*) printf 'HTTP/2 200\r\ndocker-content-digest: sha256:%s\r\n\r\n' 1111111111111111111111111111111111111111111111111111111111111111 ;;
*) printf 'HTTP/2 401\r\nwww-authenticate: Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:a/b:pull"\r\n\r\n' ;;
esac
EOF
chmod +x "$T/bin/curl"
check "resolve_digest follows the token challenge" '[ "$(PATH="$T/bin:$PATH" resolve_digest ghcr.io/a/b:4)" = ghcr.io/a/b@sha256:1111111111111111111111111111111111111111111111111111111111111111 ]'

"$V4/bwgc.sh" print-cloud-config --domain v.example.com --email internal > "$T/cc-default.yaml"
( . "$V4/release.env"
  check "default image comes from release.env" 'grep -qx " *BWGC_IMAGE=.$BWGC_REPO:$BWGC_CHANNEL." "$T/cc-default.yaml"'
  check "default signer comes from release.env" 'grep -qF "$BWGC_SIGNER" "$T/cc-default.yaml"'
  check "the host's cosign image is the one the bwgc image is built with" 'grep -qx "FROM $COSIGN_IMAGE AS cosign" "$V4/image/Dockerfile"'
  check "the signer accepts master and release tags only" '(for r in refs/heads/master refs/tags/v4.0.0 refs/tags/v4.12.3; do printf "%s\n" "https://github.com/dadatuputi/bitwarden_gcloud/.github/workflows/v4.yml@$r" | grep -qE "$BWGC_SIGNER" || exit 1; done; for r in refs/heads/master-x refs/heads/v4 refs/tags/v4.0.0-rc.1 refs/tags/v4.1; do printf "%s\n" "https://github.com/dadatuputi/bitwarden_gcloud/.github/workflows/v4.yml@$r" | grep -qE "$BWGC_SIGNER" && exit 1; done; true)'
  echo "$pass $fail" > "$T/sub" )
read -r pass fail < "$T/sub"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
