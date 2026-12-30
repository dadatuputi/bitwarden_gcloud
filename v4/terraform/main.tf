locals {
  region   = regex("^(.*)-[a-z]$", var.zone)[0]
  alert_to = var.alert_email != "" ? var.alert_email : (var.email == "internal" ? "" : var.email)
  sa_email = var.service_account != "" ? var.service_account : google_service_account.vault[0].email
  apis = concat(["compute.googleapis.com", "iam.googleapis.com", "secretmanager.googleapis.com"],
    var.uptime_check && local.alert_to != "" ? ["monitoring.googleapis.com"] : [],
  length(var.countries) > 0 ? ["run.googleapis.com", "cloudscheduler.googleapis.com"] : [])
}

resource "google_project_service" "api" {
  for_each           = toset(var.manage_apis ? local.apis : [])
  service            = each.value
  disable_on_destroy = false
}

resource "google_service_account" "vault" {
  count        = var.service_account == "" ? 1 : 0
  account_id   = "bwgc-vault"
  display_name = "bitwarden_gcloud vault (no project roles)"
  depends_on   = [google_project_service.api]
}

resource "google_storage_bucket" "backups" {
  count                       = local.bucket == "" ? 0 : 1
  name                        = local.bucket
  location                    = upper(local.region)
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = var.labels

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = var.backup_retention_days
    }
  }

  dynamic "retention_policy" {
    for_each = var.bucket_retention_days > 0 ? [1] : []
    content {
      retention_period = var.bucket_retention_days * 86400
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_storage_bucket_iam_member" "backup_writer" {
  count  = local.bucket == "" ? 0 : 1
  bucket = google_storage_bucket.backups[0].name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${local.sa_email}"
}

# Holds the secret settings. Their values never pass through Terraform: set them
# with bwgc.sh env set, so they stay out of the state file.
resource "google_secret_manager_secret" "vault" {
  secret_id = local.secret
  replication {
    auto {}
  }
  depends_on = [google_project_service.api]
}

resource "google_secret_manager_secret_version" "placeholder" {
  secret      = google_secret_manager_secret.vault.id
  secret_data = "# set with: bwgc.sh env set SMTP_PASSWORD=...\n"
  lifecycle {
    ignore_changes = [enabled]
  }
}

resource "google_secret_manager_secret_iam_member" "vault" {
  secret_id = google_secret_manager_secret.vault.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${local.sa_email}"
}

resource "google_compute_firewall" "web" {
  name          = "${var.tag}-allow-web"
  network       = "default"
  source_ranges = ["0.0.0.0/0"]
  target_tags   = [var.tag]
  allow {
    protocol = "tcp"
    ports    = ["80", "443"]
  }
  depends_on = [google_project_service.api]
}

resource "google_compute_firewall" "iap_ssh" {
  name          = "${var.tag}-allow-iap-ssh"
  network       = "default"
  source_ranges = ["35.235.240.0/20"]
  target_tags   = [var.tag]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
  depends_on = [google_project_service.api]
}

resource "google_compute_address" "vault" {
  count      = var.static_ip ? 1 : 0
  name       = "${var.name}-ip"
  region     = local.region
  depends_on = [google_project_service.api]
}

resource "google_compute_disk" "data" {
  name   = local.disk_name
  zone   = var.zone
  size   = var.disk_size_gb
  type   = "pd-standard"
  labels = var.labels
  lifecycle {
    prevent_destroy = true
  }
  depends_on = [google_project_service.api]
}

resource "google_compute_instance" "vault" {
  name         = var.name
  zone         = var.zone
  machine_type = "e2-micro"
  tags         = [var.tag]
  labels       = var.labels

  boot_disk {
    initialize_params {
      image = "projects/cos-cloud/global/images/family/${var.cos_image_family}"
      size  = 10
      type  = "pd-standard"
    }
  }

  attached_disk {
    source      = google_compute_disk.data.id
    device_name = local.disk_name
  }

  network_interface {
    network = "default"
    access_config {
      nat_ip = var.static_ip ? google_compute_address.vault[0].address : null
    }
  }

  metadata = merge({
    user-data              = local.cloud_config
    bwgc-settings          = local.settings_text
    vault-settings         = local.vault_settings
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
    cos-update-strategy    = "update_enabled"
    google-logging-enabled = "false"
    }, length(var.countries) > 0 ? {
    bwgc-country-rules = join(" ", [for c in var.countries : "${var.tag}-block-${c}-1"])
  } : {})

  service_account {
    email  = local.sa_email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = false
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  allow_stopping_for_update = true

  lifecycle {
    # The vault's settings are edited in the console after install.
    ignore_changes = [metadata["vault-settings"]]
  }

  depends_on = [
    google_secret_manager_secret_iam_member.vault,
    google_storage_bucket_iam_member.backup_writer,
    google_compute_firewall.web,
  ]
}
