# The order of operations in upgrade-cos.sh is the safety property. These run
# the real script against the gcloud mock and assert on the recorded call order.

run_upgrade() {
	GCLOUD_LOG="$WORK/calls.log"
	BWGC_WAIT_TRIES=2
	BWGC_WAIT_SLEEP=0
	BWGC_STACK_TRIES=2
	# The upgrade's whole premise is that the data disk already exists.
	MOCK_DISK_EXISTS=1
	export GCLOUD_LOG BWGC_WAIT_TRIES BWGC_WAIT_SLEEP BWGC_STACK_TRIES MOCK_DISK_EXISTS
	: > "$GCLOUD_LOG"
	( cd "$WORK" && "$ROOT/utilities/upgrade-cos.sh" \
		--instance vault-old --zone us-central1-a --yes "$@" ) >"$WORK/out" 2>&1
	UPGRADE_STATUS=$?
	CALLS=$(cat "$GCLOUD_LOG")
	OUTPUT=$(cat "$WORK/out")
}

# --- default: delete first -------------------------------------------------
run_upgrade
assert_status "$UPGRADE_STATUS" 0 "default run succeeds"
assert_contains "$CALLS" "images describe-from-family cos-129-lts" "resolves the newest live LTS family"
assert_not_contains "$CALLS" "describe-from-family cos-109-lts"    "does not consider the dead 109 family"

# The whole point of delete-first.
assert_before "$CALLS" "instances delete vault-old" "instances create vault-old-129" \
	"old instance is deleted BEFORE the replacement is created"

# ...but never before the vault is safe.
assert_before "$CALLS" "backup.sh local" "instances delete vault-old" \
	"backup is taken before anything is destroyed"
assert_before "$CALLS" "compute scp" "instances delete vault-old" \
	"backup is pulled locally before anything is destroyed"
assert_before "$CALLS" "detach-disk" "instances delete vault-old" \
	"data disk is detached before the instance is deleted"

# The data disk must be present at first boot or cloud-init cannot mount it.
assert_contains "$CALLS" "name=bwgc-data,device-name=bwgc-data" \
	"replacement is created with the data disk already attached"
assert_contains "$CALLS" "cos-update-strategy=update_enabled" \
	"replacement is created with OS updates enabled"

# The replacement can give the owner a different uid than the data disk carries.
assert_before "$CALLS" "stat -c %U /mnt/disks/bwgc/bitwarden_gcloud" "instances delete vault-old" \
	"the deployment's owner is read before the old instance is deleted"
assert_contains "$CALLS" "id -u tester" "the owner's uid is looked up on the replacement"
assert_before "$CALLS" "-uid \$OU -exec chown -h \$NU" "ssh vault-old-129 --zone us-central1-a --command cat > ~/.bwgc-compose.sh" \
	"the owner's files are re-owned before the shell setup needs them"

assert_contains "$CALLS" "systemctl stop bwgc-supervise.timer bwgc-supervise.service bwgc.service" \
	"the supervisor is stopped so it cannot restart the stack before the unmount"
assert_contains "$CALLS" ",enable-oslogin=" "other instance metadata is carried over"
assert_contains "$CALLS" "--network-tier STANDARD" "the network tier is carried over"
assert_not_contains "$CALLS" "delete-access-config" "delete-first leaves the address to the delete"

MOCK_SA='' MOCK_SCOPES=''
export MOCK_SA MOCK_SCOPES
run_upgrade
unset MOCK_SA MOCK_SCOPES
assert_contains "$CALLS" "--no-service-account --no-scopes" \
	"an instance with no service account gets none on the replacement"

MOCK_USER_DATA='    OnCalendar=*-*-* 21:30:00'
export MOCK_USER_DATA
run_upgrade
assert_contains "$OUTPUT" "reboot window    21:30" "the reboot window is read from the old cloud-config"
run_upgrade --reboot-time 04:15
unset MOCK_USER_DATA
assert_contains "$OUTPUT" "reboot window    04:15" "unless --reboot-time is given"

MOCK_AC_NAME='' MOCK_NATIP=''
export MOCK_AC_NAME MOCK_NATIP
run_upgrade
unset MOCK_AC_NAME MOCK_NATIP
assert_contains "$CALLS" "--no-address" "an instance with no external IP gets none on the replacement"
run_upgrade
assert_not_contains "$CALLS" "--no-address" "and one with an external IP keeps one"

run_upgrade --reboot-time 06:00:00
assert_status "$UPGRADE_STATUS" 2 "a reboot time that is not HH:MM is refused"
assert_not_contains "$CALLS" "instances stop" "before anything is stopped"

MOCK_DEPLOY_OWNER='x;rm -rf /'
export MOCK_DEPLOY_OWNER
run_upgrade
unset MOCK_DEPLOY_OWNER
assert_status "$UPGRADE_STATUS" 0 "an owner name that is not a plain login does not stop the upgrade"
assert_not_contains "$CALLS" "id -u x;" "and is never put into a remote command"

# --- --overlap: the reverse order -----------------------------------------
run_upgrade --overlap
assert_status "$UPGRADE_STATUS" 0 "--overlap run succeeds"
assert_before "$CALLS" "instances create vault-old-129" "instances delete vault-old" \
	"--overlap creates the replacement before deleting the old instance"
assert_before "$CALLS" "delete-access-config vault-old" "instances create vault-old-129" \
	"--overlap frees the reserved address from the stopped instance first"
MOCK_FAIL_CREATE=1 MOCK_STATUS=TERMINATED
export MOCK_FAIL_CREATE MOCK_STATUS
run_upgrade --overlap
unset MOCK_FAIL_CREATE MOCK_STATUS
assert_status "$UPGRADE_STATUS" 1 "a failed create under --overlap exits non-zero"
assert_contains "$CALLS" "add-access-config vault-old" "and gives the address back to the old instance"
assert_contains "$CALLS" "--access-config-name external-nat --address 35.1.2.3 --network-tier STANDARD" \
	"on its old network tier"
assert_contains "$CALLS" "attach-disk vault-old --disk bwgc-data" "reattaches the data disk to it"
assert_contains "$CALLS" "instances start vault-old" "and starts it again"

MOCK_FAIL_CREATE=1
export MOCK_FAIL_CREATE
run_upgrade
unset MOCK_FAIL_CREATE
assert_contains "$OUTPUT" "Build the replacement by hand" "a failed create after delete-first prints the way to rebuild"
assert_not_contains "$CALLS" "instances start vault-old" "and does not try to start the deleted instance"

MOCK_FAIL_CREATE=1 MOCK_CREATE_LANDED=1 MOCK_STATUS=TERMINATED
export MOCK_FAIL_CREATE MOCK_CREATE_LANDED MOCK_STATUS
run_upgrade --overlap
unset MOCK_FAIL_CREATE MOCK_CREATE_LANDED MOCK_STATUS
assert_contains "$OUTPUT" "vault-old-129 exists even though its creation reported an error" \
	"a create that went through despite its error is reported"
assert_not_contains "$CALLS" "instances start vault-old " "and the old instance is not started against the same disk"
assert_not_contains "$CALLS" "attach-disk vault-old " "nor is the disk taken back"
assert_contains "$OUTPUT" "gcloud compute instances attach-disk vault-old --disk bwgc-data" \
	"but the commands to go back are printed"

MOCK_NEW_EXISTS=1
export MOCK_NEW_EXISTS
run_upgrade
unset MOCK_NEW_EXISTS
assert_status "$UPGRADE_STATUS" 1 "a replacement name that is already taken is refused"
assert_not_contains "$CALLS" "backup.sh" "before anything runs"

MOCK_LOGIN=someoneelse
export MOCK_LOGIN
run_upgrade
unset MOCK_LOGIN
assert_status "$UPGRADE_STATUS" 1 "an ssh login that does not own the deployment is refused"
assert_contains "$OUTPUT" "--ssh-user tester" "and the owner is named"
assert_not_contains "$CALLS" "backup.sh" "before anything runs"

MOCK_LOGIN=someoneelse
export MOCK_LOGIN
run_upgrade --ssh-user tester
unset MOCK_LOGIN
assert_contains "$CALLS" "compute ssh tester@vault-old" "--ssh-user connects as the owner"

# --- --keep-old: no deletion at all ---------------------------------------
run_upgrade --keep-old
assert_not_contains "$CALLS" "instances delete vault-old" "--keep-old never deletes the old instance"

# --- failure is loud, and does not suggest going backwards ----------------
MOCK_UNREACHABLE_HOST=vault-old-129
export MOCK_UNREACHABLE_HOST
run_upgrade --overlap
unset MOCK_UNREACHABLE_HOST
assert_status "$UPGRADE_STATUS" 1 "unreachable replacement exits non-zero"
assert_contains "$OUTPUT" "never became reachable"  "says plainly what failed"
assert_contains "$OUTPUT" "regression, not a recovery" \
	"refuses to present the old milestone as a fix"

# --- a family that answers globally but has no image in the zone yet ---------
# The create in Step 3 resolves the family in the zone, so the probe must too,
# or the old instance is deleted and the replacement fails to build. Seen on
# the first real run of tests/e2e: cos-133-lts live, not yet in us-central1-a.
MOCK_LIVE_FAMILIES="133 129"
MOCK_ZONE_MISSING_FAMILY=133
export MOCK_LIVE_FAMILIES MOCK_ZONE_MISSING_FAMILY
run_upgrade
assert_status "$UPGRADE_STATUS" 0 "a family still rolling out is skipped for the next one"
assert_contains "$CALLS" "describe-from-family cos-133-lts --project cos-cloud --zone us-central1-a" "the family probe asks the zone"
assert_contains "$OUTPUT" "newest live LTS family in us-central1-a: cos-129-lts" "the newest family present in the zone is chosen"
assert_contains "$CALLS" "instances create vault-old-129" "the replacement is built from the family the zone has"

# Named explicitly, the same family stops the run before anything is touched.
run_upgrade --image-family cos-133-lts
assert_status "$UPGRADE_STATUS" 1 "a family with no image in the zone is refused"
assert_contains "$OUTPUT" "no image available in us-central1-a" "the refusal names the zone"
assert_contains "$OUTPUT" "Nothing has been changed." "the refusal says nothing was changed"
assert_not_contains "$CALLS" "instances stop" "nothing is stopped for a family the zone lacks"
assert_not_contains "$CALLS" "instances delete" "nothing is deleted for a family the zone lacks"
unset MOCK_LIVE_FAMILIES MOCK_ZONE_MISSING_FAMILY

