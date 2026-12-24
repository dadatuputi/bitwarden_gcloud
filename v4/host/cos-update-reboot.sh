#!/bin/sh
# Reboot only when update-engine has staged an update that needs one.
set -eu
STATUS="$(update_engine_client --status 2>/dev/null || true)"
[ -n "$STATUS" ] || { echo "cos-update-reboot: could not query update_engine" >&2; exit 0; }
CURRENT_OP="$(printf '%s\n' "$STATUS" | sed -n 's/^CURRENT_OP=//p')"
if [ "${CURRENT_OP:-}" = UPDATE_STATUS_UPDATED_NEED_REBOOT ]; then
	# Wait for a running image update or backup to finish first.
	exec 9> /run/bwgc.lock
	flock -w 10800 9 || true
	echo "cos-update-reboot: staged update, rebooting"
	systemctl reboot
fi
