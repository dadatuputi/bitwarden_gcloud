variable "project" {
  type = string
}

variable "zone" {
  type    = string
  default = "us-east1-b"
  validation {
    condition     = can(regex("^(us-east1|us-west1|us-central1)-[a-z]$", var.zone))
    error_message = "The always-free e2-micro runs only in us-east1, us-west1 and us-central1."
  }
}

variable "name" {
  type    = string
  default = "bwgc"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.name))
    error_message = "name takes lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "tag" {
  type    = string
  default = "bwgc"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.tag))
    error_message = "tag takes lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "domain" {
  type = string
  validation {
    condition     = can(regex("^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$", var.domain))
    error_message = "domain must be a name such as vault.example.com."
  }
}

variable "email" {
  description = "Let's Encrypt account address, or internal."
  type        = string
}

variable "acme_ca" {
  type    = string
  default = ""
}

variable "alert_email" {
  description = "Where Google mails when the vault stops answering. Empty: email."
  type        = string
  default     = ""
}

variable "uptime_check" {
  description = "Set to true once the domain's A record points at the vault."
  type        = bool
  default     = false
}

variable "cos_image_family" {
  description = "Changing it replaces the instance; the data disk and address stay."
  type        = string
  default     = "cos-133-lts"
  validation {
    condition     = can(regex("^cos-[0-9]+-lts$", var.cos_image_family))
    error_message = "cos_image_family must be a cos-N-lts family."
  }
}

variable "disk_size_gb" {
  type    = number
  default = 15
}

variable "static_ip" {
  type    = bool
  default = true
}

variable "labels" {
  type    = map(string)
  default = {}
}

variable "backup_bucket" {
  description = "Empty: bwgc-backups-PROJECT."
  type        = string
  default     = ""
}

variable "local_backups_only" {
  description = "Keep backups on the data disk only, with no bucket."
  type        = bool
  default     = false
}

variable "bucket_retention_days" {
  description = "Days a backup in the bucket can't be deleted, even by you."
  type        = number
  default     = 30
}

variable "backup_retention_days" {
  type    = number
  default = 90
}

variable "backup_keep" {
  type    = number
  default = 7
}

variable "backup_time" {
  type    = string
  default = "02:00"
}

variable "backup_prefix" {
  type    = string
  default = ""
}

variable "backup_age_recipient" {
  type    = string
  default = ""
}

variable "reboot_time" {
  type    = string
  default = "06:00"
}

variable "bwgc_initial" {
  description = "repo@sha256:... of the first bwgc image. Empty: what the release tag points at on the first apply."
  type        = string
  default     = ""
}

variable "vaultwarden_image" {
  type    = string
  default = "ghcr.io/dani-garcia/vaultwarden:latest-alpine"
}

variable "vaultwarden_initial" {
  type    = string
  default = ""
}

variable "vaultwarden_delay_days" {
  type    = number
  default = 3
}

variable "countries" {
  description = "Two-letter codes whose HTTPS the firewall drops, such as [\"cn\", \"ru\"]."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for c in var.countries : can(regex("^[a-z][a-z]$", c))])
    error_message = "countries takes lowercase two-letter codes."
  }
}

variable "country_job_image" {
  type    = string
  default = "google/cloud-sdk:alpine"
}

variable "country_schedule" {
  type    = string
  default = "17 3 * * 0"
}

variable "service_account" {
  description = "An existing account for the instance. Empty: create bwgc-vault."
  type        = string
  default     = ""
}

variable "countries_service_account" {
  description = "An existing account for the country refresh job. Empty: create one."
  type        = string
  default     = ""
}

variable "manage_apis" {
  description = "Turn on the APIs the install needs. false when they are on and the caller may not enable services."
  type        = bool
  default     = true
}

variable "manage_roles" {
  description = "Create the two country block roles. false when they exist and the caller may only grant them."
  type        = bool
  default     = true
}

variable "bwgc_image" {
  description = "The tag the host's updater follows. Empty: the release channel in release.env."
  type        = string
  default     = ""
}

variable "bwgc_signer" {
  description = "Signer identity regex the host checks. Empty: the one in release.env."
  type        = string
  default     = ""
}
