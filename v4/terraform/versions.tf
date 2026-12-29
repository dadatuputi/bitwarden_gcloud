terraform {
  # 1.5 keeps Infrastructure Manager's free Terraform 1.5.7 possible.
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.5"
    }
  }
  # Keep the state in a bucket, not in Cloud Shell's home folder, which Google
  # deletes after 120 days without a visit. See README.md.
  backend "gcs" {}
}

provider "google" {
  project = var.project
  region  = local.region
  zone    = var.zone
}
