# Move from v3 to v4

`migrate` builds a v4 instance next to your v3 one and moves the data disk and address to it.
The v3 instance is stopped, not deleted, so you can go back with one command.

## Before you start

- Your vault must be on a data disk mounted at `/mnt/disks/bwgc`. A v3 install that keeps it
  on the boot disk runs `utilities/migrate-to-data-disk.sh` first.
- If you use the Cloudflare tunnel, v4 serves through Caddy on ports 80 and 443 instead. Pass
  `--drop-tunnel`, and point your DNS record at the instance's address rather than the tunnel.
- If backups go out by mail or rclone, v4 sends them to a Cloud Storage bucket instead. Pass
  `--drop-backup-method`.
- ddclient and Watchtower are gone: the address is now reserved, so the DNS record never needs
  updating, and the host updates its own images.
- fail2ban does not carry over; see [Why there is no fail2ban](../README.md#no-fail2ban-in-v40).
  The country block moves into VPC firewall rules.

## Migrate

From Cloud Shell, in a fresh clone:

```sh
v4/bwgc.sh migrate --instance bitwarden --zone ZONE --alert-email you@example.com
```

`--alert-email` sets up Google's outage alert (see [install](install.md)); leave it out to skip it.

It:

1. takes a backup on the v3 instance and downloads it to `./bwgc-backups/`
2. carries over your domain, email, SMTP, admin token, push and other Vaultwarden settings,
   the backup alert address, and v3's `COUNTRIES` block as VPC firewall rules. Passwords and
   tokens go to Secret Manager, not the disk; the rest goes to the `vault-settings` metadata,
   which you can edit in the Cloud console afterwards
3. stops v3, reserves its address if it was ephemeral, moves the data disk and the address to a
   new instance, `bitwarden-v4` (or `--name`), and waits until the vault answers
4. on any failure, gives the disk and address back to v3 and starts it

Log in from a client and check your items. Your certificate, accounts and attachments are
the same ones.

## Go back to v3

```sh
v4/bwgc.sh rollback --instance bitwarden-v4 --to bitwarden --zone ZONE
```

This moves the disk and address back and starts v3, which then pulls its newest images. Data
written while v4 ran stays. v4's country block rules are removed;
v3's own country block works as before.

## Clean up

When v4 has run for a few days and a backup has reached the bucket (`bwgc.sh status`):

```sh
gcloud compute instances delete bitwarden --zone ZONE
```
