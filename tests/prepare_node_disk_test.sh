#!/usr/bin/env bash
# Dry-run-only assertions for scripts/prepare-node-disk.sh.
# No root, no real devices, no mount/format calls. Works on git-bash/Windows.
set -euo pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$TEST_DIR/../scripts/prepare-node-disk.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# PATH-prefixed stubs: if --dry-run ever executes an external (Linux) tool,
# the stub logs the call and prints deterministic, harmless output.
BIN="$WORK/bin"
export STUB_LOG="$WORK/stub-calls.log"
FAKE_UUID=11111111-2222-3333-4444-555555555555
export PREPARE_DISK_DRY_RUN_UUID="$FAKE_UUID"
mkdir -p "$BIN"
for cmd in blkid lsblk mkfs.ext4 truncate losetup mount umount chown df file; do
  cat > "$BIN/$cmd" <<'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "${0##*/}" "$*" >> "$STUB_LOG"
case "${0##*/}" in
  blkid) printf '%s\n' '11111111-2222-3333-4444-555555555555' ;;
  lsblk) printf '%s\n' ext4 ;;
  df)    printf '%s\n' 'Filesystem Size Used Avail Use% Mounted on' ;;
esac
exit 0
STUB
  chmod +x "$BIN/$cmd"
done
export PATH="$BIN:$PATH"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1" >&2; }
assert() {
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}
contains() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
not_contains() { case "$1" in *"$2"*) return 1 ;; *) return 0 ;; esac; }

OUTPUT=""
STATUS=0
run_script() {
  if OUTPUT=$("$@" 2>&1); then STATUS=0; else STATUS=$?; fi
}
expect_ok() {
  local desc=$1
  shift
  run_script "$@"
  if [ "$STATUS" -eq 0 ]; then
    pass "$desc"
  else
    fail "$desc (exit $STATUS: $OUTPUT)"
  fi
}
expect_fail() {
  local desc=$1
  shift
  run_script "$@"
  if [ "$STATUS" -ne 0 ]; then
    pass "$desc"
  else
    fail "$desc (expected nonzero exit)"
  fi
}

# Missing / invalid flags must be rejected without touching disks.
expect_fail "no device or loop-file errors" \
  env bash "$SCRIPT" --dry-run
expect_fail "--loop-file without --size errors" \
  env bash "$SCRIPT" --loop-file "$WORK/disk.img" --format --dry-run
expect_fail "--size without --loop-file errors" \
  env bash "$SCRIPT" --size 30G --format --dry-run
expect_fail "invalid --size errors" \
  env bash "$SCRIPT" --loop-file "$WORK/disk.img" --size not-a-size --format --dry-run
expect_fail "--size with --device errors" \
  env bash "$SCRIPT" --device /dev/sdb --size 30G --format --dry-run
expect_fail "fresh loop-file without --format errors" \
  env bash "$SCRIPT" --loop-file "$WORK/disk.img" --size 30G --dry-run
expect_fail "unknown flag errors" \
  env bash "$SCRIPT" --device /dev/sdb --format --bogus --dry-run
expect_fail "--device and --loop-file are rejected" \
  env bash "$SCRIPT" --device /dev/sdb --loop-file "$WORK/disk.img" \
      --size 30G --format --dry-run

# Real device: default mount point and UUID-based idempotent fstab entry.
expect_ok "default mount point dry-run succeeds" \
  env bash "$SCRIPT" --device /dev/sdb --format --dry-run
assert "default --mount-point appears as /mnt/jellyfin-disk" \
  contains "$OUTPUT" /mnt/jellyfin-disk
assert "fstab command uses UUID=" contains "$OUTPUT" "UUID=$FAKE_UUID"
assert "fstab command uses defaults,nofail,noatime" \
  contains "$OUTPUT" defaults,nofail,noatime
assert "fstab command appends to /etc/fstab" contains "$OUTPUT" /etc/fstab

# Loop file: truncate/losetup/mkfs.ext4, and explicitly no fstab work.
expect_ok "loop-file dry-run succeeds" \
  env bash "$SCRIPT" --loop-file "$WORK/disk.img" --size 30G --format \
      --mount-point "$WORK/mount" --dry-run
assert "loop-file dry-run prints truncate" contains "$OUTPUT" truncate
assert "loop-file dry-run prints losetup" contains "$OUTPUT" losetup
assert "loop-file dry-run prints mkfs.ext4" contains "$OUTPUT" mkfs.ext4
assert "loop-file dry-run prints NO /etc/fstab line" not_contains "$OUTPUT" /etc/fstab
assert "dry-run does not create the loop file" test ! -e "$WORK/disk.img"
assert "dry-run does not create the mount dir" test ! -e "$WORK/mount"
assert "dry-run calls no stubbed external command" test ! -e "$STUB_LOG"

# Modelled "device already has a filesystem" path requires --force.
expect_fail "existing filesystem without --force rejected" \
  env PREPARE_DISK_ASSUME_EXISTING_FS=1 bash "$SCRIPT" \
      --device /dev/sdb --format --dry-run
expect_ok "existing filesystem with --force dry-run" \
  env PREPARE_DISK_ASSUME_EXISTING_FS=1 bash "$SCRIPT" \
      --device /dev/sdb --format --force --dry-run
MKFS_LINE=$(awk '/mkfs.ext4/ { print; exit }' <<< "$OUTPUT")
assert "--force appears in printed mkfs command" contains "$MKFS_LINE" --force

# Existing loop file may only be overwritten with --force.
printf x > "$WORK/existing.img"
expect_fail "existing loop file without --force rejected" \
  env bash "$SCRIPT" --loop-file "$WORK/existing.img" --size 30G --format --dry-run
expect_ok "existing loop file with --force dry-run" \
  env bash "$SCRIPT" --loop-file "$WORK/existing.img" --size 30G --format --force --dry-run
assert "loop overwrite prints --force" contains "$OUTPUT" --force
assert "existing loop file still intact" test -s "$WORK/existing.img"

expect_ok "--help works" env bash "$SCRIPT" --help
assert "--help documents --force" contains "$OUTPUT" --force
assert "--help documents --dry-run" contains "$OUTPUT" --dry-run

printf '\nSummary: %s PASS, %s FAIL\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
printf 'PASS prepare_node_disk_test.sh\n'
