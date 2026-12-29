# v4 with Terraform (experiment)

Creates the same Google Cloud resources as `bwgc.sh install` (and `countries`,
and the outage alert of `status --alert-email`), with the same cloud-config and
host scripts. It is a comparison, not a supported install path.

What stays in `bwgc.sh`: `migrate`, `rollback`, `restore`, `env`, `mail` and
`status`. They read the `bwgc-settings` metadata this writes, so they work on an
instance made here. Don't use `bwgc.sh countries` or `upgrade-os` on it: the
next `terraform apply` would undo them. Change `countries` or
`cos_image_family` here instead.

## Use

From Cloud Shell, after installing Terraform 1.5 or later (or OpenTofu):

```sh
# Once: a bucket for Terraform's state. Cloud Shell deletes a home folder
# that isn't visited for 120 days, so the state can't live there.
gcloud storage buckets create gs://PROJECT-bwgc-tfstate --location us-east1 \
    --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update gs://PROJECT-bwgc-tfstate --versioning

cd v4/terraform
cp example.tfvars terraform.tfvars   # and fill it in
terraform init -backend-config=bucket=PROJECT-bwgc-tfstate -backend-config=prefix=bwgc
terraform apply
```

The data disk and backup bucket refuse `terraform destroy`
(`prevent_destroy`). Secret settings never go through Terraform: set them with
`../bwgc.sh env set`, so they stay out of the state file.

## Tests (no cloud needed)

```sh
terraform init -backend=false && terraform test   # mocked plans
sh tests/cloud-config.sh                          # same cloud-config as bwgc.sh
```
