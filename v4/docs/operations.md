# Run v4

Nothing needs doing day to day. The host:

- installs Container-Optimized OS updates as Google ships them and reboots into them at
  `--reboot-time`
- checks for new images every day around 03:00 UTC: it pulls the bwgc image only when its
  cosign signature comes from this repository's release workflow, and Vaultwarden only when it
  carries GitHub's build attestation from `dani-garcia/vaultwarden`. If the new container is
  not healthy within a few minutes, it goes back to the previous one
- backs up daily and uploads to the bucket
- is watched by a Google uptime check, which mails you within about half an hour when the vault
  stops answering, even if the instance is down
- checks itself every Monday and sends mail to `ALERT_EMAIL` when something is wrong: open
  sign-ups, settings it could not apply, no recent
  backup or upload, no recent image update check, OS updates turned off, an OS release near the
  end of its support, or backups outgrowing the free 5 GB

## Commands

```sh
v4/bwgc.sh status --instance bwgc --zone ZONE           # units, images, last backup, last check
v4/bwgc.sh env --instance bwgc --zone ZONE show           # the settings in use, secrets hidden
v4/bwgc.sh env --instance bwgc --zone ZONE set KEY=VALUE  # change, and wait until the vault runs with it
v4/bwgc.sh env --instance bwgc --zone ZONE unset KEY
v4/bwgc.sh countries --instance bwgc --zone ZONE cn,au     # drop HTTPS from these countries
v4/bwgc.sh mail --instance bwgc --zone ZONE                # set up mail and prove it with a code
```

Passwords, tokens and keys set with `env` go to the Secret Manager secret `bwgc-secrets`, which
only the vault's service account can read; the host reads it into memory at each vault start.
Each change leaves one version and destroys the older ones, so it stays in the free six.

## Settings

Everything else is the instance's `vault-settings` metadata, which you can edit in the Cloud
console (Compute Engine, VM instances, the vault, Edit, Metadata) or with `env set`. It holds
`KEY=value` lines with a hint above each: `DOMAIN`, `EMAIL` (Let's Encrypt, or `internal`) and
`ACME_CA` for Caddy, and any [Vaultwarden setting](https://github.com/dani-garcia/vaultwarden/blob/main/.env.template)
for the vault. `ALERT_EMAIL` is where the weekly check sends mail, through the same `SMTP_*`
settings Vaultwarden uses. Write values without quotes.

When you save, the host restarts Vaultwarden, and Caddy too if `DOMAIN`, `EMAIL` or `ACME_CA`
changed. Before a new domain, point its DNS A record at the vault, or Caddy cannot get its
certificate. The host checks every line first. If one is wrong, or Vaultwarden refuses to start
with the settings, the vault keeps running on the last settings it was healthy with, and the
weekly check mails you which line is wrong (`bwgc.sh env set` tells you at once). Fix it and
save again.

## Restore a backup

```sh
gcloud storage ls gs://bwgc-backups-PROJECT/
v4/bwgc.sh restore --instance bwgc --zone ZONE --from gs://bwgc-backups-PROJECT/bwgc-20270101T020000Z.tar.gz
# an encrypted backup:
v4/bwgc.sh restore --instance bwgc --zone ZONE --from gs://.../bwgc-...tar.gz.age --age-identity key.txt
```

The current data stays on the disk beside the restored copy. If Vaultwarden does not come up
healthy on the backup, the previous data is put back.

## Move to a newer OS release

COS updates within its release family by itself. After each update, Shielded VM integrity monitoring logs a late-boot validation failure in Cloud Logging, because it compares against the boot before the update. That is expected and changes nothing. The weekly check mails if COS's updater is not running. Once a year or so, move to the next LTS family:

```sh
v4/bwgc.sh upgrade-os --instance bwgc --zone ZONE
```

This builds a new instance on the newest family with the current host configuration, moves the
data disk and address to it, and leaves the old one stopped. If the new one is not healthy, the
old one gets its disk and address back and starts again. Delete the old instance when you are
satisfied, or pass `--delete-old`.

## Country block

```sh
v4/bwgc.sh countries --instance bwgc --zone ZONE cn,au    # block; the lists then refresh weekly
v4/bwgc.sh countries --instance bwgc --zone ZONE          # show
v4/bwgc.sh countries --instance bwgc --zone ZONE off      # unblock
```

Free VPC firewall rules (`bwgc-block-<country>-<n>`, priority 900, ahead of the allow rules at
1000) drop HTTPS from those countries before it reaches the instance, so scanners there get no
reply and cause no billed outbound traffic. The ranges come from ipdeny.com's aggregated
lists. The command writes the rules, then sets up the weekly refresh: a Cloud Run job named
`bwgc-countries`, run by its own service account (custom role `bwgcCountryBlock`, granted with an
IAM condition so it reaches only rules named `bwgc-block-*`) and started by a Cloud Scheduler
job every Sunday at 03:17 UTC. The vault's account gets `bwgcFirewallReader` (read one rule by
name, under the same condition), and the instance's `bwgc-country-rules` metadata names the
rules, so that its Monday check can read the status line the job leaves on each country's
first rule, and mail you when a list changed,
when the job kept the old rules because a list looked wrong, or when the job stopped running.
A list that looked wrong leaves every rule as it was. To accept a list that really grew by
half, run `BWGC_CB_FORCE=1 v4/bwgc.sh countries ...`. The job's log is in the Cloud console
under Cloud Run, Jobs. The job runs the `google/cloud-sdk:alpine` digest current when you last
ran `countries`; run it again now and then to move to Google's newer one. Its only work is
firewall API calls, so an older gcloud does no harm. `countries ... off` and `rollback` delete the job, the schedule and the
job's account, and take both grants back; the two custom roles stay, granting nothing.
One instance per project can use the block.

