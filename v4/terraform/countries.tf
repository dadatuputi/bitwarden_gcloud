# The weekly country-list refresh, as bwgc.sh countries sets it up. The job
# runs the country block section of bwgc.sh itself, and writes the block rules:
# Terraform doesn't manage those rules, because their address lists change.
locals {
  cb_on    = length(var.countries) > 0
  cb_name  = "${var.tag}-countries"
  cb_code  = regex("(?s)# --- country block -+\n.*# --- end of the country block -+\n", file("${path.module}/../bwgc.sh"))
  cb_cond  = "resource.type != 'compute.googleapis.com/Firewall' || resource.name.startsWith('projects/${var.project}/global/firewalls/${var.tag}-block-')"
  cb_sa    = var.countries_service_account != "" ? var.countries_service_account : one(google_service_account.countries[*].email)
  cb_roles = { for k, r in { block = "bwgcCountryBlock", reader = "bwgcFirewallReader" } : k => "projects/${var.project}/roles/${r}" }
  cb_write = ["compute.firewalls.create", "compute.firewalls.delete", "compute.firewalls.get", "compute.firewalls.list", "compute.firewalls.update", "compute.networks.updatePolicy", "compute.globalOperations.get"]
}

resource "google_service_account" "countries" {
  count        = local.cb_on && var.countries_service_account == "" ? 1 : 0
  account_id   = substr(local.cb_name, 0, 30)
  display_name = "bitwarden_gcloud weekly country list refresh"
}

resource "google_project_iam_custom_role" "block" {
  count       = local.cb_on && var.manage_roles ? 1 : 0
  role_id     = "bwgcCountryBlock"
  title       = "bitwarden_gcloud country block"
  permissions = local.cb_write
}

resource "google_project_iam_custom_role" "reader" {
  count       = local.cb_on && var.manage_roles ? 1 : 0
  role_id     = "bwgcFirewallReader"
  title       = "bitwarden_gcloud firewall reader"
  permissions = ["compute.firewalls.get"]
}

resource "google_project_iam_member" "block" {
  count   = local.cb_on ? 1 : 0
  project = var.project
  role    = local.cb_roles.block
  member  = "serviceAccount:${local.cb_sa}"
  condition {
    title      = "${var.tag}-block rules only"
    expression = local.cb_cond
  }
  depends_on = [google_project_iam_custom_role.block]
}

resource "google_project_iam_member" "reader" {
  count   = local.cb_on ? 1 : 0
  project = var.project
  role    = local.cb_roles.reader
  member  = "serviceAccount:${local.sa_email}"
  condition {
    title      = "${var.tag}-block rules only"
    expression = local.cb_cond
  }
  depends_on = [google_project_iam_custom_role.reader]
}

resource "google_cloud_run_v2_job" "countries" {
  count               = local.cb_on ? 1 : 0
  name                = local.cb_name
  location            = local.region
  deletion_protection = false
  # Runs once, and waits for it, whenever the countries or the code change.
  run_execution_token = substr(sha256("${join(",", var.countries)}${local.cb_code}${local.country_job_ref}"), 0, 12)

  template {
    template {
      service_account = local.cb_sa
      max_retries     = 1
      timeout         = "900s"
      containers {
        image   = local.country_job_ref
        command = ["sh"]
        args    = ["-c", "echo \"$CB_CODE\" | base64 -d > /tmp/cb.sh && . /tmp/cb.sh && cb_job"]
        resources {
          limits = { cpu = "1", memory = "512Mi" }
        }
        dynamic "env" {
          for_each = {
            CB_CODE     = base64encode(local.cb_code)
            PROJECT     = var.project
            TAG         = var.tag
            CODES       = join(" ", var.countries)
            TARGET_SA   = local.sa_email
            BWGC_CB_URL = "https://www.ipdeny.com/ipblocks/data/aggregated"
          }
          content {
            name  = env.key
            value = env.value
          }
        }
      }
    }
  }
  depends_on = [google_project_service.api, google_project_iam_member.block, google_project_iam_custom_role.block]
}

resource "google_cloud_run_v2_job_iam_member" "invoker" {
  count    = local.cb_on ? 1 : 0
  name     = google_cloud_run_v2_job.countries[0].name
  location = local.region
  role     = "roles/run.invoker"
  member   = "serviceAccount:${local.cb_sa}"
}

resource "google_cloud_scheduler_job" "countries" {
  count     = local.cb_on ? 1 : 0
  name      = local.cb_name
  region    = local.region
  schedule  = var.country_schedule
  time_zone = "Etc/UTC"
  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/projects/${var.project}/locations/${local.region}/jobs/${local.cb_name}:run"
    oauth_token {
      service_account_email = local.cb_sa
    }
  }
  depends_on = [google_cloud_run_v2_job_iam_member.invoker]
}
