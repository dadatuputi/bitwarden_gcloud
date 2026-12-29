output "address" {
  description = "Point the domain's A record here."
  value       = google_compute_instance.vault.network_interface[0].access_config[0].nat_ip
}

output "next_steps" {
  value = <<-EOT
    Point an A record for ${var.domain} at ${google_compute_instance.vault.network_interface[0].access_config[0].nat_ip}.
    Check the vault:  ../bwgc.sh status --instance ${var.name} --zone ${var.zone}
    Set up mail:      ../bwgc.sh mail --instance ${var.name} --zone ${var.zone}
    Then set uptime_check = true and apply again for the outage alert.
  EOT
}
