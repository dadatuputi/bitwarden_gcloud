# Tag to digest through each registry's API, as bwgc.sh does. The digest is
# kept from the first apply: the host's own updater moves on from there.
# Re-pin one with: terraform apply -replace='terraform_data.pin["country_job"]'
locals {
  release      = file("${path.module}/../release.env")
  bwgc_repo    = regex("(?m)^BWGC_REPO=(\\S+)$", local.release)[0]
  bwgc_tag     = regex("(?m)^BWGC_CHANNEL=(\\S+)$", local.release)[0]
  bwgc_signer  = regex("(?m)^BWGC_SIGNER='([^']*)'$", local.release)[0]
  cosign_image = regex("(?m)^COSIGN_IMAGE=(\\S+)$", local.release)[0]

  cb_repo = split(":", var.country_job_image)[0]
  cb_rtag = split(":", var.country_job_image)[1]

  lookups = { for k, v in {
    bwgc = {
      token    = "https://ghcr.io/token?service=ghcr.io&scope=repository:${trimprefix(local.bwgc_repo, "ghcr.io/")}:pull"
      manifest = "https://ghcr.io/v2/${trimprefix(local.bwgc_repo, "ghcr.io/")}/manifests/${local.bwgc_tag}"
      repo     = local.bwgc_repo
    }
    country_job = {
      token    = "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${local.cb_repo}:pull"
      manifest = "https://registry-1.docker.io/v2/${local.cb_repo}/manifests/${local.cb_rtag}"
      repo     = local.cb_repo
    }
  } : k => v if k != "bwgc" || var.bwgc_initial == "" }
  accept = join(",", [
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
  ])
}

data "http" "token" {
  for_each = local.lookups
  url      = each.value.token
  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "could not get a pull token from ${each.value.token}"
    }
  }
}

data "http" "manifest" {
  for_each = local.lookups
  url      = each.value.manifest
  method   = "HEAD"
  request_headers = {
    Accept        = local.accept
    Authorization = "Bearer ${jsondecode(data.http.token[each.key].response_body).token}"
  }
  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && can(regex("^sha256:[0-9a-f]{64}$", lookup(self.response_headers, "Docker-Content-Digest", "")))
      error_message = "could not look up ${each.value.manifest}"
    }
  }
}

resource "terraform_data" "pin" {
  for_each = local.lookups
  input    = "${each.value.repo}@${data.http.manifest[each.key].response_headers["Docker-Content-Digest"]}"
  lifecycle {
    ignore_changes = [input]
  }
}

locals {
  bwgc_initial    = var.bwgc_initial != "" ? var.bwgc_initial : terraform_data.pin["bwgc"].output
  bwgc_follow     = var.bwgc_image != "" ? var.bwgc_image : "${local.bwgc_repo}:${local.bwgc_tag}"
  bwgc_signer_re  = var.bwgc_signer != "" ? var.bwgc_signer : local.bwgc_signer
  country_job_ref = terraform_data.pin["country_job"].output
}
