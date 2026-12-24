# bitwarden_gcloud v4 (work in progress)

Not released. Nothing here is published under a tag that existing installs follow.

v4 runs Vaultwarden on a Container-Optimized OS e2-micro with two containers and no
compose, Watchtower, fail2ban or privileged containers (the country block is an opt-in Google firewall rule):

- `vaultwarden`: the upstream image, pinned by digest.
- `bwgc`: stock Caddy plus the backup, check and image-verification jobs.

Both run as uid 1000 with a read-only root, no capabilities and no access to the
metadata server. systemd timers on the host:

- update the images daily, verifying each one first (cosign signature for bwgc,
  GitHub build attestation for Vaultwarden), and go back when the new one is unhealthy
- back up to a local directory and to a Cloud Storage bucket the instance can write
  but not read, list or delete
- check the host weekly and send mail when something is wrong
- reboot into a staged COS update

The timers take turns (one lock), so an update, a backup and a reboot never overlap. Google
watches the vault from outside with an uptime check and mails you when it stops answering.

COS keeps patching itself (`cos-update-strategy=update_enabled`), so nobody has to pull
from git to stay patched.

Guides: [install](docs/install.md), [run](docs/operations.md),
[move from v3](docs/migrate-from-v3.md).

## Cost

Google's [free tier](https://cloud.google.com/free/docs/free-cloud-features#compute) covers the
defaults in us-west1, us-central1 and us-east1: the e2-micro, its 10 GB boot disk and the 15 GB
data disk (30 GB free), backups up to 5 GB, the uptime check, and 1 GB of outbound traffic a
month (not to China or Australia). Two things can bill:

- the external IPv4 address. Google's [price list](https://cloud.google.com/vpc/network-pricing#ipaddress)
  charges static and ephemeral addresses in use alike, about $3.65 a month, though v3 owners
  have seen $0 for theirs. A reserved address that no instance uses costs more: delete it
  when you delete the vault.
- the country block, opt-in, a few cents a month.

## Use

From Cloud Shell:

```sh
v4/bwgc.sh install --domain vault.example.com --email you@example.com --zone us-east1-b
v4/bwgc.sh migrate --instance OLD --zone ZONE      # v3 on a data disk to v4
v4/bwgc.sh rollback --instance NEW --to OLD --zone ZONE
v4/bwgc.sh restore --instance NAME --from gs://BUCKET/OBJECT --zone ZONE
v4/bwgc.sh upgrade-os --instance NAME --zone ZONE
v4/bwgc.sh env --instance NAME --zone ZONE set SMTP_HOST=smtp.example.com
```

A v3 install that keeps the vault on its boot disk runs `utilities/migrate-to-data-disk.sh`
first. The Cloudflare tunnel and fail2ban do not carry over; the country block moves to Google's firewall.

## Country block (opt-in)

```sh
v4/bwgc.sh countries --instance NAME --zone ZONE cn,ru
v4/bwgc.sh countries --instance NAME --zone ZONE off
```

A rule in Google's firewall drops HTTPS from those countries before it reaches the instance,
so the vault sends nothing back: no certificate, and no outbound traffic billed outside the
free tier (which excludes China and Australia). Google keeps the country address lists. Port
80 stays open so Let's Encrypt can always validate; it only redirects to HTTPS. The rule uses
Cloud NGFW geolocation, billed at about $0.018 per GB of traffic it checks, which for one
household vault is a few cents a month. Because it is not free, `migrate` leaves it off and
prints a v3 install's `COUNTRIES` with the command that turns it on.

## No fail2ban in v4.0

fail2ban bans by writing firewall rules, so it needs a container with host networking and
`NET_ADMIN`, which is the privilege v4 removes, and COS has no package manager to run it on the
host. The Caddy-side alternatives (caddy-ratelimit, a CrowdSec bouncer) need a custom Caddy
build, which v4 also dropped. What protects logins instead:

- Vaultwarden's own per-address rate limits, on by default: 10 login or 2FA attempts in a burst,
  then one a minute (`LOGIN_RATELIMIT_*`); 3 admin logins, then one per 5 minutes. The admin
  page is off unless `ADMIN_TOKEN` is set. Caddy passes the real client address, so the limits
  apply per client. That still allows about 1,440 guesses a day from one address and never
  bans; `bwgc.sh env set LOGIN_RATELIMIT_SECONDS=300` cuts it to about 290 at little cost to a
  household.
- Every guess costs the attacker the client-side key derivation (600,000 PBKDF2 rounds by
  default), and two-step login stops a guessed password.
- The country block above, for those who want it.

Adding fail2ban back would mean either a third, privileged container that reads Vaultwarden's
log file (and an image to sign and maintain), or a custom Caddy build with a rate-limit plugin.

## Layout

| Path | What |
|---|---|
| `bwgc.sh` | install, migrate, rollback, restore, upgrade-os, status, env |
| `lib-cloud-config.sh` | renders the host's cloud-config |
| `host/` | scripts the host runs, written by cloud-config |
| `image/` | the bwgc image |
| `release.env` | the published image's name and the workflow allowed to sign it |
| `docs/` | user guides |
| `tests/*.sh` | offline and container tests (CI: `.github/workflows/v4.yml`) |
| `tests/gce/v4-gce-test.sh` | end-to-end test on Google Cloud |
