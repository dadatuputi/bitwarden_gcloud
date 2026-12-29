# Google checks https://DOMAIN/alive every 15 minutes and mails when it fails.
locals {
  uptime_on = var.uptime_check && local.alert_to != ""
}

resource "google_monitoring_uptime_check_config" "vault" {
  count            = local.uptime_on ? 1 : 0
  display_name     = "bwgc ${var.name} (${var.domain})"
  period           = "900s"
  timeout          = "10s"
  selected_regions = ["USA_IOWA", "USA_OREGON", "USA_VIRGINIA"]
  http_check {
    path         = "/alive"
    port         = 443
    use_ssl      = true
    validate_ssl = true
  }
  monitored_resource {
    type   = "uptime_url"
    labels = { host = var.domain, project_id = var.project }
  }
  depends_on = [google_project_service.api]
}

resource "google_monitoring_notification_channel" "mail" {
  count        = local.uptime_on ? 1 : 0
  display_name = "bwgc alerts"
  type         = "email"
  labels       = { email_address = local.alert_to }
}

resource "google_monitoring_alert_policy" "down" {
  count                 = local.uptime_on ? 1 : 0
  display_name          = "bwgc ${var.name} (${var.domain}) is down"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.mail[0].id]
  conditions {
    display_name = "/alive fails"
    condition_threshold {
      filter          = "metric.type=\"monitoring.googleapis.com/uptime_check/check_passed\" AND resource.type=\"uptime_url\" AND metric.label.check_id=\"${google_monitoring_uptime_check_config.vault[0].uptime_check_id}\""
      comparison      = "COMPARISON_GT"
      threshold_value = 1
      duration        = "600s"
      trigger {
        count = 1
      }
      aggregations {
        alignment_period     = "1200s"
        per_series_aligner   = "ALIGN_NEXT_OLDER"
        cross_series_reducer = "REDUCE_COUNT_FALSE"
        group_by_fields      = ["resource.label.*"]
      }
    }
  }
}
