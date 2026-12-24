#!/bin/sh
# The v3 .env the tests use: .env.template with test values.
#   v4/tests/v3-env.sh DOMAIN > .env
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
sed "s/^DOMAIN=.*/DOMAIN=$1/; s/^EMAIL=.*/EMAIL=internal/" "$ROOT/.env.template"
cat <<'END'

BACKUP=local
SIGNUPS_ALLOWED=true
SMTP_HOST=smtp.example.com
SMTP_FROM=vault@example.test
SMTP_USERNAME=bwgctest
SMTP_PASSWORD='pa ss"w$rd#1'
END
