#!/bin/sh
# The weekly check's alert mail through Mailpit, a mail catcher, with a
# certificate from a throwaway CA and a login, over STARTTLS and implicit TLS.
#   tests/mail.sh IMAGE
set -eu
IMG=${1:?image}
MAILPIT=axllent/mailpit:v1.35.1@sha256:1f1a10999bb1ff72519f4d2693b1e08d878dd90f3beeb6abb5ecf1889f960721
P=bwgcmail$$; T=$(mktemp -d)
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }
cleanup() {
	docker rm -f "$P-starttls" "$P-tls" >/dev/null 2>&1 || true
	docker network rm "$P" >/dev/null 2>&1 || true
	rm -rf "$T"
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=bwgc-test-ca -keyout "$T/ca.key" -out "$T/ca.pem" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=mail.test -keyout "$T/mail.key" -out "$T/mail.csr" 2>/dev/null
printf 'subjectAltName=DNS:*.mail.test\n' > "$T/ext"
openssl x509 -req -in "$T/mail.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial -days 1 -extfile "$T/ext" -out "$T/mail.pem" 2>/dev/null
PW='pa"ss\w0rd$x'	# Mailpit's password file takes no spaces
printf 'alerts:%s\n' "$PW" > "$T/auth"
chmod 644 "$T"/*
docker network create "$P" >/dev/null

mailpit() { # mailpit <name> <api port> <tls flag>
	docker run -d --name "$P-$1" --network "$P" --network-alias "$1.mail.test" -p "127.0.0.1:$2:8025" \
		-v "$T:/t:ro" "$MAILPIT" --smtp-tls-cert /t/mail.pem --smtp-tls-key /t/mail.key "$3" \
		--smtp-auth-file /t/auth >/dev/null
}
mailpit starttls 18025 --smtp-require-starttls
mailpit tls 18026 --smtp-require-tls
sleep 3

# check <security> <host> [extra docker run args]: a check that finds problems, so it mails
alert() {
	sec=$1; host=$2; shift 2
	docker run --rm --network "$P" --user 1000:1000 --read-only --cap-drop ALL --tmpfs /tmp \
		-v "$T/ca.pem:/ca.pem:ro" -e CURL_CA_BUNDLE=/ca.pem "$@" \
		-e HOST_VERSION=1 -e COS_MILESTONE=117 -e UPDATE_STRATEGY= -e DOMAIN=vault.test \
		-e SMTP_HOST="$host" -e SMTP_PORT=1025 -e SMTP_SECURITY="$sec" -e SMTP_FROM=vault@example.test \
		-e SMTP_USERNAME=alerts -e ALERT_EMAIL=me@example.test "$IMG" bwgc check > "$T/out" 2>&1 || true
}
count() { curl -s --noproxy '*' "http://127.0.0.1:$1/api/v1/messages" | sed -n 's/.*"messages_count":\([0-9]*\).*/\1/p'; }
subject() { curl -s --noproxy '*' "http://127.0.0.1:$1/api/v1/messages" | sed -n 's/.*"Subject":"\([^"]*\)".*/\1/p'; }

alert starttls starttls.mail.test -e SMTP_PASSWORD="$PW"
check "STARTTLS with a login delivers the alert" '[ "$(count 18025)" = 1 ]'
check "  with the subject naming the vault" 'subject 18025 | grep -q "needs attention (vault.test)"'
check "  and the check names the problem" 'grep -q "automatic updates are off" "$T/out"'

alert force_tls tls.mail.test -e SMTP_PASSWORD="$PW"
check "implicit TLS with a login delivers the alert" '[ "$(count 18026)" = 1 ]'

alert starttls starttls.mail.test -e SMTP_PASSWORD=wrong
check "a wrong password delivers nothing and says so" '[ "$(count 18025)" = 1 ] && grep -q "could not send the alert" "$T/out"'

docker run --rm --network "$P" --user 1000:1000 --read-only --cap-drop ALL --tmpfs /tmp \
	-e HOST_VERSION=1 -e COS_MILESTONE=117 -e UPDATE_STRATEGY= -e DOMAIN=vault.test \
	-e SMTP_HOST=starttls.mail.test -e SMTP_PORT=1025 -e SMTP_SECURITY=starttls -e SMTP_FROM=vault@example.test \
	-e SMTP_USERNAME=alerts -e SMTP_PASSWORD="$PW" -e ALERT_EMAIL=me@example.test "$IMG" bwgc check > "$T/out" 2>&1 || true
check "a certificate the image does not trust delivers nothing" '[ "$(count 18025)" = 1 ] && grep -q "could not send the alert" "$T/out"'

alert off starttls.mail.test -e SMTP_PASSWORD="$PW"
check "no TLS with a login sends nothing" '[ "$(count 18025)" = 1 ] && grep -q "would send the mail login in clear" "$T/out"'

printf '%s' "$PW" > "$T/pw"; chmod 644 "$T/pw"
docker run --rm --network "$P" --user 1000:1000 --read-only --cap-drop ALL --tmpfs /tmp \
	-v "$T/ca.pem:/ca.pem:ro" -e CURL_CA_BUNDLE=/ca.pem -e DOMAIN=vault.test -v "$T/pw:/run/secrets/SMTP_PASSWORD:ro" \
	-e SMTP_HOST=tls.mail.test -e SMTP_PORT=1025 -e SMTP_SECURITY=force_tls -e SMTP_FROM=vault@example.test \
	-e SMTP_USERNAME=alerts -e SMTP_PASSWORD_FILE=/run/secrets/SMTP_PASSWORD -e ALERT_EMAIL=me@example.test "$IMG" bwgc mail-test 482913 > "$T/out" 2>&1 || true
check "mail-test delivers its code with the password read from a file, as the host passes it" '[ "$(count 18026)" = 2 ] && curl -s --noproxy "*" "http://127.0.0.1:18026/api/v1/messages" | grep -q "The code is 482913"'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
