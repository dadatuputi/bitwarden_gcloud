#!/bin/sh
# Runs a built bwgc image the way the host does and checks what it serves.
#   tests/image.sh IMAGE [VAULTWARDEN_IMAGE]
set -eu
IMG=${1:?image}
VW=${2:-ghcr.io/dani-garcia/vaultwarden@sha256:bbe684a02d6b0db54256ff88eac9754f4519284a7b26314afc241fd7d0918191}
P=bwgct$$; T=$(mktemp -d)
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cleanup() {
	docker rm -f "$P-vw" "$P-proxy" >/dev/null 2>&1 || true
	docker network rm "$P" >/dev/null 2>&1 || true
	docker run --rm --user 0 -v "$T:/t" --entrypoint sh "$IMG" -c 'rm -rf /t/* /t/.[!.]*' >/dev/null 2>&1 || true
	rm -rf "$T" 2>/dev/null || true
}
trap cleanup EXIT
hard="--user 1000:1000 --read-only --cap-drop ALL --security-opt no-new-privileges"
c() { curl -s --noproxy "*" --max-time 10 "$@"; }

mkdir -p "$T/data" "$T/caddy/data" "$T/caddy/config" "$T/caddy/custom" "$T/out"
docker run --rm -v "$T:/t" --user 0 --entrypoint chown "$IMG" -R 1000:1000 /t/data /t/caddy /t/out >/dev/null
docker network create "$P" >/dev/null

check "image runs as uid 1000" '[ "$(docker run --rm --entrypoint id "$IMG" -u)" = 1000 ]'
check "version is set" '[ -n "$(docker run --rm "$IMG" bwgc version)" ]'

# shellcheck disable=SC2086
docker run -d --name "$P-vw" --network "$P" --network-alias vaultwarden $hard \
	-e ROCKET_PORT=8080 -e IP_HEADER=X-Real-IP -e DOMAIN=https://vault.test -v "$T/data:/data" "$VW" >/dev/null
# shellcheck disable=SC2086
docker run -d --name "$P-proxy" --network "$P" $hard -p 127.0.0.1:18080:8080 -p 127.0.0.1:18443:8443 \
	-e DOMAIN=vault.test -e EMAIL=internal \
	-v "$T/caddy/data:/data" -v "$T/caddy/config:/config" -v "$T/caddy/custom:/etc/caddy/custom:ro" "$IMG" >/dev/null

i=0; code=
while [ $i -lt 60 ]; do
	code=$(c -k -o /dev/null -w '%{http_code}' --resolve vault.test:18443:127.0.0.1 https://vault.test:18443/alive || true)
	[ "$code" = 200 ] && break
	i=$((i + 1)); sleep 2
done
check "https /alive answers 200 through caddy (got $code)" '[ "$code" = 200 ]'
c -k -D "$T/h" -o /dev/null --resolve vault.test:18443:127.0.0.1 https://vault.test:18443/ || true
check "HSTS header" 'grep -qi "^strict-transport-security: max-age=" "$T/h"'
check "no Server header" '[ -s "$T/h" ] && ! grep -qi "^server:" "$T/h"'
check "no Via header" '[ -s "$T/h" ] && ! grep -qi "^via:" "$T/h"'
check "http on the domain redirects to https" '[ "$(c -o /dev/null -w "%{http_code}" --resolve vault.test:18080:127.0.0.1 http://vault.test:18080/)" = 308 ]'
check "http by bare address is dropped" '[ "$(c -o /dev/null -w "%{http_code}" http://127.0.0.1:18080/ || true)" = 000 ]'
check "https by bare address is refused" '[ "$(c -k -o /dev/null -w "%{http_code}" https://127.0.0.1:18443/ || true)" = 000 ]'
check "HTTP/3 is off" '[ -s "$T/h" ] && ! grep -qi "^alt-svc:.*h3" "$T/h"'
check "caddy runs as uid 1000" '[ "$(docker exec "$P-proxy" ps -o user,comm | awk '"'"'$2 == "caddy" {print $1}'"'"')" = 1000 ]'

# Accounts are told apart by their KDF iteration count; prelogin returns
# 600000 for an address with no account.
REGISTER='e=$1; it=$2
t=$(curl -s -X POST http://localhost:8080/identity/accounts/register/send-verification-email -H "Content-Type: application/json" -d "{\"email\":\"$e\",\"name\":\"t\"}")
curl -s -o /dev/null -w "%{http_code}" -X POST http://localhost:8080/identity/accounts/register/finish -H "Content-Type: application/json" \
 -d "{\"email\":\"$e\",\"emailVerificationToken\":\"$t\",\"masterPasswordHash\":\"fixture-not-a-hash-0000000000000000\",\"userSymmetricKey\":\"2.fx|fx|fx\",\"userAsymmetricKeys\":{\"publicKey\":\"fx\",\"encryptedPrivateKey\":\"2.fx|fx|fx\"},\"kdf\":0,\"kdfIterations\":$it}"'
register() { printf '%s\n' "$REGISTER" | docker exec -i "$P-vw" sh -s "$1" "$2"; }
prelogin() { docker exec "$P-vw" curl -s -X POST http://localhost:8080/identity/accounts/prelogin -H "Content-Type: application/json" -d "{\"email\":\"$1\"}"; }
start_vw() {
	# shellcheck disable=SC2086
	docker run -d --name "$P-vw" --network "$P" --network-alias vaultwarden $hard \
		-e ROCKET_PORT=8080 -e IP_HEADER=X-Real-IP -e DOMAIN=https://vault.test -v "$T/data:/data" "$VW" >/dev/null
	i=0; while [ $i -lt 30 ] && ! docker exec "$P-vw" curl -sf -o /dev/null http://localhost:8080/alive 2>/dev/null; do i=$((i + 1)); sleep 1; done
}
check "first account registered" '[ "$(register first@example.test 612345)" = 200 ]'
docker exec "$P-vw" /vaultwarden backup >/dev/null 2>&1
snap=$(cd "$T/data" && ls -1 db_*.sqlite3 2>/dev/null | tail -1)
check "vaultwarden snapshot made" '[ -n "$snap" ]'
docker exec "$P-vw" mkdir -p /data/attachments/x
name=$(docker run --rm $hard --network none -v "$T/data:/data:ro" -v "$T/out:/out" -e SNAPSHOT="$snap" "$IMG" bwgc backup)
check "backup job writes an archive" '[ -f "$T/out/$name" ]'
check "archive holds the database and the keys" 'tar -tzf "$T/out/$name" | grep -qx db.sqlite3 && tar -tzf "$T/out/$name" | grep -q rsa_key'
check "the archived database is the snapshot, not the live file" '[ "$(tar -xzOf "$T/out/$name" db.sqlite3 | cksum)" = "$(docker run --rm -v "$T/data:/data:ro" --entrypoint sh "$IMG" -c "cksum < /data/$snap")" ]'
plain=$name

key=$(docker run --rm --entrypoint age-keygen "$IMG" 2>/dev/null)
recipient=$(printf '%s\n' "$key" | sed -n 's/^# public key: //p')
printf '%s\n' "$key" > "$T/key"; chmod 644 "$T/key"
name=$(docker run --rm $hard --network none -v "$T/data:/data:ro" -v "$T/out:/out" -e SNAPSHOT="$snap" -e BACKUP_AGE_RECIPIENT="$recipient" "$IMG" bwgc backup)
check "encrypted backup is named .age" 'case "$name" in *.tar.gz.age) true ;; *) false ;; esac'
check "encrypted backup decrypts to the archive" 'docker run --rm --network none -v "$T/out:/out:ro" -v "$T/key:/key:ro" --entrypoint age "$IMG" -d -i /key "/out/$name" | tar -tz | grep -qx db.sqlite3'

# Restore the plain archive the way bwgc.sh restore does, onto a vault that
# gained a second account after the backup.
check "second account registered after the backup" '[ "$(register second@example.test 623456)" = 200 ]'
docker rm -f "$P-vw" >/dev/null
docker run --rm --user 0 -v "$T:/t" --entrypoint sh "$IMG" -c \
	"mv /t/data /t/data.before && mkdir /t/data && tar -xzf /t/out/$plain -C /t/data && rm -f /t/data/db.sqlite3-wal /t/data/db.sqlite3-shm && chown -R 1000:1000 /t/data"
start_vw
check "restored: the first account is back" 'prelogin first@example.test | grep -q 612345'
check "restored: the second account is gone" '! prelogin second@example.test | grep -q 623456'
check "restored: the attachment folder is back" '[ "$(docker run --rm -v "$T/data:/d:ro" --entrypoint sh "$IMG" -c "test -d /d/attachments/x && echo y")" = y ]'

: > "$T/fw0"; chmod 0644 "$T/fw0"
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" -e SIGNUPS_ALLOWED=false "$IMG" bwgc check 2>&1 || true)
check "check reports all good on a healthy host" '[ "$out" = "bwgc check: all good" ]'
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e DOMAIN=vault.test \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check flags open sign-ups" 'printf "%s" "$out" | grep -q "sign-ups are open: anyone who finds https://vault.test"'
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e SIGNUPS_ALLOWED=false \
	-e SETTINGS_PROBLEM= -e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check is quiet when the settings applied" '[ "$out" = "bwgc check: all good" ]'
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e SIGNUPS_ALLOWED=false \
	-e "SETTINGS_PROBLEM=line 4: not KEY=value" -e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check reports settings the host did not apply" 'printf "%s" "$out" | grep -q "vault-settings metadata was not applied.*line 4: not KEY=value"'
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=117 -e UPDATE_STRATEGY= "$IMG" bwgc check 2>&1 || true)
check "check flags an old COS and updates off" 'printf "%s" "$out" | grep -q "out of support" && printf "%s" "$out" | grep -q "automatic updates are off"'
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e UPDATE_ENGINE=active \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" -e SIGNUPS_ALLOWED=false "$IMG" bwgc check 2>&1 || true)
check "check is quiet when update-engine runs" '[ "$out" = "bwgc check: all good" ]'
out=$(docker run --rm $hard --network none -v "$T/fw0:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e UPDATE_ENGINE=inactive \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" -e SIGNUPS_ALLOWED=false "$IMG" bwgc check 2>&1 || true)
check "check flags a stopped update-engine and says how to fix it" 'printf "%s" "$out" | grep -q "update-engine is not running; if this VM was created with Secure Boot on, recreate it with .bwgc.sh upgrade-os."'
d() { date -u -d "@$(( $(date -u +%s) - $1 * 86400 ))" +%F; }
fwcheck() { # fwcheck <status lines>: the weekly check with these firewall status lines
	mkdir -p "$T/fw"; printf '%s\n' "$1" > "$T/fw/s"; chmod -R a+rX "$T/fw"
	docker run --rm $hard --network none -v "$T/fw/s:/fw:ro" \
		-e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e SIGNUPS_ALLOWED=false \
		-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true
}
out=$(fwcheck "bwgc cn ranges=5515 checked=$(d 2) changed=$(d 30)")
check "check is quiet about a country list the weekly job checked and that did not change" '[ "$out" = "bwgc check: all good" ]'
# As check.sh makes it before its chmod: 0600, owned by someone other than the check's uid 1000.
mkdir -p "$T/fwp"; fwp=$(mktemp "$T/fwp/bwgc-fw.XXXXXX"); echo "bwgc cn ranges=5515 checked=$(d 2) changed=$(d 2)" > "$fwp"
out=$(docker run --rm $hard --network none -v "$fwp:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e SIGNUPS_ALLOWED=false \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check flags a status file its user cannot read, instead of staying quiet" '[ "$(id -u)" = 1000 ] || printf "%s" "$out" | grep -q "could not read the country block status"'
chmod 0644 "$fwp"
out=$(docker run --rm $hard --network none -v "$fwp:/fw:ro" -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e SIGNUPS_ALLOWED=false \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "  and reads it once check.sh makes it 0644" 'printf "%s" "$out" | grep -q "the address list for cn changed on $(d 2)"'
out=$(docker run --rm $hard --network none -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e SIGNUPS_ALLOWED=false \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check flags a host that hands it no status file" 'printf "%s" "$out" | grep -q "no country block status"'
out=$(fwcheck "bwgc ? unreadable")
check "check flags a host that could not read which rules to look at" 'printf "%s" "$out" | grep -q "could not read from its metadata which countries are blocked"'
out=$(fwcheck "# countries: cn au
1.0.0.0/24")
check "check is quiet about what an older host hands it" '[ "$out" = "bwgc check: all good" ]'
out=$(fwcheck "bwgc cn ranges=5515 checked=$(d 2) changed=$(d 2)
bwgc ru ranges=8710 checked=$(d 2) changed=$(d 40)")
check "check reports a list that changed this week, and only that one, without calling it a problem" 'printf "%s\n" "$out" | sed -n 1p | grep -qx "bwgc check: all good" && printf "%s" "$out" | grep -q "the address list for cn changed on $(d 2); the firewall now drops HTTPS from its 5515 ranges" && ! printf "%s" "$out" | grep -q "list for ru"'
out=$(fwcheck "bwgc ru unreadable")
check "check flags a block rule it cannot read" 'printf "%s" "$out" | grep -q "could not read the firewall rule of the country block for ru"'
out=$(fwcheck "bwgc cn ranges=5515 checked=$(d 12) changed=$(d 40)")
check "check flags a weekly job that has stopped" 'printf "%s" "$out" | grep -q "the address list for cn was last refreshed on $(d 12): the weekly Cloud Run job has stopped"'
out=$(fwcheck "bwgc cn ranges=5515 checked=$(d 1) changed=$(d 40) kept=$(d 1) the list for cn covers 50% of all IPv4 addresses")
check "check flags a list the weekly job refused, with its reason" 'printf "%s" "$out" | grep -q "the weekly job kept the old firewall rules for cn: $(d 1) the list for cn covers 50% of all IPv4 addresses"'
check "verify refuses a tag" '! docker run --rm --network none "$IMG" bwgc verify-bwgc ghcr.io/a/b:1 >/dev/null 2>&1'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
