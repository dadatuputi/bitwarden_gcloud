# Findings from an end-to-end run of the published documentation. Each assertion
# here corresponds to a defect that reached a real instance.
mig=$(cat "$ROOT/utilities/migrate-to-data-disk.sh")
upg=$(cat "$ROOT/utilities/upgrade-cos.sh")

# A power cycle neither flushes page cache nor unmounts, so a file written
# seconds earlier reaches the disk short and the fsck in bootcmd zero-fills the
# tail. That corrupted .env on the data disk and left the vault dead.
# Matched against code only: a comment explains why reset is not used.
mig_code=$(grep -vE '^[[:space:]]*#' "$ROOT/utilities/migrate-to-data-disk.sh")
assert_not_contains "$mig_code" "instances reset" "never hard-resets the instance"
# Stopping an instance releases its ephemeral external address, so the vault
# would come back on a different IP with DNS still pointing at the old one. An
# in-guest reboot is graceful and leaves the instance running.
assert_not_contains "$mig_code" "instances stop"  "does not stop the instance to reboot it"
assert_not_contains "$mig_code" "instances start" "does not start it again, having not stopped it"
assert_contains "$mig" "sudo systemctl reboot"    "reboots from inside the guest"
assert_contains "$mig" "sync; sudo systemctl reboot" "flushes in the same command that reboots"
# ssh answers again before the old boot has finished going down, so a changed
# boot id is what proves the reboot happened.
assert_contains "$mig" "boot_id"                  "verifies the reboot by boot id"

# The timers and the stack are brought up in cloud-init runcmd, after the mount.
assert_contains "$mig" "cloud-init status --wait" "waits for cloud-init before checking its work"
assert_contains "$upg" "cloud-init status --wait" "the upgrade waits too"

# A run that copied the data but never wrote the metadata is not a finished
# migration: nothing remounts the disk on the next boot.
assert_contains "$mig" "Finish the interrupted migration?" "offers to finish an interrupted run"
assert_contains "$mig" 'RESUME=0'                 "a normal run does not take the resume path"
assert_contains "$mig" 'if [ "$RESUME" -eq 0 ]; then' "the copy steps are skipped when resuming"

# A failed copy must not leave a mounted partial copy that a re-run resumes from.
assert_contains "$mig" "sudo rm -rf \$MOUNT/bitwarden_gcloud; sudo umount \$MOUNT" \
	"a failed copy removes the partial copy and unmounts the disk"
# Declining a prompt after the copy must not leave the vault stopped, nor
# running from a disk that is not remounted at boot.
assert_contains "$mig" "trap roll_back EXIT" "an exit before the reboot puts the vault back where it was"
assert_contains "$mig" "remove-metadata \"\$INSTANCE\" --zone \"\$ZONE\" --keys user-data" \
	"and undoes the metadata it wrote"

assert_contains "$mig" "trap 'exit 130' INT TERM" "Ctrl-C rolls back"
assert_contains "$mig" "exit 129' HUP" "so does a dropped session, logging where the terminal has gone"
assert_contains "$mig" ".bwgc-copying" "an unfinished copy is marked, so a re-run copies again instead of resuming"
assert_contains "$mig" "Not copying over it." "an existing deployment on the disk is never overwritten"
assert_contains "$upg" "trap 'on_exit" "the upgrade puts the old instance back on an early exit"
assert_contains "$mig" "block_until_reboot_is_needed|reboot-on-update' \"\$OLD_STARTUP\"" "only the old reboot watcher's startup-script is removed"
assert_contains "$mig" "startup-script=\"\$OLD_STARTUP\"" "and a roll back puts it back"
assert_contains "$mig" "moved local backups" "local backups are moved to the data disk, not deleted"
assert_contains "$mig" "~/bwgc-local-backups" "or set aside when they do not fit"
assert_contains "$mig" "[ ! -L ~/bitwarden_gcloud ]" "but never when the old path already points at the data disk"
for s_ in "$mig" "$upg"; do
	assert_not_contains "$s_" "pass pass:" "the backup key never goes on a command line"
	assert_contains "$s_" "docker exec backup sh -c '\"'\"'[ -n \"\$BACKUP_ENCRYPTION_KEY\" ]" \
		"whether backups are encrypted is asked of the backup container, which sees the key without quotes"
	assert_contains "$s_" "*.aes256) BACKUP_ENC=yes" "and the downloaded archive's name has the last word"
done
first_confirm=$(printf '%s' "$upg" | grep -n 'confirm "Stop $INSTANCE and delete it' | cut -d: -f1)
first_stop=$(printf '%s' "$upg" | grep -n 'gcloud compute instances stop' | head -1 | cut -d: -f1)
if [ -n "$first_confirm" ] && [ -n "$first_stop" ] && [ "$first_confirm" -lt "$first_stop" ]; then
	pass "the delete-first confirmation comes before anything is stopped"
else
	fail "the delete-first confirmation comes before anything is stopped" "confirm at $first_confirm, stop at $first_stop"
fi

# The old instructions built a 30 GB boot disk, so the free-tier arithmetic has
# to use the disk the instance actually has.
assert_contains "$mig" "disks describe" "reads the real boot disk size"
assert_not_contains "$mig" "BOOT_MIN"   "does not treat the image minimum as the boot size"
if printf '%s' "$mig" | grep -q 'sync"$'; then
	pass "flushes again after writing to the data disk"
else
	fail "flushes again after writing to the data disk"
fi

# vaultwarden runs as root unless PUID/PGID are set, so its log is root-owned on
# a stock install and ": >" cannot truncate it.
assert_contains "$mig" "sudo truncate -s 0 bitwarden/bitwarden.log" \
	"truncates the root-owned vault log with sudo"
assert_not_contains "$mig" ": > bitwarden/bitwarden.log" \
	"does not truncate the log as the login user"
# The vault is stopped either side of that truncate.
if printf '%s' "$mig" | grep -q 'compose start bitwarden >/dev/null; \\'; then
	pass "restarts the vault if clearing the log fails"
else
	fail "restarts the vault if clearing the log fails" "no restart on the failure path"
fi

# Step 2 backs up through the backup container, and BACKUP ships commented out.
# The check has to happen before Step 1, which stops the vault and prunes images.
assert_contains "$mig" "The backup container is not running" \
	"explains an unconfigured backup rather than failing on docker exec"
assert_contains "$mig" "BACKUP_ENCRYPTION_KEY is not set" \
	"checks the key the verify and the downloaded copy both need"
first_check=$(printf '%s' "$mig" | grep -n "backup container is not running" | head -1 | cut -d: -f1)
step_one=$(printf '%s' "$mig" | grep -n "Step 1/7" | head -1 | cut -d: -f1)
if [ -n "$first_check" ] && [ -n "$step_one" ] && [ "$first_check" -lt "$step_one" ]; then
	pass "the preflight runs before anything is changed"
else
	fail "the preflight runs before anything is changed" "check at $first_check, Step 1 at $step_one"
fi

# ssh answers before cloud-init mounts the disk, so waiting on ssh and then
# running df reports a failure that is really a race.
assert_contains "$mig" "waiting for cloud-init to mount" "waits for the mount, not just for ssh"
assert_contains "$mig" "never mounted after the reboot"  "reports a mount that never appears"

# cloud-init starts the stack as soon as the disk mounts, so an unconditional
# compose up loses a race with it on the container names.
assert_contains "$mig" "systemctl is-active bwgc.service" "migration defers to bwgc.service"
assert_contains "$upg" "systemctl is-active bwgc.service" "upgrade defers to bwgc.service"

# rclone is optional; asking for it unconditionally prints an ERROR at exactly
# the moment a user is watching for a backup failure.
assert_not_contains "$mig" "backup.sh local,rclone" "does not demand an rclone backup"

# The plan block described --overlap regardless of the mode actually chosen,
# and delete-first is the default.
assert_contains "$upg" "and its boot disk are DELETED" "the plan says when the old instance is deleted"
assert_not_contains "$upg" "The old instance is stopped, not deleted. Rollback" \
	"the plan does not promise a rollback that delete-first removes"

# Container-written files are root-owned, so a bare rm -rf leaves a partial tree.
if printf '%s' "$mig" | grep -q "[^o] rm -rf ~/bitwarden_gcloud"; then
	fail "every documented rm -rf uses sudo"
else
	pass "every documented rm -rf uses sudo"
fi

# Iteration 3: both scripts started the stack themselves as a fallback when
# bwgc.service "was not active yet". That check is a point-in-time sample, and
# on a real run both sides created a network named bitwarden_gcloud_default one
# millisecond apart. Every container start then failed with "network ... is
# ambiguous (2 matches found on name)", and the supervise timer failed the same
# way every five minutes indefinitely.
for f in migrate-to-data-disk.sh upgrade-cos.sh; do
	body=$(grep -vE '^[[:space:]]*#' "$ROOT/utilities/$f")
	if printf '%s' "$body" | grep -q 'is-active bwgc.service.*compose up'; then
		fail "$f: does not start the stack alongside bwgc.service"
	else
		pass "$f: does not start the stack alongside bwgc.service"
	fi
	assert_contains "$(cat "$ROOT/utilities/$f")" "waiting for bwgc.service to start the stack" \
		"$f: waits for bwgc.service instead"
	assert_contains "$(cat "$ROOT/utilities/$f")" 'STACK_STATE" != active' \
		"$f: fails loudly when the stack never comes up"
done

# upgrade-cos.sh defaulted the data disk to bwgc-data and aborted after stopping
# the stack and the instance. In a project holding a bwgc-data disk in the same
# zone it would have carried over the wrong disk without asking.
# DISK_NAME must start empty, or the derivation never runs and the default is
# used blindly again.
if grep -qE '^DISK_NAME=$' "$ROOT/utilities/upgrade-cos.sh"; then
	pass "the disk name starts unset so it can be derived"
else
	fail "the disk name starts unset so it can be derived" "$(grep -n '^DISK_NAME=' "$ROOT/utilities/upgrade-cos.sh" | head -1)"
fi
assert_contains "$upg" 'DISK_NAME_DEFAULT'          "keeps the fallback separate from what was asked for"
assert_contains "$upg" 'data disk read from'        "reads the data disk off the instance"
assert_contains "$upg" 'No disk named $DISK_NAME'   "checks the disk exists"
first_disk_check=$(printf '%s' "$upg" | grep -n 'No disk named' | head -1 | cut -d: -f1)
stop_stack=$(printf '%s' "$upg" | grep -n 'stop the stack and release the data disk' | head -1 | cut -d: -f1)
if [ -n "$first_disk_check" ] && [ -n "$stop_stack" ] && [ "$first_disk_check" -lt "$stop_stack" ]; then
	pass "the disk check runs before the stack is stopped"
else
	fail "the disk check runs before the stack is stopped" "check at $first_disk_check, stop at $stop_stack"
fi

# rclone is optional, and the ERROR landed in the step described as "back up and
# verify before touching anything", immediately before the instance is deleted.
assert_not_contains "$upg" "backup.sh local,rclone" "the upgrade does not demand an rclone backup"

# DNS may not point at the instance yet. That must not become the exit status of
# an upgrade that otherwise worked.
assert_contains "$upg" "external check above is informational" "the external check cannot fail the run"

# A reader who presses Enter should get the cautious answer at every prompt. The
# prompt guarding "sudo rm -rf ~/bitwarden_gcloud" defaulted to yes.
for f in migrate-to-data-disk.sh upgrade-cos.sh; do
	if grep -q '\[Y/n\]' "$ROOT/utilities/$f"; then
		fail "$f: every prompt defaults to no" "$(grep -n '\[Y/n\]' "$ROOT/utilities/$f" | head -1)"
	else
		pass "$f: every prompt defaults to no"
	fi
done
# A step called "verify" that prints a bare header gives no signal either way.
assert_contains "$upg" "no DOMAIN in .env, skipped" "the vault check reports when it is skipped"
assert_contains "$upg" "no answer yet" "the vault check reports when it gets nothing"
# The step numbering announced 6/6 and then 7/7.
if printf '%s' "$upg" | grep -q 'Step [0-9]/6:'; then
	fail "the upgrade uses one step denominator" "$(printf '%s' "$upg" | grep -o 'Step [0-9]/6:' | head -1)"
else
	pass "the upgrade uses one step denominator"
fi

# Iteration 5: the plan printed before the prerequisite checks, so it could
# advertise creating a disk on a host that already had one, and a reader could
# not see that anything had been verified before being asked to approve.
plan_line=$(printf '%s' "$mig" | grep -n 'say "Plan"' | head -1 | cut -d: -f1)
guard_line=$(printf '%s' "$mig" | grep -n 'already mounted, holds a deployment' | head -1 | cut -d: -f1)
pre_line=$(printf '%s' "$mig" | grep -n 'backup container is not running' | head -1 | cut -d: -f1)
if [ -n "$plan_line" ] && [ -n "$guard_line" ] && [ "$guard_line" -lt "$plan_line" ]; then
	pass "the re-entry guard runs before the plan is printed"
else
	fail "the re-entry guard runs before the plan is printed" "guard=$guard_line plan=$plan_line"
fi
if [ -n "$plan_line" ] && [ -n "$pre_line" ] && [ "$pre_line" -lt "$plan_line" ]; then
	pass "the backup preflight runs before the plan is printed"
else
	fail "the backup preflight runs before the plan is printed" "preflight=$pre_line plan=$plan_line"
fi

# A space between the command substitution and the path made curl treat
# /api/version as a second URL, in a command printed for the user to paste.
if printf '%s' "$mig" | grep -q ') /api/version'; then
	fail "the printed curl has no stray space before the path"
else
	pass "the printed curl has no stray space before the path"
fi

# Iteration 6: both wiki pages state that .env comes back from inside the backup
# archive. backup.sh only includes it when BACKUP_ENV=true, which ships false, so
# the archive was a database with no configuration behind it.
# Whether the backup is encrypted, and whether it carries .env, are the
# operator's choices. The scripts report which case they are in; they do not
# refuse either. Only a backup that cannot be taken at all stops the run.
for f in migrate-to-data-disk.sh upgrade-cos.sh; do
	body=$(cat "$ROOT/utilities/$f")
	assert_contains "$body" "BACKUP_ENC=" "$f: detects whether the backup is encrypted"
	assert_contains "$body" "BACKUP_HAS_ENV=" "$f: detects whether the backup carries .env"
	assert_contains "$body" "includes .env" "$f: says what the archive will contain"
	assert_contains "$body" "BACKUP_ENCRYPTION_KEY" "$f: names the key so it can be recorded"
	# Refusals in these scripts print a heredoc naming the setting and ending
	# "Nothing has been changed." before exit 1. Reporting lines do not.
	if printf '%s' "$body" | grep -B12 'Nothing has been changed' | grep -qE 'BACKUP_(ENV|ENCRYPTION_KEY)'; then
		fail "$f: does not refuse over an unencrypted or config-less backup"
	else
		pass "$f: does not refuse over an unencrypted or config-less backup"
	fi
done
# Both cases have to be described, not just the encrypted one.
assert_contains "$mig" "encrypted   NO" "the unencrypted case is spelled out"
assert_contains "$(cat "$ROOT/.env.template")" "Both combinations are" "the template presents this as a choice"

# Delete-first is the default, so the closing summary must not describe an
# instance that no longer exists.
assert_contains "$upg" "were deleted before the rebuild" "the summary matches delete-first"
if printf '%s' "$upg" | grep -q 'DELETE_FIRST" -eq 1 ]; then'; then
	pass "the summary branches on the mode actually used"
else
	fail "the summary branches on the mode actually used"
fi

# Iteration 7: removing the encryption requirement left the rest of the script
# assuming encryption. An unencrypted deployment writes bw_backup_*.tar.gz with
# no .aes256 suffix, so the glob found nothing and the verify ran openssl over a
# plain gzip and died on "bad decrypt" after the backup had already been taken.
for f in migrate-to-data-disk.sh upgrade-cos.sh; do
	body=$(cat "$ROOT/utilities/$f")
	if printf '%s' "$body" | grep -q 'backups/\*\.aes256'; then
		fail "$f: finds unencrypted archives too" "still globs only *.aes256"
	else
		pass "$f: finds unencrypted archives too"
	fi
	assert_contains "$body" 'bw_backup_*' "$f: globs by name, not by extension"
	assert_contains "$body" '*.aes256)'   "$f: branches on whether the archive is encrypted"
	assert_contains "$body" 'tar tzf /data/backups/' "$f: verifies a plain archive without openssl"
done

# Iteration 8: the script told every user their downloaded backup was encrypted,
# four lines after reporting "encrypted NO".
assert_contains "$upg" 'It is NOT encrypted' "says so when the pulled backup is not encrypted"
if printf '%s' "$upg" | grep -B3 'It is encrypted with BACKUP_ENCRYPTION_KEY' | grep -q 'BACKUP_ENC'; then
	pass "the encryption notice is conditional"
else
	fail "the encryption notice is conditional" "it claims encryption unconditionally"
fi

# Iteration 10: the re-entry guard matched any bwgc metadata, so an instance
# still naming a disk that had been replaced was reported as "The migration is
# complete" while the recorded layout pointed at a disk that no longer exists,
# and the documented repair was refused.
assert_contains "$mig" 'grep -c "google-$DISK_NAME"' "the guard matches the disk this run is about"
if printf '%s' "$mig" | grep -q "grep -c 'bwgc'"; then
	fail "the guard does not match any bwgc metadata at all"
else
	pass "the guard does not match any bwgc metadata at all"
fi
assert_contains "$mig" 'metadata does not name $DISK_NAME' "says which disk the metadata is missing"
assert_contains "$mig" 'records $DISK_NAME' "names the disk when it declares the migration complete"

assert_contains "$mig" 'TARGET_GB=$(( PAYLOAD_GB + HEADROOM_GB ))' "--force sizes the disk to hold the vault"
assert_contains "$mig" "cos-update-strategy=update_enabled, or COS 117+" "--print-cloud-config names the metadata it needs beside it"

# The local backup copy may be an unencrypted tar of the vault.
assert_contains "$mig" 'chmod 700 "$LOCAL_BACKUP_DIR"' "the local backup directory is private"
assert_contains "$upg" 'chmod 700 "$LOCAL_BACKUP_DIR"' "the upgrade's local backup directory is private"
