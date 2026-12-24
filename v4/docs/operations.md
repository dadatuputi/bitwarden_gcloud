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
  sign-ups, no recent
  backup or upload, no recent image update check, OS updates turned off, an OS release near the
  end of its support, or backups outgrowing the free 5 GB

## Commands

```sh
v4/bwgc.sh status --instance bwgc --zone ZONE           # units, images, last backup, last check
v4/bwgc.sh env --instance bwgc --zone ZONE show           # Vaultwarden settings, secrets hidden
v4/bwgc.sh env --instance bwgc --zone ZONE set KEY=VALUE  # change and restart Vaultwarden
v4/bwgc.sh env --instance bwgc --zone ZONE unset KEY
v4/bwgc.sh countries --instance bwgc --zone ZONE cn,au     # drop HTTPS from these countries
v4/bwgc.sh mail --instance bwgc --zone ZONE                # set up mail and prove it with a code
```

Passwords, tokens and keys set with `env` go to the Secret Manager secret `bwgc-secrets`, which
only the vault's service account can read; the host reads it into memory at each vault start.
Each change leaves one version and destroys the older ones, so it stays in the free six.

Any [Vaultwarden setting](https://github.com/dani-garcia/vaultwarden/blob/main/.env.template)
works with `env set`. `ALERT_EMAIL` is where the weekly check sends mail, through the same
`SMTP_*` settings Vaultwarden uses.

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

COS updates within its release family by itself. Once a year or so, move to the next LTS family:

```sh
v4/bwgc.sh upgrade-os --instance bwgc --zone ZONE
```

This builds a new instance on the newest family with the current host configuration, moves the
data disk and address to it, and leaves the old one stopped. If the new one is not healthy, the
old one gets its disk and address back and starts again. Delete the old instance when you are
satisfied, or pass `--delete-old`.

## Country block

```sh
v4/bwgc.sh countries --instance bwgc --zone ZONE cn,au    # block, or bring the lists up to date
v4/bwgc.sh countries --instance bwgc --zone ZONE          # show
v4/bwgc.sh countries --instance bwgc --zone ZONE off      # unblock
```

Free VPC firewall rules (`bwgc-block-<country>-<n>`, priority 900, ahead of the allow rules at
1000) drop HTTPS from those countries before it reaches the instance, so scanners there get no
reply and cause no billed outbound traffic. The ranges come from ipdeny.com's aggregated
lists, fetched where you run the command, and are recorded on the data disk. The weekly check
fetches the lists again and mails you when a country has more than 2% new ranges; run the
same command again to update the rules. One instance per project can use the block.

