# The Google Cloud test in GitHub Actions

`v4.yml` runs `v4-gce-test.sh` when it is dispatched from the `v4` branch with
`gce` ticked. It signs in to the `bwgc-e2e` project as its own service account,
`v4-gce-ci`, through an identity pool that accepts only that workflow file on
that branch, dispatched by hand, from this repository (checked by id, so a
renamed or recreated repository does not match).

One-time setup, by a project owner, from any machine with gcloud and gh:

```sh
set -e
P=bwgc-e2e
export CLOUDSDK_CORE_PROJECT=$P   # this shell only; the default project is unchanged
gcloud services enable compute.googleapis.com iap.googleapis.com oslogin.googleapis.com \
  storage.googleapis.com iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  monitoring.googleapis.com secretmanager.googleapis.com run.googleapis.com cloudscheduler.googleapis.com \
  cloudresourcemanager.googleapis.com
gcloud iam service-accounts create v4-gce-ci --display-name "v4 Google Cloud test (GitHub Actions)"
gcloud iam service-accounts create v4-gce-inst --display-name "v4 Google Cloud test instances (no project roles)"
gcloud iam service-accounts create v4-gce-cb --display-name "v4 Google Cloud test country list refresh"
sleep 30   # new accounts take a moment to appear in IAM
SA=v4-gce-ci@$P.iam.gserviceaccount.com
for r in compute.instanceAdmin.v1 compute.networkAdmin compute.securityAdmin compute.osAdminLogin \
  iam.securityReviewer monitoring.uptimeCheckConfigEditor monitoring.alertPolicyEditor \
  monitoring.notificationChannelEditor serviceusage.serviceUsageViewer run.admin cloudscheduler.admin; do
  gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role "roles/$r" \
    --condition None --format none
done
# IAP tunnels to port 22 only.
gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role roles/iap.tunnelResourceAccessor \
  --condition "title=ssh only,expression=destination.port == 22" --format none
# Buckets and objects: only those named bwgctest-v4-*.
cat > "${TMPDIR:-/tmp}/bwgctest-v4-buckets.yaml" <<'EOF'
title: bwgctest-v4 buckets only
expression: >-
  !(resource.type in ['storage.googleapis.com/Bucket', 'storage.googleapis.com/Object',
  'storage.googleapis.com/ManagedFolder']) || resource.name.startsWith('projects/_/buckets/bwgctest-v4-')
EOF
gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role roles/storage.admin \
  --condition-from-file "${TMPDIR:-/tmp}/bwgctest-v4-buckets.yaml" --format none
# Secrets: only those named bwgctest-v4-*.
N=$(gcloud projects describe $P --format 'value(projectNumber)')
cat > "${TMPDIR:-/tmp}/bwgctest-v4-secrets.yaml" <<EOF
title: bwgctest-v4 secrets only
expression: >-
  !(resource.type in ['secretmanager.googleapis.com/Secret', 'secretmanager.googleapis.com/SecretVersion'])
  || resource.name.startsWith('projects/$N/secrets/bwgctest-v4-')
EOF
gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role roles/secretmanager.admin \
  --condition-from-file "${TMPDIR:-/tmp}/bwgctest-v4-secrets.yaml" --format none
# The country block's two custom roles, made or set here so that CI may grant them but never change them.
# Runs from a Mac leave them in place, so an existing role is updated.
role() { # role <id> <title> <permissions>: made, or set to exactly these if it exists
  if gcloud iam roles describe $1 --project $P >/dev/null 2>&1; then
    gcloud iam roles update $1 --project $P --title "$2" --stage GA --permissions $3 --format none
  else
    gcloud iam roles create $1 --project $P --title "$2" --stage GA --permissions $3 --format none
  fi
}
role bwgcCountryBlock "bitwarden_gcloud country block" \
  compute.firewalls.create,compute.firewalls.delete,compute.firewalls.get,compute.firewalls.list,compute.firewalls.update,compute.networks.updatePolicy,compute.globalOperations.get
role bwgcFirewallReader "bitwarden_gcloud firewall reader" compute.firewalls.get
# Project roles CI may grant: those two, and no other.
cat > "${TMPDIR:-/tmp}/bwgctest-v4-grants.yaml" <<EOF
title: country block roles only
expression: >-
  api.getAttribute('iam.googleapis.com/modifiedGrantsByRole', [])
  .hasOnly(['projects/$P/roles/bwgcCountryBlock', 'projects/$P/roles/bwgcFirewallReader'])
EOF
gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role roles/resourcemanager.projectIamAdmin \
  --condition-from-file "${TMPDIR:-/tmp}/bwgctest-v4-grants.yaml" --format none
# The accounts the test instances and the refresh job run as. CI may use these, and no other.
for a in v4-gce-inst v4-gce-cb; do
  gcloud iam service-accounts add-iam-policy-binding $a@$P.iam.gserviceaccount.com \
    --member "serviceAccount:$SA" --role roles/iam.serviceAccountUser
done
gcloud iam workload-identity-pools create github-v4 --location global \
  --display-name "bitwarden_gcloud v4.yml"
gcloud iam workload-identity-pools providers create-oidc v4-gha --location global \
  --workload-identity-pool github-v4 --issuer-uri https://token.actions.githubusercontent.com \
  --attribute-mapping "google.subject=assertion.sub" \
  --attribute-condition "assertion.repository_id == '261331911' && assertion.workflow_ref == 'dadatuputi/bitwarden_gcloud/.github/workflows/v4.yml@refs/heads/v4' && assertion.event_name == 'workflow_dispatch'"
gcloud iam service-accounts add-iam-policy-binding "$SA" --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/$N/locations/global/workloadIdentityPools/github-v4/*"
gh variable set V4_GCE_PROVIDER -R dadatuputi/bitwarden_gcloud \
  --body "projects/$N/locations/global/workloadIdentityPools/github-v4/providers/v4-gha"
gh variable set V4_GCE_SA -R dadatuputi/bitwarden_gcloud --body "$SA"
```

Why each role: instances, disks and images (`compute.instanceAdmin.v1`); the
static address and the network's firewall policy order (`compute.networkAdmin`);
firewall rules and the country policy (`compute.securityAdmin`); ssh to the
instances over IAP with OS Login (`compute.osAdminLogin`,
`iap.tunnelResourceAccessor`, port 22 only); reading the project's IAM to check the instance
account has no project roles (`iam.securityReviewer`); the backup bucket
(`storage.admin`, limited by an IAM condition to buckets named `bwgctest-v4-*`
and their objects); the uptime check, its alert policy and mail channel
(`monitoring.uptimeCheckConfigEditor`, `monitoring.alertPolicyEditor`,
`monitoring.notificationChannelEditor`); seeing which APIs
are on (`serviceusage.serviceUsageViewer`); the weekly country list refresh, a
Cloud Run job started by Cloud Scheduler (`run.admin`, `cloudscheduler.admin`),
and granting its two custom roles and no other (`resourcemanager.projectIamAdmin`,
limited by an IAM condition). Every role is on `bwgc-e2e` only.

CI cannot create or change roles: the two custom roles are made above, and
`bwgc.sh` leaves a role alone when it already holds the right permissions. So
the roles CI may grant give nothing beyond what it already holds
(`compute.securityAdmin` covers both), whoever it grants them to. The condition limits the roles, not
who receives them: CI could grant `bwgcCountryBlock` to any account, one outside the project
included, and that grant would outlast the run. In this test project, which holds no real
data, that adds nothing CI could not already do through its instance and ssh roles.

CI cannot create, delete or change service accounts, or act as any account but
`v4-gce-inst` and `v4-gce-cb`: IAM conditions can't limit service-account roles
by name, so the instances and the refresh job share accounts made here, and CI
holds `iam.serviceAccountUser` on those two alone. The Mac run still creates and deletes its own account, so
that path of `bwgc.sh install` stays tested there.

With `acme` ticked, the job also gets `CF_DNS_TOKEN` and `CF_ZONE_ID`, creates
`v4-e2e.north.men` pointing at the test instance, and deletes it in cleanup,
which fails the run if anything is left behind.

To take it away: `gcloud iam workload-identity-pools delete github-v4 --location global`
and `gcloud iam service-accounts delete` for `v4-gce-ci@bwgc-e2e.iam.gserviceaccount.com` and
`v4-gce-inst@bwgc-e2e.iam.gserviceaccount.com` and `v4-gce-cb@bwgc-e2e.iam.gserviceaccount.com`, then remove the project
bindings for `v4-gce-ci` and delete the two custom roles with
`gcloud iam roles delete bwgcCountryBlock --project bwgc-e2e` and the same for `bwgcFirewallReader`.
A Mac run leaves both roles in place too, since a deleted custom role keeps its name for 37 days.
