# Plans against mocked Google and registry APIs: no cloud, no credentials.
mock_provider "google" {}

mock_provider "http" {
  mock_data "http" {
    defaults = {
      status_code   = 200
      response_body = "{\"token\":\"t\"}"
      response_headers = {
        Docker-Content-Digest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
      }
    }
  }
}

variables {
  project = "p"
  domain  = "vault.example.com"
  email   = "you@example.com"
}

run "defaults" {
  command = apply

  assert {
    condition     = google_compute_instance.vault.machine_type == "e2-micro" && google_compute_instance.vault.zone == "us-east1-b"
    error_message = "not an always-free e2-micro in a free region"
  }
  assert {
    condition     = google_compute_instance.vault.metadata["enable-oslogin"] == "TRUE" && google_compute_instance.vault.metadata["block-project-ssh-keys"] == "TRUE"
    error_message = "OS Login is not enforced"
  }
  assert {
    condition     = google_compute_instance.vault.shielded_instance_config[0].enable_secure_boot == false
    error_message = "Secure Boot stops COS updates"
  }
  assert {
    condition     = google_compute_instance.vault.service_account[0].email == google_service_account.vault[0].email
    error_message = "the vault does not run as its own account"
  }
  assert {
    condition     = google_storage_bucket.backups[0].name == "bwgc-backups-p" && tostring(google_storage_bucket.backups[0].retention_policy[0].retention_period) == "2592000"
    error_message = "backup bucket or its retention is wrong"
  }
  assert {
    condition     = google_storage_bucket_iam_member.backup_writer[0].role == "roles/storage.objectCreator"
    error_message = "the vault can do more than create backups"
  }
  assert {
    condition     = google_secret_manager_secret_iam_member.vault.role == "roles/secretmanager.secretAccessor"
    error_message = "the vault's secret access is wrong"
  }
  assert {
    condition     = google_compute_firewall.iap_ssh.source_ranges == toset(["35.235.240.0/20"])
    error_message = "ssh is open beyond IAP"
  }
  assert {
    condition     = length(google_cloud_run_v2_job.countries) == 0 && length(google_project_iam_member.reader) == 0
    error_message = "country block made without countries"
  }
  assert {
    condition     = length(google_monitoring_uptime_check_config.vault) == 0
    error_message = "uptime check made before DNS is ready"
  }
  assert {
    condition     = strcontains(google_compute_instance.vault.metadata["vault-settings"], "\nDOMAIN=vault.example.com\n")
    error_message = "vault-settings lacks the domain"
  }
  assert {
    condition     = strcontains(google_compute_instance.vault.metadata["bwgc-settings"], "TAG='bwgc'\n")
    error_message = "bwgc-settings, which bwgc.sh reads, is missing"
  }
}

run "countries_and_alert" {
  command = apply
  variables {
    countries    = ["cn", "ru"]
    uptime_check = true
  }

  assert {
    condition     = google_project_iam_member.block[0].condition[0].expression == "resource.type != 'compute.googleapis.com/Firewall' || resource.name.startsWith('projects/p/global/firewalls/bwgc-block-')"
    error_message = "the country job can change more than its own rules"
  }
  assert {
    condition     = google_project_iam_member.reader[0].member == "serviceAccount:${google_service_account.vault[0].email}"
    error_message = "the vault can't read the block rules for its check"
  }
  assert {
    condition     = google_compute_instance.vault.metadata["bwgc-country-rules"] == "bwgc-block-cn-1 bwgc-block-ru-1"
    error_message = "the vault's check doesn't know the rules"
  }
  assert {
    condition     = strcontains(base64decode([for e in google_cloud_run_v2_job.countries[0].template[0].template[0].containers[0].env : e.value if e.name == "CB_CODE"][0]), "cb_job()")
    error_message = "the job doesn't carry bwgc.sh's country block code"
  }
  assert {
    condition     = google_monitoring_notification_channel.mail[0].labels["email_address"] == "you@example.com"
    error_message = "the alert doesn't go to the install address"
  }
}

run "existing_accounts" {
  command   = apply
  state_key = "existing"
  variables {
    name                      = "bwgctest-v4-x-fresh"
    tag                       = "bwgctest-v4-x"
    countries                 = ["cn"]
    service_account           = "inst@p.iam.gserviceaccount.com"
    countries_service_account = "cb@p.iam.gserviceaccount.com"
    manage_apis               = false
    manage_roles              = false
    bwgc_image                = "ttl.sh/bwgctest-v4-x:a-24h"
    bwgc_initial              = "ttl.sh/bwgctest-v4-x@sha256:2222222222222222222222222222222222222222222222222222222222222222"
    bwgc_signer               = "^https://example$"
  }

  assert {
    condition     = length(google_service_account.vault) + length(google_service_account.countries) + length(google_project_service.api) + length(google_project_iam_custom_role.block) + length(google_project_iam_custom_role.reader) == 0
    error_message = "made an account, a role or an API change it was told to leave alone"
  }
  assert {
    condition     = google_compute_instance.vault.service_account[0].email == "inst@p.iam.gserviceaccount.com" && google_cloud_run_v2_job.countries[0].template[0].template[0].service_account == "cb@p.iam.gserviceaccount.com"
    error_message = "the given accounts are not used"
  }
  assert {
    condition     = google_project_iam_member.block[0].role == "projects/p/roles/bwgcCountryBlock" && google_project_iam_member.reader[0].role == "projects/p/roles/bwgcFirewallReader"
    error_message = "the existing roles are not granted"
  }
  assert {
    condition     = !contains(keys(terraform_data.pin), "bwgc") && strcontains(google_compute_instance.vault.metadata["bwgc-settings"], "BWGC_IMAGE='ttl.sh/bwgctest-v4-x:a-24h'") && strcontains(google_compute_instance.vault.metadata["bwgc-settings"], "BWGC_SIGNER='^https://example$'")
    error_message = "the image overrides are not used"
  }
}

run "local_only" {
  command   = apply
  state_key = "local_only"
  variables {
    local_backups_only = true
  }
  assert {
    condition     = length(google_storage_bucket.backups) == 0 && !strcontains(google_compute_instance.vault.metadata["user-data"], "BACKUP_BUCKET='bwgc")
    error_message = "a bucket was made for local-only backups"
  }
}

run "rejects_paid_zone" {
  command   = plan
  state_key = "bad"
  variables {
    zone = "europe-west1-b"
  }
  expect_failures = [var.zone]
}

run "rejects_bad_country" {
  command   = plan
  state_key = "bad"
  variables {
    countries = ["china"]
  }
  expect_failures = [var.countries]
}
