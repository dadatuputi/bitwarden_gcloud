# The same cloud-config as lib-cloud-config.sh writes, from the same host
# scripts, so an instance made here runs exactly what bwgc.sh installs.
locals {
  host         = "${path.module}/../host"
  mount        = "/mnt/disks/bwgc"
  disk_name    = "${var.name}-data"
  secret       = "${var.tag}-secrets"
  bucket       = var.local_backups_only ? "" : (var.backup_bucket != "" ? var.backup_bucket : "bwgc-backups-${var.project}")
  host_version = regex("(?m)^HOST_VERSION=(\\S+)$", file("${path.module}/../lib-cloud-config.sh"))[0]

  sq = { for k, v in local.config : k => "'${replace(v, "'", "'\\''")}'" }

  config = {
    HOST_VERSION          = local.host_version
    MOUNT                 = local.mount
    DOMAIN                = var.domain
    EMAIL                 = var.email
    ACME_CA               = var.acme_ca
    BWGC_IMAGE            = "${local.bwgc_repo}:${local.bwgc_tag}"
    BWGC_INITIAL          = local.bwgc_initial
    BWGC_SIGNER           = local.bwgc_signer
    COSIGN_IMAGE          = local.cosign_image
    VW_IMAGE              = var.vaultwarden_image
    VW_INITIAL            = var.vaultwarden_initial
    VW_DELAY_DAYS         = tostring(var.vaultwarden_delay_days)
    BACKUP_BUCKET         = local.bucket
    BACKUP_PREFIX         = var.backup_prefix
    BACKUP_KEEP           = tostring(var.backup_keep)
    BACKUP_RETENTION_DAYS = tostring(var.backup_retention_days)
    BACKUP_AGE_RECIPIENT  = var.backup_age_recipient
    SECRET                = local.secret
  }
  config_order = ["HOST_VERSION", "MOUNT", "DOMAIN", "EMAIL", "ACME_CA", "BWGC_IMAGE", "BWGC_INITIAL", "BWGC_SIGNER",
    "COSIGN_IMAGE", "VW_IMAGE", "VW_INITIAL", "VW_DELAY_DAYS", "BACKUP_BUCKET", "BACKUP_PREFIX", "BACKUP_KEEP",
  "BACKUP_RETENTION_DAYS", "BACKUP_AGE_RECIPIENT", "SECRET"]

  # The settings bwgc.sh reads back from the instance for its other commands.
  settings = merge(local.config, {
    DISK_NAME   = local.disk_name
    REBOOT_TIME = var.reboot_time
    BACKUP_TIME = var.backup_time
    TAG         = var.tag
  })
  settings_order = ["DISK_NAME", "MOUNT", "REBOOT_TIME", "DOMAIN", "EMAIL", "ACME_CA", "BWGC_IMAGE", "BWGC_SIGNER",
    "VW_IMAGE", "VW_DELAY_DAYS", "BACKUP_BUCKET", "BACKUP_PREFIX", "BACKUP_KEEP", "BACKUP_RETENTION_DAYS",
  "BACKUP_TIME", "BACKUP_AGE_RECIPIENT", "TAG"]
  settings_text = join("", [for k in local.settings_order : "${k}='${replace(local.settings[k], "'", "'\\''")}'\n"])

  service = { for k, u in {
    "bwgc-firewall"       = ["Keep containers off the metadata server", "docker.service", "oneshot", ["RemainAfterExit=yes", "ExecStart=/bin/sh /var/lib/bwgc/firewall.sh"]]
    "bwgc-settings-watch" = ["Apply changes to the vault-settings metadata", "vaultwarden.service", "simple", ["ExecStart=/bin/sh /var/lib/bwgc/settings-watch.sh", "Restart=always", "RestartSec=30"]]
    "bwgc-update"         = ["Update the bwgc and Vaultwarden images", "vaultwarden.service bwgc.service", "oneshot", ["ExecStart=/bin/sh /var/lib/bwgc/update.sh"]]
    "bwgc-backup"         = ["Back up the vault", "vaultwarden.service", "oneshot", ["ExecStart=/bin/sh /var/lib/bwgc/backup.sh"]]
    "bwgc-check"          = ["Weekly health check", "vaultwarden.service", "oneshot", ["ExecStart=/bin/sh /var/lib/bwgc/check.sh"]]
    "cos-update-reboot"   = ["Reboot if Container-Optimized OS has a staged update", "update-engine.service", "oneshot", ["ExecStart=/bin/sh /var/lib/bwgc/cos-update-reboot.sh"]]
    } : k => join("\n", concat(["[Unit]", "Description=${u[0]}", "After=${u[1]}", "Wants=${u[1]}", "", "[Service]", "Type=${u[2]}"], u[3], [""]))
  }

  timer = { for k, u in {
    "bwgc-update"       = ["Daily image update", ["OnCalendar=*-*-* 03:00:00", "RandomizedDelaySec=2h", "Persistent=true"]]
    "bwgc-backup"       = ["Daily backup", ["OnCalendar=*-*-* ${var.backup_time}:00", "Persistent=true"]]
    "bwgc-check"        = ["Weekly health check", ["OnCalendar=Mon *-*-* 06:00:00", "Persistent=true"]]
    "cos-update-reboot" = ["Daily check for a staged Container-Optimized OS update", ["OnCalendar=*-*-* ${var.reboot_time}:00", "Persistent=true"]]
    } : k => join("\n", concat(["[Unit]", "Description=${u[0]}", "", "[Timer]"], u[1], ["", "[Install]", "WantedBy=timers.target", ""]))
  }

  container = { for k, d in { vaultwarden = "Vaultwarden", bwgc = "bwgc front end (Caddy)" } : k => <<-UNIT
    [Unit]
    Description=${d}
    After=docker.service bwgc-firewall.service
    Requires=docker.service bwgc-firewall.service
    RequiresMountsFor=${local.mount}
    StartLimitIntervalSec=0

    [Service]
    Restart=always
    RestartSec=10
    TimeoutStartSec=600
    ExecStartPre=/bin/sh /var/lib/bwgc/run.sh pre ${k}
    ExecStart=/bin/sh /var/lib/bwgc/run.sh start ${k}
    ExecStartPost=/bin/sh /var/lib/bwgc/run.sh started ${k}
    ExecStopPost=/bin/sh /var/lib/bwgc/run.sh post ${k}
    ExecStop=/usr/bin/docker stop -t 30 ${k}
    UNIT
  }

  file_entry = { path = "", permissions = "0644", owner = "root", content = "" }

  cloud_config = "#cloud-config\n${yamlencode({
    bootcmd = [join("", [
      "(\nset -- ${local.disk_name} ${local.mount}\n",
      regex("(?s)\nset -eu\n(.*)$", file("${local.host}/mount.sh"))[0],
      ")\n",
    ])]
    write_files = concat(
      [merge(local.file_entry, {
        path        = "/var/lib/bwgc/config"
        permissions = "0600"
        content     = join("", [for k in local.config_order : "${k}=${local.sq[k]}\n"])
      })],
      [for f in ["lib", "run", "update", "backup", "check", "firewall", "cos-update-reboot", "settings-watch"] :
      merge(local.file_entry, { path = "/var/lib/bwgc/${f}.sh", content = file("${local.host}/${f}.sh") })],
      [merge(local.file_entry, { path = "/etc/systemd/system/bwgc-firewall.service", content = local.service["bwgc-firewall"] })],
      [for k in ["vaultwarden", "bwgc"] : merge(local.file_entry, { path = "/etc/systemd/system/${k}.service", content = local.container[k] })],
      [merge(local.file_entry, { path = "/etc/systemd/system/bwgc-settings-watch.service", content = local.service["bwgc-settings-watch"] })],
      flatten([for k in ["bwgc-update", "bwgc-backup", "bwgc-check", "cos-update-reboot"] : [
        merge(local.file_entry, { path = "/etc/systemd/system/${k}.service", content = local.service[k] }),
        merge(local.file_entry, { path = "/etc/systemd/system/${k}.timer", content = local.timer[k] }),
      ]]),
    )
    runcmd = [
      "systemctl daemon-reload",
      "systemctl start bwgc-firewall.service",
      "systemctl start bwgc.service vaultwarden.service bwgc-settings-watch.service",
      "systemctl start bwgc-update.timer bwgc-backup.timer bwgc-check.timer cos-update-reboot.timer",
    ]
  })}"

  # The settings template with this install's address filled in.
  vault_settings = replace(replace(file("${path.module}/../vault-settings.env"),
    "\nDOMAIN=\n", "\nDOMAIN=${var.domain}\n"),
  "\nEMAIL=\n", "\nEMAIL=${var.email}\n${var.acme_ca != "" ? "ACME_CA=${var.acme_ca}\n" : ""}")
}

output "cloud_config" {
  value = local.cloud_config
}
