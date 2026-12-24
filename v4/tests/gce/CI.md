# The Google Cloud test in GitHub Actions

`v4.yml` runs `v4-gce-test.sh` when it is dispatched from the `v4` branch with
`gce` ticked. It signs in to the `bwgc-e2e` project as its own service account,
`v4-gce-ci`, through an identity pool that accepts only that workflow file on
that branch, dispatched by hand, from this repository (checked by id, so a
renamed or recreated repository does not match).

One-time setup, by a project owner, from any machine with gcloud and gh:

```sh
P=bwgc-e2e
gcloud config set project $P
gcloud services enable compute.googleapis.com iap.googleapis.com oslogin.googleapis.com \
  storage.googleapis.com iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  monitoring.googleapis.com
gcloud iam service-accounts create v4-gce-ci --display-name "v4 Google Cloud test (GitHub Actions)"
SA=v4-gce-ci@$P.iam.gserviceaccount.com
for r in compute.instanceAdmin.v1 compute.networkAdmin compute.securityAdmin compute.osAdminLogin \
  iap.tunnelResourceAccessor iam.serviceAccountAdmin iam.serviceAccountUser iam.securityReviewer \
  storage.admin monitoring.editor serviceusage.serviceUsageViewer; do
  gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role "roles/$r" \
    --condition None --format none
done
gcloud iam workload-identity-pools create github-v4 --location global \
  --display-name "bitwarden_gcloud v4.yml"
gcloud iam workload-identity-pools providers create-oidc v4 --location global \
  --workload-identity-pool github-v4 --issuer-uri https://token.actions.githubusercontent.com \
  --attribute-mapping "google.subject=assertion.sub" \
  --attribute-condition "assertion.repository_id == '261331911' && assertion.workflow_ref == 'dadatuputi/bitwarden_gcloud/.github/workflows/v4.yml@refs/heads/v4' && assertion.event_name == 'workflow_dispatch'"
N=$(gcloud projects describe $P --format 'value(projectNumber)')
gcloud iam service-accounts add-iam-policy-binding "$SA" --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/$N/locations/global/workloadIdentityPools/github-v4/*"
gh variable set V4_GCE_PROVIDER -R dadatuputi/bitwarden_gcloud \
  --body "projects/$N/locations/global/workloadIdentityPools/github-v4/providers/v4"
gh variable set V4_GCE_SA -R dadatuputi/bitwarden_gcloud --body "$SA"
```

Why each role: instances, disks and images (`compute.instanceAdmin.v1`); the
static address and the network's firewall policy order (`compute.networkAdmin`);
firewall rules and the country policy (`compute.securityAdmin`); ssh to the
instances over IAP with OS Login (`compute.osAdminLogin`,
`iap.tunnelResourceAccessor`); the test instance's own service account
(`iam.serviceAccountAdmin`, `iam.serviceAccountUser`); reading the project's
IAM to check that account has no project roles (`iam.securityReviewer`); the
backup bucket (`storage.admin`); the uptime check (`monitoring.editor`); seeing
which APIs are on (`serviceusage.serviceUsageViewer`). Every role is on
`bwgc-e2e` only.

With `acme` ticked, the job also gets `CF_DNS_TOKEN` and `CF_ZONE_ID`, creates
`v4-e2e.north.men` pointing at the test instance, and deletes it in cleanup,
which fails the run if anything is left behind.

To take it away: `gcloud iam workload-identity-pools delete github-v4 --location global`
and `gcloud iam service-accounts delete v4-gce-ci@bwgc-e2e.iam.gserviceaccount.com`,
then remove the project bindings for that account.
