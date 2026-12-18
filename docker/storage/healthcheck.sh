#!/bin/sh
# shellcheck shell=sh
set -eu

DISK_DIR=${DISK_DIR:-/mnt/disk}
LOCAL_BRANCH=${LOCAL_BRANCH:-$DISK_DIR/media}
MERGED=${MERGED:-/mnt/media}
MOUNTS_FILE=${MOUNTS_FILE:-/proc/mounts}

if ! grep -Fq " $MERGED fuse.mergerfs " "$MOUNTS_FILE" 2>/dev/null; then
  printf '[healthcheck] %s is not a fuse.mergerfs mount\n' "$MERGED" >&2
  exit 1
fi

probe="$LOCAL_BRANCH/.healthcheck.$$"
if ! touch "$probe" 2>/dev/null; then
  printf '[healthcheck] %s is not writable\n' "$LOCAL_BRANCH" >&2
  exit 1
fi
rm -f "$probe"

exit 0
