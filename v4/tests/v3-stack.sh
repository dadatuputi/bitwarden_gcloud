#!/bin/sh
# v3 to v4 on real containers: starts v3's bitwarden and backup services with
# the .env the Google Cloud test gives its v3 instance, runs bwgc.sh's
# conversion on them, starts v4's Vaultwarden on the result, then rolls back.
#   v4/tests/v3-stack.sh   (needs docker compose; removes containers named
#                           bitwarden, backup and vaultwarden)
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
M=$(mktemp -d); D=$M/bitwarden_gcloud; T=$(mktemp -d)
mkdir -p "$D" "$T/bin"
cp "$ROOT/docker-compose.yml" "$D/"
sh "$ROOT/v4/tests/v3-env.sh" vault.example.test > "$D/.env"
dc() { ( cd "$D" && BWGC_RESTART_POLICY=no docker compose -p bwgcv3test "$@" ); }
pass=0; fail=0
cleanup() {
	[ "$fail" -eq 0 ] || dc logs --no-color bitwarden 2>/dev/null | tail -20 || true
	[ "$fail" -eq 0 ] || docker logs vaultwarden 2>&1 | tail -20 || true
	dc down -v >/dev/null 2>&1 || true
	docker rm -f vaultwarden >/dev/null 2>&1 || true
	docker run --rm -v "$M:/m" alpine:3 rm -rf /m/bitwarden_gcloud /m/data /m/backups /m/caddy >/dev/null 2>&1 || true
	rm -rf "$M" "$T" 2>/dev/null || true
}
trap cleanup EXIT
check() { if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }
SMTP_PW='pa ss"w$rd#1'
S=; [ "$(id -u)" = 0 ] || S=sudo

REGISTER='e=$1; it=$2; base=$3
t=$(curl -s -X POST "$base/identity/accounts/register/send-verification-email" -H "Content-Type: application/json" -d "{\"email\":\"$e\",\"name\":\"t\"}")
curl -s -o /dev/null -w "%{http_code}" -X POST "$base/identity/accounts/register/finish" -H "Content-Type: application/json" \
 -d "{\"email\":\"$e\",\"emailVerificationToken\":\"$t\",\"masterPasswordHash\":\"fixture-not-a-hash-0000000000000000\",\"userSymmetricKey\":\"2.fx|fx|fx\",\"userAsymmetricKeys\":{\"publicKey\":\"fx\",\"encryptedPrivateKey\":\"2.fx|fx|fx\"},\"kdf\":0,\"kdfIterations\":$it}"'
prelogin() { # prelogin <container> <base> <email>
	docker exec "$1" curl -s -X POST "$2/identity/accounts/prelogin" -H "Content-Type: application/json" -d "{\"email\":\"$3\"}"
}
up() { # up <container> <url>
	i=0; while [ $i -lt 60 ] && ! docker exec "$1" curl -sf -o /dev/null "$2/alive" 2>/dev/null; do i=$((i + 1)); sleep 2; done
	docker exec "$1" curl -sf -o /dev/null "$2/alive"
}

# --- v3 ---------------------------------------------------------------------------
dc up -d --no-deps bitwarden backup >/dev/null 2>&1 || dc up -d --no-deps bitwarden backup
check "the v3 vault answers with the test settings" 'up backup http://bitwarden:80'
check "it is not restarting" '[ "$(docker inspect bitwarden --format "{{.RestartCount}} {{.State.Running}}")" = "0 true" ]'
check "the awkward SMTP password reaches it byte for byte" '[ "$(docker exec bitwarden printenv SMTP_PASSWORD)" = "$SMTP_PW" ]'
check "v3 account registered" '[ "$(printf "%s\n" "$REGISTER" | docker exec -i backup sh -s c@example.test 634567 http://bitwarden:80)" = 200 ]'
docker exec bitwarden sh -c 'mkdir -p /data/attachments/v4test && echo marker > /data/attachments/v4test/marker'

# --- the conversion bwgc.sh migrate runs on the v3 instance -------------------------
printf '#!/bin/sh\nexit 0\n' > "$T/bin/mountpoint"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/systemctl"
printf '#!/bin/sh\ncd "%s" && BWGC_RESTART_POLICY=no docker compose -p bwgcv3test "$@"\n' "$D" > "$T/compose.sh"
chmod +x "$T/bin/"*
eval "$(sed -n "/^V3_CONVERT='/,/^'\$/p" "$ROOT/v4/bwgc.sh")"
# shellcheck disable=SC2154
conv() { # conv <stage> <output>
	printf 'STAGE=%s\nNEWDISK=\nDROP_TUNNEL=0\nDROP_BACKUP_METHOD=0\n%s' "$1" "$V3_CONVERT" \
		| sed "s#^M=/mnt/disks/bwgc\$#M=$M#; s#/var/lib/bwgc/compose.sh#$T/compose.sh#; s#\$(docker ps -aq)#\$(docker ps -aq --filter label=com.docker.compose.project=bwgcv3test)#; s#\$(docker ps -q)#\$(docker ps -q --filter label=com.docker.compose.project=bwgcv3test)#" \
		| $S env PATH="$T/bin:$PATH" sh -s > "$2" 2>&1 || true
}
conv probe "$T/probe.out"
check "the probe reads the install" 'grep -q PROBED "$T/probe.out" && grep -qx "KIND data-disk" "$T/probe.out"' || cat "$T/probe.out"
conv convert "$T/convert.out"
check "the conversion completes" 'grep -q CONVERTED "$T/convert.out"' || cat "$T/convert.out"
bk=$(sed -n 's/^BACKUP //p' "$T/convert.out")
check "the v3 containers are gone" '[ -z "$(docker ps -aq --filter label=com.docker.compose.project=bwgcv3test)" ]'
check "the pre-migration backup holds the account" 'mkdir -p "$T/bk" && $S tar -xzf "$bk" -C "$T/bk" && $S chmod -R a+r "$T/bk" && cp "$T/bk/db.sqlite3" "$T/db" && { [ ! -e "$T/bk/db.sqlite3-wal" ] || cp "$T/bk/db.sqlite3-wal" "$T/db-wal"; } && python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); sys.exit(0 if c.execute(\"select client_kdf_iter from users\").fetchall()==[(634567,)] else 1)" "$T/db"'
sed -n 's/^SECRETS //p' "$T/probe.out" | base64 -d > "$T/secrets.env"
check "the SMTP password goes out for Secret Manager, byte for byte" 'grep -qxF "SMTP_PASSWORD=$SMTP_PW" "$T/secrets.env"'
check "  and stays off the disk" '! $S grep -rqF "$SMTP_PW" "$M/data" "$M/caddy" "$M/backups/"*.tar.gz 2>/dev/null'
# vault-settings as bwgc.sh migrate builds it, checked as the host checks it.
die() { echo "$*" >&2; exit 1; }
eval "$(sed -n '/^merge_settings() {/,/^}/p' "$ROOT/v4/bwgc.sh")"
eval "$(sed -n '/^settings_problems() {/,/^}/p' "$ROOT/v4/host/lib.sh")"
cp "$ROOT/v4/vault-settings.env" "$T/vs"
{ printf 'DOMAIN=%s\nEMAIL=%s\n' "$(sed -n 's/^DOMAIN //p' "$T/probe.out")" "$(sed -n 's/^EMAIL //p' "$T/probe.out")"
  sed -n 's/^SETTING //p' "$T/probe.out"; } | merge_settings set "$T/vs"
check "v3's settings make a vault-settings the host accepts" 'settings_problems < "$T/vs"' || settings_problems < "$T/vs"
check "  with its mail settings" 'grep -q "^SMTP_HOST=." "$T/vs"'
check "the data belongs to uid 1000" '[ "$(stat -c %u "$M/data")" = 1000 ]'

# --- v4's Vaultwarden on the converted data, as run.sh starts it --------------------
VW=vaultwarden/server:latest-alpine
{ grep -vE '^[[:space:]]*(DOMAIN|EMAIL|ACME_CA)=' "$T/vs"; echo "DOMAIN=https://$(sed -n 's/^DOMAIN=//p' "$T/vs")"; } > "$T/vw.env"
# One file per secret and KEY_FILE settings, as run.sh passes them.
mkdir -p "$T/sec"; fe=
while IFS= read -r kv; do
	[ -n "$kv" ] || continue
	printf '%s' "${kv#*=}" > "$T/sec/${kv%%=*}"; fe="$fe -e ${kv%%=*}_FILE=/run/secrets/${kv%%=*}"
done < "$T/secrets.env"
printf 'admin-token-x' > "$T/sec/ADMIN_TOKEN"; fe="$fe -e ADMIN_TOKEN_FILE=/run/secrets/ADMIN_TOKEN"
chmod -R a+rX "$T/sec"
# shellcheck disable=SC2086
docker run -d --name vaultwarden --user 1000:1000 --read-only --cap-drop ALL --security-opt no-new-privileges \
	--env-file "$T/vw.env" -v "$T/sec:/run/secrets:ro" $fe -e ROCKET_PORT=8080 -e IP_HEADER=X-Real-IP -v "$M/data:/data" "$VW" >/dev/null
check "v4 Vaultwarden starts on the converted data" 'up vaultwarden http://localhost:8080'
check "migrated: the account is there" 'prelogin vaultwarden http://localhost:8080 c@example.test | grep -q 634567'
check "migrated: the attachment is there" '[ "$(docker exec vaultwarden cat /data/attachments/v4test/marker)" = marker ]'
check "Vaultwarden takes ADMIN_TOKEN from its file: the admin page is on" '[ "$(docker exec vaultwarden curl -s -o /dev/null -w %{http_code} http://localhost:8080/admin)" = 200 ]'
check "migrated: Vaultwarden reads the same SMTP password from its file" '[ "$(docker exec vaultwarden cat /run/secrets/SMTP_PASSWORD)" = "$SMTP_PW" ] && [ -z "$(docker exec vaultwarden printenv SMTP_PASSWORD)" ]'
docker exec -i vaultwarden sh -s d@example.test 645678 http://localhost:8080 >/dev/null <<EOF
$REGISTER
EOF
docker rm -f vaultwarden >/dev/null

# --- rollback: v3 again on the same data, through the symlink -----------------------
dc up -d --no-deps bitwarden backup >/dev/null 2>&1 || dc up -d --no-deps bitwarden backup
check "v3 answers again after the rollback" 'up backup http://bitwarden:80'
check "rolled back: the v3 account is there" 'prelogin backup http://bitwarden:80 c@example.test | grep -q 634567'
check "rolled back: the account made on v4 is there" 'prelogin backup http://bitwarden:80 d@example.test | grep -q 645678'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
