#!/bin/sh
# The cloud-config Terraform writes must equal what bwgc.sh writes for the same
# install, read as YAML. Needs terraform (or tofu), python3 with PyYAML, no cloud.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
tf=${TF:-terraform}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/v4"
cp -R "$here/../host" "$here/../release.env" "$here/../vault-settings.env" "$here/../lib-cloud-config.sh" "$here/../bwgc.sh" "$tmp/v4/"
mkdir "$tmp/v4/terraform"; cp "$here"/*.tf "$tmp/v4/terraform/"
printf 'terraform {\n  backend "local" {}\n}\n' > "$tmp/v4/terraform/backend_override.tf"
cd "$tmp/v4/terraform"
"$tf" init -input=false -no-color >/dev/null

pass=0; fail=0
check() { # check <name> <terraform -var args...> -- <bwgc.sh args...>
	name=$1; shift; tfargs=; while [ "$1" != -- ]; do tfargs="$tfargs $1"; shift; done; shift
	# shellcheck disable=SC2086
	echo 'jsonencode(local.cloud_config)' | "$tf" console -no-color -var project=p $tfargs > "$tmp/tf.json"
	sh "$tmp/v4/bwgc.sh" print-cloud-config "$@" > "$tmp/sh.yaml"
	if python3 - "$tmp/tf.json" "$tmp/sh.yaml" <<'PY'
import json, sys, yaml
tf = yaml.safe_load(json.loads(json.loads(open(sys.argv[1]).read())))
sh = yaml.safe_load(open(sys.argv[2]))
if tf != sh:
    for k in sh:
        if tf.get(k) != sh.get(k):
            a, b = tf.get(k), sh.get(k)
            if isinstance(a, list) and isinstance(b, list):
                for i, (x, y) in enumerate(zip(a, b)):
                    if x != y:
                        if isinstance(x, dict):
                            for kk in set(x) | set(y):
                                if x.get(kk) != y.get(kk):
                                    xs, ys = str(x.get(kk)), str(y.get(kk))
                                    j = next((n for n in range(min(len(xs), len(ys))) if xs[n] != ys[n]), min(len(xs), len(ys)))
                                    print(k, i, kk, 'at', j, repr(xs[j-80:j+80]), '\n   !=', repr(ys[j-80:j+80]))
                        else: print(k, i, repr(x)[:300], '\n   !=', repr(y)[:300])
                        break
                if len(a) != len(b): print(k, 'lengths', len(a), len(b))
            else: print(k, 'differs')
    sys.exit(1)
PY
	then pass=$((pass + 1)); echo "ok   $name"; else fail=$((fail + 1)); echo "FAIL $name"; fi
}

D='ghcr.io/dadatuputi/bitwarden_gcloud@sha256:0000000000000000000000000000000000000000000000000000000000000000'
check defaults -var domain=vault.example.com -var email=you@example.com -var bwgc_initial=$D -var local_backups_only=true \
	-- --domain vault.example.com --email you@example.com
check options -var domain=v.example.org -var email=internal -var name=pw -var tag=pwtag -var acme_ca=https://ca.example/dir \
	-var bwgc_initial=$D -var local_backups_only=true -var backup_keep=3 -var backup_retention_days=30 \
	-var backup_time=04:30 -var reboot_time=05:15 -var vaultwarden_delay_days=0 -var backup_age_recipient=age1abc \
	-- --domain v.example.org --email internal --name pw --tag pwtag --acme-ca https://ca.example/dir \
	--backup-days 30 --backup-keep 3 --backup-time 04:30 --reboot-time 05:15 --vaultwarden-delay-days 0 --age-recipient age1abc
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
