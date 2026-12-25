# bitwarden_gcloud v4 (work in progress)

Not released. Nothing here is published under a tag that existing installs follow.

v4 runs Vaultwarden on a Container-Optimized OS e2-micro with two containers and no
compose, Watchtower, fail2ban or privileged containers (the country block is opt-in VPC firewall rules):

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

## Start

[![Open in Cloud Shell](https://gstatic.com/cloudssh/images/open-btn.svg)](https://shell.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https%3A%2F%2Fgithub.com%2Fdadatuputi%2Fbitwarden_gcloud&cloudshell_git_branch=v4&cloudshell_workspace=v4)

The button opens Google's free Cloud Shell in your browser with this repository, so there is
nothing to install. In its terminal, run `./bwgc.sh install --domain vault.example.com --email
you@example.com --zone us-east1-b`, then `./bwgc.sh mail` when it offers.

After that, the vault's settings live in the Cloud console: Compute Engine, VM instances, the
vault, Edit, Metadata, the key `vault-settings`. It lists every common setting with a hint
(the domain, the Let's Encrypt address, sign-ups, mail, push notifications, rate limits,
logging); see [the template](vault-settings.env). Save, and the host restarts the containers
with the new settings within a minute. The host checks each line first: a line it cannot use (a
typo, quotes, a password, a duplicate) leaves the vault on its last good settings, as do settings
Vaultwarden refuses to start with, and the weekly check mails you the line number, never the
value. Passwords, tokens and keys go in Secret Manager instead, the secret `bwgc-secrets`.

## Cost

Everything v4 uses is inside Google's free allowance for one vault in us-west1, us-central1 or
us-east1 (checked 2026-12-24; the free tier is per billing account, so other projects on the
same account share it):

| Feature | What v4 uses | Free allowance | Source |
| --- | --- | --- | --- |
| e2-micro instance | one, all month | one e2-micro's hours a month in those three regions | [Free Tier: Compute Engine](https://cloud.google.com/free/docs/free-cloud-features#compute) |
| Standard persistent disk | 10 GB boot + 15 GB data | 30 GB-months | same |
| Outbound traffic | vault traffic for a household | 1 GB a month from North America, not to China or Australia; inbound is free | same; [VPC pricing](https://cloud.google.com/vpc/network-pricing) |
| External IPv4 address | one static address on the instance | 744 hours a month (SKU C054-7F72-A02E in the Cloud Billing catalog); the VPC pricing page says one hour | [VPC pricing: IP addresses](https://cloud.google.com/vpc/network-pricing#ipaddress), Cloud Billing catalog |
| Cloud Storage | backups, about 90 days kept | 5 GB-months, 5,000 Class A and 50,000 Class B operations, in us-east1, us-west1 or us-central1; transfer within the region is free | [Free Tier: Cloud Storage](https://cloud.google.com/free/docs/free-cloud-features#storage), [Storage pricing](https://cloud.google.com/storage/pricing#network-buckets) |
| Secret Manager | one secret, one active version, read at each vault start | 6 active versions and 10,000 reads a month | [Free Tier: Secret Manager](https://cloud.google.com/free/docs/free-cloud-features#secret-manager), [pricing](https://cloud.google.com/secret-manager/pricing) |
| Uptime check | every 15 minutes from 3 regions, about 9,000 runs a month | 1 million runs a project; alerts on uptime metrics are not charged | [Observability pricing](https://cloud.google.com/products/observability/pricing) |
| VPC firewall rules | the allow rules, and the country block's deny rules | free | [Firewall pricing](https://cloud.google.com/firewall/pricing) |
| Cloud Run job (country block only) | the weekly list refresh: about 1 minute of 1 vCPU and 512 MiB a week | 240,000 vCPU-seconds and 450,000 GiB-seconds a month, per billing account | [Cloud Run pricing: Jobs](https://cloud.google.com/run/pricing#jobs) |
| Cloud Scheduler (country block only) | one job that starts the refresh weekly | 3 jobs a month per billing account, not per project: schedulers in your other projects count too, and each one past 3 costs $0.10 a month | [Cloud Scheduler pricing](https://cloud.google.com/scheduler/pricing) |
| Pulling the job's image (country block only) | Google's `google/cloud-sdk` image from Docker Hub, once a week | inbound data transfer is free | [VPC pricing](https://cloud.google.com/vpc/network-pricing) |
| IAP TCP forwarding (ssh) | the operator's ssh | no charge | [IAP pricing](https://cloud.google.com/iap/pricing) |
| IAM, service accounts and roles | one account with two grants; with the country block, a second account and two custom roles | free | [IAM pricing](https://cloud.google.com/iam/pricing) |
| Instance metadata | the `vault-settings` key, read by the host at each start and watched for changes | reading metadata from inside the VM "does not incur costs" | [About VM metadata: Pricing](https://cloud.google.com/compute/docs/metadata/overview#pricing) |
| Cloud Shell | where bwgc.sh runs | free | [Free Tier: Cloud Shell](https://cloud.google.com/free/docs/free-cloud-features) |

OS Login, Shielded VM and the Container-Optimized OS image have no price of their own on
Google's pages; they are settings of the instance and image above, with no SKU found.

What goes past the allowance:

- After `migrate` or `upgrade-os` the old instance stays stopped, with its boot disk, until
  you delete it. That disk counts against the 30 GB: a 10 GB one puts you 5 GB over.
- A second VM on the billing account uses up the instance and address hours, so the few
  minutes both run during `upgrade-os` come out of the same allowance.
- A static address attached to nothing bills at a higher rate: delete it when you delete the
  vault. A Spot VM's address has no free tier.
- More than 5 GB of backups (the weekly check warns at 4 GB), or more than 1 GB of outbound
  traffic a month.

## Use

From Cloud Shell:

```sh
v4/bwgc.sh install --domain vault.example.com --email you@example.com --zone us-east1-b
v4/bwgc.sh migrate --instance OLD --zone ZONE      # v3 on a data disk to v4
v4/bwgc.sh rollback --instance NEW --to OLD --zone ZONE
v4/bwgc.sh restore --instance NAME --from gs://BUCKET/OBJECT --zone ZONE
v4/bwgc.sh upgrade-os --instance NAME --zone ZONE
v4/bwgc.sh mail --instance NAME --zone ZONE        # set up mail, prove it with a code
v4/bwgc.sh env --instance NAME --zone ZONE set SIGNUPS_ALLOWED=false   # or edit vault-settings in the console
```

Settings ending in `TOKEN`, `PASSWORD`, `KEY` or `SECRET`, and `DATABASE_URL`, set with `env` go
to one Secret Manager secret that only the vault's service account can read. The host reads
it into memory at each vault start; it is never written to the disk.

A v3 install that keeps the vault on its boot disk runs `utilities/migrate-to-data-disk.sh`
first. The Cloudflare tunnel and fail2ban do not carry over; the country block moves to Google's firewall.

## Country block (opt-in)

```sh
v4/bwgc.sh countries --instance NAME --zone ZONE cn,ru
v4/bwgc.sh countries --instance NAME --zone ZONE off
```

VPC firewall rules (free) drop HTTPS from those countries before it reaches the instance, so
the vault sends nothing back: no certificate, and no outbound traffic to China or Australia,
which the free tier excludes. Port 80 stays open so Let's Encrypt can always validate; it only
redirects to HTTPS. The address lists are [ipdeny.com](https://www.ipdeny.com/ipblocks/)'s
aggregated country zones, at most 4,000 ranges per rule (Google allows 5,000). `migrate`
carries a v3 install's `COUNTRIES` over.

The lists change, so the rules keep up on their own. Every Sunday Cloud Scheduler starts a
Cloud Run job (Google's `google/cloud-sdk` image, pinned by digest when you run `countries`,
free within the limits above) that fetches the lists again and rewrites the rules. The job runs
as its own service account, which may change only firewall rules named `bwgc-block-*`; the
vault's account may only read those rules, so a compromised vault cannot open the firewall.
The job's account could still write any rule under that name, allow rules included, so it holds
no other right and nothing else runs as it. The vault's Monday check then mails you:

- that a country's list changed, and how many ranges it now has;
- that the job kept the old rules because a list looked wrong (one that covers half of all IPv4 addresses or more, or more
  than half again as many ranges as last time), with the reason;
- that the job has not run for over 9 days.

`countries ... off` and `rollback` remove the job, its schedule and its account.

## No fail2ban in v4.0

fail2ban bans by writing firewall rules, so it needs a container with host networking and
`NET_ADMIN`, which is the privilege v4 removes, and COS has no package manager to run it on the
host. The Caddy-side alternatives (caddy-ratelimit, a CrowdSec bouncer) need a custom Caddy
build, which v4 also dropped. What protects logins instead:

- Vaultwarden's own per-address rate limits, on by default: 10 login or 2FA attempts in a burst,
  then one a minute (`LOGIN_RATELIMIT_*` in `vault-settings`); 3 admin logins, then one per 5 minutes. The admin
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
| `vault-settings.env` | the hints `install` puts in the `vault-settings` metadata |
| `host/` | scripts the host runs, written by cloud-config |
| `image/` | the bwgc image |
| `release.env` | the published image's name and the workflow allowed to sign it |
| `docs/` | user guides |
| `tests/*.sh` | offline and container tests (CI: `.github/workflows/v4.yml`) |
| `tests/gce/v4-gce-test.sh` | end-to-end test on Google Cloud |
