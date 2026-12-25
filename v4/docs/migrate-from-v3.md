# Upgrade to v4 from any earlier version

One command upgrades every earlier bitwarden_gcloud install, from the first release in 2020 to
v3.3.0. You don't need to update the old install first. `migrate` looks at the old instance,
shows what it found and what will change, and asks before touching anything. Then it backs up,
builds a v4 instance next to the old one and moves your address to it. The old instance is
stopped, not deleted, so you can go back with one command.

## Run it

From Cloud Shell, in a fresh clone of this branch:

```sh
v4/bwgc.sh migrate --instance bitwarden --zone ZONE --alert-email you@example.com
```

`--instance` is your current instance. `--alert-email` sets up Google's outage alert (see
[install](install.md)); leave it out to skip it. Add `--yes` to run without prompts.

## What it finds and what it does

It reads the old vault's own containers, so it works whichever version you cloned and however
you ran compose. It prints:

- your domain, how big the vault is and which Vaultwarden it runs
- the settings it carries: mail, admin token, sign-ups, push, YubiKey and the rest. Passwords
  and tokens go to Secret Manager; the others go to the `vault-settings` metadata, which you can
  edit in the Cloud console afterwards
- the country block, which becomes VPC firewall rules
- what is dropped: fail2ban, ddclient and Watchtower. The address is reserved, so DNS never
  needs updating, and v4 updates itself
- any files you edited in the old checkout, such as the Caddyfile or `docker-compose.yml`.
  These are not carried; v4 does the same jobs in its own way

Then it:

1. backs up the vault and downloads the backup to `./bwgc-backups/`
2. moves the data to a data disk:
   - **installs from v3.0 on**, which keep the vault on a data disk at `/mnt/disks/bwgc`: that
     disk moves to the new instance
   - **older installs**, which keep the vault on the boot disk: a new data disk gets a copy, and
     the old boot disk keeps the original
3. stops the old instance, reserves its address if it was ephemeral, and starts v4 with the
   disk and the address
4. on any failure, puts the old instance back as it was and starts it

Log in from a client and check your items. Your accounts and attachments come across as they
are. Vaultwarden upgrades its database on the first start, however old it is.

## Cases that need a decision

These stop a run with `--yes` until you add the flag. Without `--yes`, the prompt explains them.

- **Cloudflare Tunnel** (`--drop-tunnel`). v4 has no tunnel. After the upgrade, the vault
  answers on the instance's own address on ports 80 and 443, and Cloudflare Access rules no longer
  apply to it. It is unreachable until you change DNS: in Cloudflare, replace the tunnel's record
  for your domain with an A record to the address `migrate` prints, with the proxy off (DNS
  only). Google stops billing the traffic to Cloudflare, which it charges with no free
  allowance.
- **Backups by mail or rclone** (`--drop-backup-method`). v4 sends backups to a Cloud Storage
  bucket instead.

## What can't be carried

- Your own edits to the old checkout. `migrate` lists them; move anything you still need into
  `vault-settings` by hand.
- fail2ban; see [Why there is no fail2ban](../README.md#no-fail2ban-in-v40).
- An install whose vault container isn't running, or isn't named `bitwarden`. Start the old
  vault first.

## Go back

```sh
v4/bwgc.sh rollback --instance bitwarden-v4 --to bitwarden --zone ZONE
```

This stops v4, gives the address back and starts the old instance.

- **From v3.0 on**, the data disk moves back too, so changes made while v4 ran are kept. v3
  then pulls its newest images.
- **Older installs** start from their own boot disk, as they were before the upgrade. Changes
  made while v4 ran stay on v4's data disk, which is kept.

v4's country block rules are removed. The old country block works as before.

## Clean up

When v4 has run for a few days and a backup has reached the bucket (`bwgc.sh status`), delete
the old instance. Until you do, its boot disk counts against the free 30 GB.

```sh
gcloud compute instances delete bitwarden --zone ZONE
```

From v3.0 on, the old checkout also stays on the data disk for rollback, and its `.env` still holds
your secrets. Once the old instance is gone, delete it:

```sh
gcloud compute ssh bitwarden-v4 --zone ZONE --tunnel-through-iap \
    --command 'sudo rm -rf /mnt/disks/bwgc/bitwarden_gcloud'
```

## How it was tested

- In CI, on every change: the check and the conversion run against each version of
  `docker-compose.yml` and `.env.template` from v3.3.0 back to 2020 (`v4/tests/legacy.sh`).
- On Google Cloud: a full upgrade and rollback from each kind of install, each starting on a
  Vaultwarden of its time (`v4-gce-test.sh --old`):

| Kind | Commit | Starts on | Vault on |
|---|---|---|---|
| v3.3.0 | v3.3.0 | current images | data disk |
| v3.3.0 with the tunnel | v3.3.0 | current images | data disk |
| January 2026 | 26afb58 | Vaultwarden 1.35.1 | boot disk |
| November 2023 to 2025 | 3126460 | Vaultwarden 1.30.1 | boot disk |
| April 2023 | df14647 | Vaultwarden 1.28.1 | boot disk |
| April 2021 | a0b1c16 | Vaultwarden 1.21.0 | boot disk |
| June 2020 | 9095f00 | bitwarden_rs 1.15.1 | boot disk |
