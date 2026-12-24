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

docker exec "$P-vw" /vaultwarden backup >/dev/null 2>&1
snap=$(cd "$T/data" && ls -1 db_*.sqlite3 2>/dev/null | tail -1)
check "vaultwarden snapshot made" '[ -n "$snap" ]'
mkdir -p "$T/data/attachments/x" 2>/dev/null || true
name=$(docker run --rm $hard --network none -v "$T/data:/data:ro" -v "$T/out:/out" -e SNAPSHOT="$snap" "$IMG" bwgc backup)
check "backup job writes an archive" '[ -f "$T/out/$name" ]'
check "archive holds the database and the keys" 'tar -tzf "$T/out/$name" | grep -qx db.sqlite3 && tar -tzf "$T/out/$name" | grep -q rsa_key'

key=$(docker run --rm --entrypoint age-keygen "$IMG" 2>/dev/null)
recipient=$(printf '%s\n' "$key" | sed -n 's/^# public key: //p')
printf '%s\n' "$key" > "$T/key"; chmod 644 "$T/key"
name=$(docker run --rm $hard --network none -v "$T/data:/data:ro" -v "$T/out:/out" -e SNAPSHOT="$snap" -e BACKUP_AGE_RECIPIENT="$recipient" "$IMG" bwgc backup)
check "encrypted backup is named .age" 'case "$name" in *.tar.gz.age) true ;; *) false ;; esac'
check "encrypted backup decrypts to the archive" 'docker run --rm --network none -v "$T/out:/out:ro" -v "$T/key:/key:ro" --entrypoint age "$IMG" -d -i /key "/out/$name" | tar -tz | grep -qx db.sqlite3'

out=$(docker run --rm $hard --network none -e HOST_VERSION=1 -e COS_MILESTONE=133 -e UPDATE_STRATEGY=update_enabled \
	-e LAST_UPDATE_OK="$(date -u +%s)" -e LAST_BACKUP_OK="$(date -u +%s)" "$IMG" bwgc check 2>&1 || true)
check "check reports all good on a healthy host" '[ "$out" = "bwgc check: all good" ]'
out=$(docker run --rm $hard --network none -e HOST_VERSION=1 -e COS_MILESTONE=117 -e UPDATE_STRATEGY= "$IMG" bwgc check 2>&1 || true)
check "check flags an old COS and updates off" 'printf "%s" "$out" | grep -q "out of support" && printf "%s" "$out" | grep -q "automatic updates are off"'
check "verify refuses a tag" '! docker run --rm --network none "$IMG" bwgc verify-bwgc ghcr.io/a/b:1 >/dev/null 2>&1'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
