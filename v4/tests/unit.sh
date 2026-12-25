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
"inspect bitwarden") case "\$*" in *Config.Env*) cat "$T/env.bitwarden" ;; *Config.Image*) echo vaultwarden/server:latest-alpine ;; esac; exit 0 ;;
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
conv() { # conv <stage> <output>
	printf 'STAGE=%s\nNEWDISK=nd\nDROP_TUNNEL=0\nDROP_BACKUP_METHOD=0\n%s' "$1" "$V3_CONVERT" | sed "s#^M=/mnt/disks/bwgc\$#M=$M#; s#/var/lib/bwgc/compose.sh#/dev/null#" \
		| PATH="$T/bin:$PATH" sh -s > "$2" 2>&1 || true
}
conv probe "$T/probe.out"
check "v3 probe completes and changes nothing" 'grep -q PROBED "$T/probe.out" && grep -qx "KIND data-disk" "$T/probe.out" && [ ! -e "$M/data" ] && [ ! -e "$M/backups" ]'
conv convert "$T/convert.out"
check "v3 conversion completes" 'grep -q CONVERTED "$T/convert.out"'
cat > "$T/want.secrets" <<'EOF'
ADMIN_TOKEN=$argon2id$v=19$m=65540,t=3,p=4$abc$def
SMTP_PASSWORD=pa ss"word'$HOME `x`
EOF
cat > "$T/want.env" <<'EOF'
SMTP_HOST=smtp.example.com
SIGNUPS_ALLOWED=false
SHOW_PASSWORD_HINT=false
ALERT_EMAIL=me@example.com
EOF
check "v3 settings keep allow-listed values byte for byte, and drop names with no value" 'sed -n "s/^SETTING //p" "$T/probe.out" | cmp -s "$T/want.env" -'
check "  and pass its secrets out, byte for byte, for Secret Manager" 'sed -n "s/^SECRETS //p" "$T/probe.out" | base64 -d | cmp -s "$T/want.secrets" -'
check "  leaving none on the disk" '! grep -rq "pa ss" "$M"'
check "v3 domain and email are reported" 'grep -qx "DOMAIN vault.example.com" "$T/probe.out" && grep -qx "EMAIL me@example.com" "$T/probe.out"'
check "v3 country list is reported for the firewall" 'grep -qx "COUNTRIES CN AU" "$T/probe.out"'
check "v3 data moved and linked back" '[ -f "$M/data/rsa_key.pem" ] && [ -L "$D/bitwarden" ]'
check "v3 caddy certificates copied" '[ -f "$M/caddy/data/x/cert" ]'
check "v3 backup has the db and keys" 'tar -tzf "$M"/backups/v3-before-v4-*.tar.gz | grep -qx db.sqlite3 && tar -tzf "$M"/backups/v3-before-v4-*.tar.gz | grep -q rsa_key.pem'
check "v3 snapshot not left in data" '! ls "$M"/data/db_*.sqlite3 >/dev/null 2>&1'
# Again on a disk whose v3 already runs from data/ (a failed migration put back).
echo again > "$M/data/rsa_key.pem"
conv convert "$T/convert2.out"
check "v3 conversion runs again after a migration was put back" 'grep -q CONVERTED "$T/convert2.out" && [ "$(cat "$M/data/rsa_key.pem")" = again ] && [ -L "$D/bitwarden" ] && [ ! -e "$M/data/data" ]'
rm "$D/bitwarden"; mkdir "$D/bitwarden"; cp "$M/data/db.sqlite3" "$D/bitwarden/"
conv convert "$T/convert3.out"
check "v3 conversion refuses when data/ exists beside a real v3 folder" 'grep -q ALREADY_CONVERTED "$T/convert3.out"'

# --- vault-settings: merging and checking ----------------------------------------
eval "$(lib_fn merge_settings)"
die() { echo "$*" >&2; exit 1; }
cp "$V4/vault-settings.env" "$T/vs"
printf 'DOMAIN=vault.example.com\nEMAIL=me@example.com\nSIGNUPS_ALLOWED=false\nSMTP_HOST=smtp.new\nNEW_ONE=a b=c\n' | merge_settings set "$T/vs"
check "set replaces a line in place" '[ "$(grep -c "^SIGNUPS_ALLOWED=" "$T/vs")" = 1 ] && grep -qx SIGNUPS_ALLOWED=false "$T/vs"'
check "  fills the empty domain and e-mail" 'grep -qx DOMAIN=vault.example.com "$T/vs" && grep -qx EMAIL=me@example.com "$T/vs"'
check "  puts a key below its commented example" '[ "$(grep -A1 "^# SMTP_HOST=" "$T/vs" | tail -1)" = SMTP_HOST=smtp.new ]'
check "  appends a key the template lacks, value exact" '[ "$(tail -1 "$T/vs")" = "NEW_ONE=a b=c" ]'
printf 'SMTP_HOST=x\n' | merge_settings unset "$T/vs"
check "unset removes the key and keeps its hint" '! grep -q "^SMTP_HOST=" "$T/vs" && grep -q "^# SMTP_HOST=" "$T/vs"'
check "refuses a bad name" '! (printf "bad name=x\n" | merge_settings set "$T/vs") 2>/dev/null'
eval "$(sed -n '/^settings_problems() {/,/^}/p' "$V4/host/lib.sh")"
check "the template with values passes the host's check" 'settings_problems < "$T/vs"'
check "the bare template passes: an empty domain or e-mail means the install's" 'settings_problems < "$V4/vault-settings.env"'
check "  but a wrong one does not" '! printf "DOMAIN=https://v.example.com\n" | settings_problems >/dev/null && ! printf "EMAIL=me\n" | settings_problems >/dev/null'
printf '# hint\n\nSMTP_PASSWORD=hunter2\nSMTP_HOST "x"\nROCKET_PORT=1\nSMTP_FROM="a@b"\nLOG_LEVEL=warn\nLOG_LEVEL=info\nACME_CA=http://x\nEMAIL=internal\nDOMAIN=v.example.com\n' > "$T/badvs"
settings_problems < "$T/badvs" > "$T/problems" && bad "bad settings are refused" || ok "bad settings are refused"
check "  each problem names its line" '[ "$(cut -d: -f1 "$T/problems" | paste -sd, -)" = "line 3,line 4,line 5,line 6,line 8,line 9" ]'
check "  and never a value" '! grep -qE "hunter2|a@b|http://x" "$T/problems"'
check "  a secret is sent to Secret Manager" 'grep -qx "line 3: SMTP_PASSWORD belongs in Secret Manager" "$T/problems"'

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
