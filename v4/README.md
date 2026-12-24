# bitwarden_gcloud v4 (work in progress)

Not released. Nothing here is published under a tag that existing installs follow.

v4 runs Vaultwarden on a Container-Optimized OS e2-micro with two containers and no
compose, Watchtower, fail2ban or countryblock:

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

COS keeps patching itself (`cos-update-strategy=update_enabled`), so nobody has to pull
from git to stay patched.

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
first. The Cloudflare tunnel, countryblock and fail2ban do not carry over.

## Layout

| Path | What |
|---|---|
| `bwgc.sh` | install, migrate, rollback, restore, upgrade-os, status, env |
| `lib-cloud-config.sh` | renders the host's cloud-config |
| `host/` | scripts the host runs, written by cloud-config |
| `image/` | the bwgc image |
| `tests/unit.sh`, `tests/image.sh` | offline and container tests (CI: `.github/workflows/v4.yml`) |
| `tests/gce/v4-gce-test.sh` | end-to-end test on Google Cloud |
