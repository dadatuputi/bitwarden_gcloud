# Install v4

You need a Google Cloud project with billing turned on (the e2-micro, 15 GB disk and
bucket fit the free tier in us-west1, us-central1 and us-east1), a domain name, and
Cloud Shell or any machine where `gcloud` is signed in.

```sh
git clone https://github.com/dadatuputi/bitwarden_gcloud.git
cd bitwarden_gcloud
v4/bwgc.sh install --domain vault.example.com --email you@example.com --zone us-east1-b
```

The script shows what it will create and asks before it starts:

- a service account with no project roles, allowed only to create objects in the backup bucket
- a bucket, `gs://bwgc-backups-PROJECT`, that the instance can add to but not read, list or
  empty. No backup can be deleted for 30 days, and each is deleted after 90
- a firewall rule for ports 80 and 443, and SSH from Identity-Aware Proxy only
- a static address, a 15 GB data disk and an e2-micro on the newest Container-Optimized OS LTS
- a Cloud Monitoring uptime check on `https://DOMAIN/alive` that mails `--alert-email` (by
  default your `--email`) when the vault stops answering or its certificate is not valid. It is
  set up once `https://DOMAIN` reaches the vault; if your DNS record isn't there yet, `install`
  prints the `bwgc.sh status --instance NAME --alert-email ADDR` line that sets it up later.
  Uptime checks and their alerts are free at this size

When it finishes it prints the address. Point an A record for your domain at it; Caddy
gets a Let's Encrypt certificate as soon as the name resolves.

Then set up mail, so Vaultwarden can send invitations and the weekly check can reach you.
`install` offers this when it finishes; you can also run it any time:

```sh
v4/bwgc.sh mail --instance bwgc --zone us-east1-b
```

It asks for your SMTP server, port, user name, password (not shown) and addresses, stores the
password in Secret Manager and the rest in the vault's settings, restarts the vault, and mails
a six-digit code through the vault's own mail settings. Mail works once you type the code back.

Then create your account and close sign-ups. Until you close them, anyone who finds the name
can create an account, and the weekly check mails you about it. In the Cloud console, open
Compute Engine, VM instances, `bwgc`, Edit, and under Metadata change `SIGNUPS_ALLOWED=true` to
`false` in `vault-settings`, then Save. Or from Cloud Shell:

```sh
v4/bwgc.sh env --instance bwgc --zone us-east1-b set SIGNUPS_ALLOWED=false
```

## Options

| Option | Default | What |
|---|---|---|
| `--name` | `bwgc` | instance name; the disk is `NAME-data` |
| `--alert-email` | `--email` | who hears about an outage; with `--email internal`, no outage alert |
| `--disk-size` | `15GB` | data disk size |
| `--bucket` / `--no-bucket` | `bwgc-backups-PROJECT` | where backups go; `--no-bucket` keeps them on the disk only |
| `--bucket-retention-days` | `30` | no one can delete a backup younger than this (0 turns the lock off) |
| `--backup-days` | `90` | the bucket deletes backups older than this |
| `--age-recipient` | none | encrypt backups to this [age](https://age-encryption.org) public key |
| `--backup-time` | `02:00` | daily backup, UTC |
| `--backup-keep` | `7` | local copies kept on the data disk |
| `--reboot-time` | `06:00` | when the host reboots into a staged OS update, UTC |
| `--vaultwarden-delay-days` | `3` | wait this long after a Vaultwarden release before taking it |
| `--no-static-ip` | | use an ephemeral address |
| `--no-iap` | | SSH through the instance's own address instead of IAP |
| `--project`, `--account` | gcloud's | which project and account to use |
| `--yes` | | don't ask before changing anything |

Keep the age private key somewhere other than the vault; without it the backups cannot be read.
