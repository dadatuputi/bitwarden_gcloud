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

out=$(docker run --rm $hard --network none -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check reports all good on a healthy host" '[ "$out" = "bwgc check: all good" ]'
out=$(docker run --rm $hard --network none -e HOST_VERSION=1 -e COS_MILESTONE=117 -e UPDATE_STRATEGY= "$IMG" bwgc check 2>&1 || true)
check "check flags an old COS and updates off" 'printf "%s" "$out" | grep -q "out of support" && printf "%s" "$out" | grep -q "automatic updates are off"'
ok_env="-e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled -e LAST_UPDATE_OK=$(date -u +%s) -e LAST_BACKUP_OK=$(date -u +%s) -e COUNTRIES=CN,au -e LAST_COUNTRYBLOCK_OK=$(date -u +%s)"
fwcheck() { docker run --rm $hard --network none $ok_env "$@" "$IMG" bwgc check 2>&1 || true; }
# shellcheck disable=SC2086
check "check is quiet when the firewall blocks the same countries" '[ "$(fwcheck -e "FIREWALL_COUNTRIES=cn au" -e FIREWALL_RANGES=1000 -e FIREWALL_MISSING=20)" = "bwgc check: all good" ]'
check "check flags a firewall that blocks other countries" 'fwcheck -e "FIREWALL_COUNTRIES=cn" -e FIREWALL_RANGES=1000 | grep -q "firewall blocks cn, not cn au"'
check "check flags a firewall with no country block" 'fwcheck | grep -q "firewall blocks no countries"'
check "check flags firewall lists that fell behind" 'fwcheck -e "FIREWALL_COUNTRIES=cn au" -e FIREWALL_RANGES=1000 -e FIREWALL_MISSING=21 | grep -q "21 address ranges"'
check "verify refuses a tag" '! docker run --rm --network none "$IMG" bwgc verify-bwgc ghcr.io/a/b:1 >/dev/null 2>&1'

# Country block, with lists served from here: "xa" holds the address the test
# connects from (Docker's gateway), on a later rule line; "xb" does not.
mkdir -p "$T/lists"
{ i=0; while [ $i -lt 100 ]; do echo "198.51.$i.0/24"; i=$((i + 1)); done; echo 172.16.0.0/12; echo 10.0.0.0/8; echo 192.168.0.0/16; } > "$T/lists/xa-aggregated.zone"
echo 203.0.113.0/24 > "$T/lists/xb-aggregated.zone"
python3 -m http.server 18099 --bind 127.0.0.1 --directory "$T/lists" >/dev/null 2>&1 &
srv=$!
sleep 1
cb() { # cb <countries>
	docker run --rm --network host $hard --tmpfs /tmp -e HOME=/tmp -e XDG_DATA_HOME=/tmp -e XDG_CONFIG_HOME=/tmp \
		-e COUNTRIES="$1" -e DOMAIN=vault.test -e EMAIL=internal -e NO_PROXY='*' -e no_proxy='*' \
		-e COUNTRYBLOCK_V4_URL=http://127.0.0.1:18099 -e COUNTRYBLOCK_V6_URL=http://127.0.0.1:18099/none \
		-v "$T/caddy/custom:/etc/caddy/custom" "$IMG" bwgc countryblock
}
cbfile() { docker run --rm -v "$T/caddy/custom:/c:ro" --entrypoint cat "$IMG" /c/countryblock.caddy 2>/dev/null || true; }
alive() { c -k -o /dev/null -w '%{http_code}' --resolve vault.test:18443:127.0.0.1 https://vault.test:18443/alive || true; }
restart_proxy() { docker restart "$P-proxy" >/dev/null; sleep 4; }
out=$(cb "XB" 2>&1 || true)
check "country block writes rules ($out)" '[ -f "$T/caddy/custom/countryblock.caddy" ]'
restart_proxy
check "a country the client is not in still gets through" '[ "$(alive)" = 200 ]'
out=$(cb "xb, XA" 2>&1 || true)
check "rules span several lines" '[ "$(cbfile | grep -c remote_ip)" -gt 1 ]'
restart_proxy
check "a client in a blocked country is dropped" '[ "$(alive)" = 000 ]'
check "plain http to a blocked client is still redirected (ACME challenges pass)" '[ "$(c -o /dev/null -w "%{http_code}" --resolve vault.test:18080:127.0.0.1 http://vault.test:18080/.well-known/acme-challenge/x || true)" != 000 ]'
out=$(cb "zz" 2>&1 || true)
check "an unknown country keeps the previous rules" 'cbfile | grep -q "^# countries: xb xa$"'
out=$(cb "" 2>&1 || true)
check "COUNTRIES empty turns it off" '[ ! -e "$T/caddy/custom/countryblock.caddy" ]'
restart_proxy
check "served again once off" '[ "$(alive)" = 200 ]'
kill "$srv" 2>/dev/null || true

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
