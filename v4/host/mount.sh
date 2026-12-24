#!/bin/sh
# bootcmd: mount the data disk, formatting it only when it is brand new.
set -eu
dev=/dev/disk/by-id/google-$1; mnt=$2
i=0
until [ -b "$dev" ]; do i=$((i + 1)); [ "$i" -lt 30 ] || { echo "bwgc: no $dev" >&2; exit 1; }; sleep 2; done
rc=0; blkid -p "$dev" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && [ "$(head -c 1048576 "$dev" | tr -d '\000' | wc -c)" -eq 0 ]; then
	echo "bwgc: $dev is blank, formatting it"
	mkfs.ext4 -q -m 0 -E lazy_itable_init=0,lazy_journal_init=0,discard "$dev"
fi
fsck.ext4 -p "$dev" || [ $? -le 1 ]
mkdir -p "$mnt"
mountpoint -q "$mnt" || mount -t ext4 -o discard,defaults "$dev" "$mnt"
