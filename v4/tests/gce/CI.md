# The Google Cloud test in GitHub Actions

`v4.yml` runs `v4-gce-test.sh` when it is dispatched from the `v4` branch with
`gce` ticked. It signs in to the `bwgc-e2e` project as its own service account,
`v4-gce-ci`, through an identity pool that accepts only that workflow file on
that branch, dispatched by hand or pushed, from this repository (checked by id, so a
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
  iap.tunnelResourceAccessor iam.securityReviewer monitoring.editor serviceusage.serviceUsageViewer; do
  gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role "roles/$r" \
    --condition None --format none
done
# Buckets and objects: only those named bwgctest-v4-*.
gcloud projects add-iam-policy-binding $P --member "serviceAccount:$SA" --role roles/storage.admin \
  --condition "title=bwgctest-v4 buckets only,expression=!(resource.type in ['storage.googleapis.com/Bucket', 'storage.googleapis.com/Object', 'storage.googleapis.com/ManagedFolder']) || resource.name.startsWith('projects/_/buckets/bwgctest-v4-')" \
  --format none
# The account the test instances run as. CI may attach it, and nothing else.
gcloud iam service-accounts create v4-gce-inst --display-name "v4 Google Cloud test instances (no project roles)"
gcloud iam service-accounts add-iam-policy-binding v4-gce-inst@$P.iam.gserviceaccount.com \
  --member "serviceAccount:$SA" --role roles/iam.serviceAccountUser
gcloud iam workload-identity-pools create github-v4 --location global \
  --display-name "bitwarden_gcloud v4.yml"
gcloud iam workload-identity-pools providers create-oidc v4 --location global \
  --workload-identity-pool github-v4 --issuer-uri https://token.actions.githubusercontent.com \
  --attribute-mapping "google.subject=assertion.sub" \
  --attribute-condition "assertion.repository_id == '261331911' && assertion.workflow_ref == 'dadatuputi/bitwarden_gcloud/.github/workflows/v4.yml@refs/heads/v4' && assertion.event_name in ['workflow_dispatch', 'push']"
N=$(gcloud projects describe $P --format 'value(projectNumber)')
gcloud iam service-accounts add-iam-policy-binding "$SA" --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/$N/locations/global/workloadIdentityPools/github-v4/*"
gh variable set V4_GCE_PROVIDER -R dadatuputi/bitwarden_gcloud \
  --body "projects/$N/locations/global/workloadIdentityPools/github-v4/providers/v4"
gh variable set V4_GCE_SA -R dadatuputi/bitwarden_gcloud --body "$SA"

# Registry for the image a week-long test VM follows (pushed on every push to v4).
gcloud services enable artifactregistry.googleapis.com
gcloud artifacts repositories create bwgc-v4-test --location us-east1 --repository-format docker \
  --description "v4 test images; nothing installs follow these"
cat > /tmp/keep3.json <<'EOF'
[{"name": "keep-3", "action": {"type": "Keep"}, "mostRecentVersions": {"keepCount": 3}},
 {"name": "delete-old", "action": {"type": "Delete"}, "condition": {"olderThan": "1d"}}]
EOF
gcloud artifacts repositories set-cleanup-policies bwgc-v4-test --location us-east1 \
  --policy /tmp/keep3.json --no-dry-run
gcloud artifacts repositories add-iam-policy-binding bwgc-v4-test --location us-east1 \
  --member "serviceAccount:$SA" --role roles/artifactregistry.writer
gcloud artifacts repositories add-iam-policy-binding bwgc-v4-test --location us-east1 \
  --member allUsers --role roles/artifactregistry.reader
gh variable set V4_TEST_REGISTRY -R dadatuputi/bitwarden_gcloud --body us-east1-docker.pkg.dev/$P/bwgc-v4-test
```

Why each role: instances, disks and images (`compute.instanceAdmin.v1`); the
static address and the network's firewall policy order (`compute.networkAdmin`);
firewall rules and the country policy (`compute.securityAdmin`); ssh to the
instances over IAP with OS Login (`compute.osAdminLogin`,
`iap.tunnelResourceAccessor`); reading the project's IAM to check the instance
account has no project roles (`iam.securityReviewer`); the backup bucket
(`storage.admin`, limited by an IAM condition to buckets named `bwgctest-v4-*`
and their objects); the uptime check (`monitoring.editor`); seeing which APIs
are on (`serviceusage.serviceUsageViewer`). Every role is on `bwgc-e2e` only.

CI cannot create, delete or change service accounts, or act as any account but
`v4-gce-inst`: IAM conditions can't limit service-account roles by name, so the
instances share one account made here, and CI holds `iam.serviceAccountUser` on
that account alone. The Mac run still creates and deletes its own account, so
that path of `bwgc.sh install` stays tested there.

The registry: the `testimage` job pushes `bwgc:4-test` there on every push to
`v4` and signs it. The writer role is on that one repository only. It is
readable by anyone so a test instance pulls it the way installs pull ghcr.io,
with no credential; the cleanup policy keeps the newest three images, inside
Artifact Registry's free 0.5 GB.

With `acme` ticked, the job also gets `CF_DNS_TOKEN` and `CF_ZONE_ID`, creates
`v4-e2e.north.men` pointing at the test instance, and deletes it in cleanup,
which fails the run if anything is left behind.

To take it away: `gcloud artifacts repositories delete bwgc-v4-test --location us-east1`,
`gcloud iam workload-identity-pools delete github-v4 --location global`
and `gcloud iam service-accounts delete` for `v4-gce-ci@bwgc-e2e.iam.gserviceaccount.com` and
`v4-gce-inst@bwgc-e2e.iam.gserviceaccount.com`, then remove the project bindings for `v4-gce-ci`.
