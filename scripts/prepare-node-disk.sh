#!/usr/bin/env bash
# Prepare the 30 GB local drive (or a CI loop-file stand-in) used by the
# chart's `local` PersistentVolume. Fully unattended: everything is decided
# by flags, and destructive operations require --force when data could be lost.
set -euo pipefail

MOUNT_POINT=/mnt/jellyfin-disk
LABEL=JELLYFIN_MEDIA
FSTAB=/etc/fstab
DEVICE=""
LOOP_FILE=""
SIZE=""
FORMAT=false
FORCE=false
DRY_RUN=false
OVERWRITE=false
HAS_FILESYSTEM=""
# --dry-run never executes blkid/lsblk/file (git-bash/Windows compatibility).
# Tests model "device already has a filesystem" with these two env vars.
ASSUME_EXISTING_FS="${PREPARE_DISK_ASSUME_EXISTING_FS:-false}"
DRY_UUID="${PREPARE_DISK_DRY_RUN_UUID:-<uuid>}"
MOUNTED=false
LOOP_DEV=""
SUCCESS=false

usage() {
  cat <<'EOF'
Usage: prepare-node-disk.sh [flags]   (run as root, e.g. via sudo)

  --device /dev/sdX        Real block device (mutually exclusive with --loop-file)
  --loop-file PATH         CI stand-in: sparse image attached with losetup
  --size 30G               Size for --loop-file (required with it)
  --mount-point PATH       Mount point (default: /mnt/jellyfin-disk)
  --label LABEL            ext4 volume label (default: JELLYFIN_MEDIA)
  --format                 Create an ext4 filesystem (required on a fresh device/file)
  --force                  Allow destructive actions: reformat a device that
                           already has a filesystem, or overwrite an existing loop file
  --dry-run                Print the exact commands; no root and no changes
  --help                   Show this help

Real devices get an idempotent /etc/fstab entry by UUID= with
defaults,nofail,noatime. Loop files do not. On failure the script unmounts
only what it mounted and detaches the loop device it attached.
EOF
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
dry() { printf 'DRY-RUN: %s\n' "$*"; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

detect_fstype() {
  local dev=$1
  local fstype=""
  if command -v blkid >/dev/null 2>&1; then
    fstype=$(blkid -s TYPE -o value "$dev" 2>/dev/null || true)
  fi
  if [ -z "$fstype" ] && command -v lsblk >/dev/null 2>&1; then
    fstype=$(lsblk -n -o FSTYPE "$dev" 2>/dev/null | awk 'NF { print $1; exit }' || true)
  fi
  if [ -z "$fstype" ] && command -v file >/dev/null 2>&1 &&
     file -s "$dev" 2>/dev/null | grep -Eqi 'filesystem|ext[234]|xfs|btrfs'; then
    fstype=unknown
  fi
  printf '%s' "$fstype"
}

cleanup_on_exit() {
  local rc=$?
  trap - EXIT
  [ "$SUCCESS" = true ] && return "$rc"
  [ "$DRY_RUN" = true ] && return "$rc"
  [ "$MOUNTED" = true ] || [ -n "$LOOP_DEV" ] || return "$rc"
  printf 'ERROR: disk preparation failed (exit %s), cleaning up\n' "$rc" >&2
  if [ "$MOUNTED" = true ]; then
    umount "$MOUNT_POINT" 2>/dev/null || true
    MOUNTED=false
  fi
  if [ -n "$LOOP_DEV" ]; then
    losetup -d "$LOOP_DEV" 2>/dev/null || true
    printf 'Detached loop device %s\n' "$LOOP_DEV" >&2
    LOOP_DEV=""
  fi
  return "$rc"
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --device)      [ $# -ge 2 ] || die "--device requires a value"; DEVICE=$2; shift 2 ;;
      --loop-file)   [ $# -ge 2 ] || die "--loop-file requires a value"; LOOP_FILE=$2; shift 2 ;;
      --size)        [ $# -ge 2 ] || die "--size requires a value"; SIZE=$2; shift 2 ;;
      --mount-point) [ $# -ge 2 ] || die "--mount-point requires a value"; MOUNT_POINT=$2; shift 2 ;;
      --label)       [ $# -ge 2 ] || die "--label requires a value"; LABEL=$2; shift 2 ;;
      --format)      FORMAT=true; shift ;;
      --force)       FORCE=true; shift ;;
      --dry-run)     DRY_RUN=true; shift ;;
      --help|-h)     usage; exit 0 ;;
      *) die "unknown or invalid argument: $1 (see --help)" ;;
    esac
  done
}

validate() {
  [ -n "$DEVICE" ] || [ -n "$LOOP_FILE" ] ||
    die "one of --device or --loop-file is required"
  [ -z "$DEVICE" ] || [ -z "$LOOP_FILE" ] ||
    die "--device and --loop-file are mutually exclusive"
  [ -z "$SIZE" ] || [ -z "$DEVICE" ] ||
    die "--size is only valid with --loop-file"
  [ -n "$MOUNT_POINT" ] || die "--mount-point must not be empty"
  [ -n "$LABEL" ] || die "--label must not be empty"

  if [ -n "$LOOP_FILE" ]; then
    [ -n "$SIZE" ] || die "--size is required with --loop-file (for example 30G)"
    [[ "$SIZE" =~ ^[0-9]+[KMGT]?$ ]] ||
      die "--size must look like 30G (digits plus optional K/M/G/T suffix)"
    if [ -s "$LOOP_FILE" ]; then
      [ "$FORCE" = true ] ||
        die "loop file '$LOOP_FILE' already has content; pass --force to overwrite (destructive)"
      [ "$FORMAT" = true ] || die "--format is required when overwriting an existing loop file"
      OVERWRITE=true
    else
      [ "$FORMAT" = true ] ||
        die "'$LOOP_FILE' has no filesystem; pass --format to create ext4"
    fi
  else
    [[ "$DEVICE" == /dev/* ]] || die "--device must be a /dev/... path"
    if [ "$DRY_RUN" = true ]; then
      case "$ASSUME_EXISTING_FS" in
        1|true|TRUE|yes|YES) HAS_FILESYSTEM=ext4 ;;
      esac
    else
      HAS_FILESYSTEM=$(detect_fstype "$DEVICE")
    fi
    if [ -n "$HAS_FILESYSTEM" ]; then
      if [ "$FORMAT" = true ] && [ "$FORCE" != true ]; then
        die "$DEVICE already has a filesystem ($HAS_FILESYSTEM); pass --force to reformat or omit --format to mount as-is"
      fi
    else
      [ "$FORMAT" = true ] || die "$DEVICE has no filesystem; --format is required to create ext4"
    fi
  fi
}

check_tools_and_root() {
  need_cmd id
  [ "$(id -u)" -eq 0 ] || die "must run as root (use sudo); --dry-run does not require root"
  local cmd
  for cmd in mount mkdir chown df grep awk umount; do need_cmd "$cmd"; done
  [ "$FORMAT" != true ] || need_cmd mkfs.ext4
  if [ -n "$LOOP_FILE" ]; then need_cmd truncate; need_cmd losetup; fi
  if [ -n "$DEVICE" ]; then need_cmd blkid; fi
}

dry_run_plan() {
  local dev entry
  if [ -n "$DEVICE" ]; then dev=$DEVICE; else dev='<loop-dev>'; fi

  dry "mkdir -p $MOUNT_POINT"
  if [ -n "$LOOP_FILE" ]; then
    if [ "$OVERWRITE" = true ]; then
      dry "truncate -s $SIZE $LOOP_FILE  # --force: overwrite existing loop file"
    else
      dry "truncate -s $SIZE $LOOP_FILE"
    fi
    dry "losetup --find --show $LOOP_FILE"
  fi
  if [ "$FORMAT" = true ]; then
    if [ -n "$HAS_FILESYSTEM" ] && [ "$FORCE" = true ]; then
      dry "mkfs.ext4 -F -L $LABEL $dev  # --force: overwrite existing filesystem"
    else
      dry "mkfs.ext4 -F -L $LABEL $dev"
    fi
  fi
  dry "mount -o defaults,nofail,noatime $dev $MOUNT_POINT"
  if [ -n "$DEVICE" ]; then
    dry "uuid=\$(blkid -s UUID -o value $DEVICE)"
    entry="UUID=$DRY_UUID $MOUNT_POINT ext4 defaults,nofail,noatime 0 2"
    dry "grep -Eq '^UUID=${DRY_UUID}[[:space:]]' $FSTAB || printf '%s\\n' '$entry' >> $FSTAB"
  fi
  dry "mkdir -p $MOUNT_POINT/media/Movies $MOUNT_POINT/media/Shows $MOUNT_POINT/media/Music $MOUNT_POINT/.cache"
  dry "chown 0:0 $MOUNT_POINT/media $MOUNT_POINT/media/Movies $MOUNT_POINT/media/Shows $MOUNT_POINT/media/Music $MOUNT_POINT/.cache"
  dry "df -h $MOUNT_POINT"
  if [ -n "$LOOP_FILE" ]; then
    dry "NOTE: after CI run 'umount $MOUNT_POINT' and 'losetup -d <loop-dev>' (E2E always() does this)"
  fi
  printf 'DRY-RUN: no commands were executed; no root privileges or Linux tools required\n'
}

real_run() {
  local dev entry uuid
  trap cleanup_on_exit EXIT
  mkdir -p "$MOUNT_POINT"
  if [ -n "$LOOP_FILE" ]; then
    truncate -s "$SIZE" "$LOOP_FILE"
    LOOP_DEV=$(losetup --find --show "$LOOP_FILE")
    [ -n "$LOOP_DEV" ] || die "losetup returned no loop device"
    dev=$LOOP_DEV
  else
    dev=$DEVICE
  fi
  if [ "$FORMAT" = true ]; then
    mkfs.ext4 -F -L "$LABEL" "$dev"
  fi
  mount -o defaults,nofail,noatime "$dev" "$MOUNT_POINT"
  MOUNTED=true
  if [ -n "$DEVICE" ]; then
    uuid=$(blkid -s UUID -o value "$DEVICE")
    [ -n "$uuid" ] || die "could not read UUID from $DEVICE"
    entry="UUID=$uuid $MOUNT_POINT ext4 defaults,nofail,noatime 0 2"
    if grep -Eq "^UUID=${uuid}[[:space:]]" "$FSTAB"; then
      printf 'fstab entry for UUID=%s already present\n' "$uuid" >&2
    else
      printf '%s\n' "$entry" >> "$FSTAB"
    fi
  fi
  mkdir -p "$MOUNT_POINT/media/Movies" "$MOUNT_POINT/media/Shows" \
           "$MOUNT_POINT/media/Music" "$MOUNT_POINT/.cache"
  chown 0:0 "$MOUNT_POINT/media" "$MOUNT_POINT/media/Movies" \
        "$MOUNT_POINT/media/Shows" "$MOUNT_POINT/media/Music" "$MOUNT_POINT/.cache"
  df -h "$MOUNT_POINT"
  printf 'Prepared %s on %s\n' "$MOUNT_POINT" "$dev"
  if [ -n "$LOOP_DEV" ]; then
    printf 'NOTE: loop device %s is still attached. After CI: sudo umount %s && sudo losetup -d %s (E2E always() does this)\n' \
      "$LOOP_DEV" "$MOUNT_POINT" "$LOOP_DEV"
  fi
  SUCCESS=true
}

main() {
  parse_args "$@"
  validate
  if [ "$DRY_RUN" = true ]; then
    dry_run_plan
    return 0
  fi
  check_tools_and_root
  real_run
}
main "$@"
