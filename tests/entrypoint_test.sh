#!/bin/sh
# shellcheck shell=sh
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 1
ENTRYPOINT="$REPO_ROOT/docker/storage/entrypoint.sh"
HEALTHCHECK="$REPO_ROOT/docker/storage/healthcheck.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/jf-entrypoint.XXXXXX") || {
  printf 'FAIL: could not create temp dir\n' >&2
  exit 1
}

STUB_BIN_DIR="$TMP/bin"
STUB_LOG="$TMP/stubs.log"
MOUNTS_FILE="$TMP/mounts"
BAD_MOUNTS="$TMP/bad.mounts"
GOOD_MOUNTS="$TMP/good.mounts"
STUB_TD_FAIL_ONCE_FILE="$TMP/teldrive-fail-once"
DISK_DIR="$TMP/disk"
LOCAL_BRANCH="$DISK_DIR/media"
CACHE_DIR="$DISK_DIR/.cache"
S4_MOUNT="$TMP/mnt/s4"
TELDRIVE_MOUNT="$TMP/mnt/teldrive"
MERGED="$TMP/mnt/media"
EP_PID=""
PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'pass: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_contains() {
  ac_file=$1
  ac_pattern=$2
  ac_msg=$3
  if grep -Fq -e "$ac_pattern" "$ac_file"; then
    pass "$ac_msg"
  else
    fail "$ac_msg"
  fi
}

assert_not_contains() {
  anc_file=$1
  anc_pattern=$2
  anc_msg=$3
  if grep -Fq -e "$anc_pattern" "$anc_file"; then
    fail "$anc_msg"
  else
    pass "$anc_msg"
  fi
}

wait_for_log() {
  wfl_file=$1
  wfl_pattern=$2
  wfl_tries=${3:-10}
  wfl_i=0
  while [ "$wfl_i" -lt "$wfl_tries" ]; do
    if grep -Fq -e "$wfl_pattern" "$wfl_file"; then
      return 0
    fi
    sleep 1
    wfl_i=$((wfl_i + 1))
  done
  return 1
}

last_line_no() {
  lln_pattern=$1
  lln_file=$2
  grep -nF -e "$lln_pattern" "$lln_file" | sed -n '$p' | sed 's/:.*//'
}

stop_entrypoint() {
  kill -TERM "$EP_PID" 2>/dev/null || :
  wait "$EP_PID"
}

reset_state() {
  : > "$STUB_LOG"
  : > "$MOUNTS_FILE"
  rm -f "$STUB_TD_FAIL_ONCE_FILE"
}

mkdir -p "$STUB_BIN_DIR"

cat > "$STUB_BIN_DIR/rclone" <<'STUB'
#!/bin/sh
printf 'rclone %s\n' "$*" >> "$STUB_LOG"
if [ -n "${RCLONE_CONFIG_S4_ACCESS_KEY_ID:-}" ]; then ak=set; else ak=unset; fi
if [ -n "${RCLONE_CONFIG_S4_SECRET_ACCESS_KEY:-}" ]; then sk=set; else sk=unset; fi
if [ -n "${RCLONE_CONFIG_S4_ENDPOINT:-}" ]; then ep=set; else ep=unset; fi
printf 's4env TYPE=%s PROVIDER=%s ACCESS_KEY_ID=%s SECRET_ACCESS_KEY=%s ENDPOINT=%s\n' \
  "${RCLONE_CONFIG_S4_TYPE:-unset}" "${RCLONE_CONFIG_S4_PROVIDER:-unset}" \
  "$ak" "$sk" "$ep" >> "$STUB_LOG"
if [ "${1:-}" = mount ]; then
  printf '/dev/fuse %s fuse.rclone rw,nosuid,nodev 0 0\n' "$3" >> "$MOUNTS_FILE"
fi
exec sleep 60
STUB

cat > "$STUB_BIN_DIR/rclone-teldrive" <<'STUB'
#!/bin/sh
printf 'rclone-teldrive %s\n' "$*" >> "$STUB_LOG"
if [ -n "${RCLONE_CONFIG_TELDRIVE_API_HOST:-}" ]; then ah=set; else ah=unset; fi
if [ -n "${RCLONE_CONFIG_TELDRIVE_API_KEY:-}" ]; then key=set; else key=unset; fi
printf 'tdenv TYPE=%s API_HOST=%s API_KEY=%s\n' \
  "${RCLONE_CONFIG_TELDRIVE_TYPE:-unset}" "$ah" "$key" >> "$STUB_LOG"
if [ -n "${STUB_TD_FAIL_ONCE_FILE:-}" ] && [ -f "$STUB_TD_FAIL_ONCE_FILE" ]; then
  rm -f "$STUB_TD_FAIL_ONCE_FILE"
  printf 'teldrive-attempt-failed\n' >> "$STUB_LOG"
  exit 1
fi
if [ "${1:-}" = mount ]; then
  printf '/dev/fuse %s fuse.rclone rw,nosuid,nodev 0 0\n' "$3" >> "$MOUNTS_FILE"
fi
exec sleep 60
STUB

cat > "$STUB_BIN_DIR/mergerfs" <<'STUB'
#!/bin/sh
printf 'mergerfs %s\n' "$*" >> "$STUB_LOG"
for a in "$@"; do last=$a; done
printf 'jellyfin-media %s fuse.mergerfs rw 0 0\n' "$last" >> "$MOUNTS_FILE"
exec sleep 60
STUB

cat > "$STUB_BIN_DIR/fusermount3" <<'STUB'
#!/bin/sh
printf 'fusermount3 %s\n' "$*" >> "$STUB_LOG"
mp=$2
grep -Fv " $mp " "$MOUNTS_FILE" > "$MOUNTS_FILE.tmp" || :
mv "$MOUNTS_FILE.tmp" "$MOUNTS_FILE"
exit 0
STUB

chmod 0755 "$STUB_BIN_DIR/rclone" "$STUB_BIN_DIR/rclone-teldrive" \
  "$STUB_BIN_DIR/mergerfs" "$STUB_BIN_DIR/fusermount3"

export RCLONE_BIN="$STUB_BIN_DIR/rclone"
export RCLONE_TELDRIVE_BIN="$STUB_BIN_DIR/rclone-teldrive"
export MERGERFS_BIN="$STUB_BIN_DIR/mergerfs"
export FUSERMOUNT_BIN="$STUB_BIN_DIR/fusermount3"
export MOUNTS_FILE STUB_LOG STUB_TD_FAIL_ONCE_FILE
export DISK_DIR LOCAL_BRANCH CACHE_DIR S4_MOUNT TELDRIVE_MOUNT MERGED
export SUPERVISOR_INTERVAL=1 TELDRIVE_RETRY_INTERVAL=1

DEGRADED_BRANCHES="$LOCAL_BRANCH=RW"
S4_ONLY_BRANCHES="$LOCAL_BRANCH=RW:$S4_MOUNT=NC"
FULL_BRANCHES="$LOCAL_BRANCH=RW:$S4_MOUNT=NC:$TELDRIVE_MOUNT=NC"

printf '== scenario 1: degraded mode (no S4 credentials, teldrive disabled) ==\n'
reset_state
S4_ACCESS_KEY='' S4_SECRET_KEY='' S4_ENDPOINT_URL='' S4_MEDIA_BUCKET='' \
  TELDRIVE_ENABLED=false TELEDRIVE_API_KEY='' \
  sh "$ENTRYPOINT" > "$TMP/ep1.out" 2>&1 &
EP_PID=$!
if wait_for_log "$STUB_LOG" "$DEGRADED_BRANCHES $MERGED"; then
  pass 'degraded run started mergerfs'
else
  fail 'degraded run started mergerfs'
fi
assert_contains "$STUB_LOG" 'mergerfs -f -o ' 'mergerfs -f is the first argument'
assert_contains "$STUB_LOG" 'category.create=ff' 'mergerfs options contain category.create=ff'
assert_contains "$STUB_LOG" 'minfreespace=2G' 'mergerfs options contain minfreespace=2G'
assert_contains "$STUB_LOG" "$DEGRADED_BRANCHES $MERGED" 'branches are exactly local=RW only'
assert_not_contains "$STUB_LOG" '=NC' 'no read-only branches in degraded mode'
assert_not_contains "$STUB_LOG" 'rclone mount ' 'no S4 rclone mount without credentials'
assert_not_contains "$STUB_LOG" 'rclone-teldrive ' 'no teldrive attempt when disabled and no key'
assert_contains "$TMP/ep1.out" 'degraded mode' 'degraded mode is logged'
if stop_entrypoint; then
  pass 'degraded run exits 0 on TERM'
else
  fail 'degraded run exits 0 on TERM'
fi
assert_contains "$STUB_LOG" "fusermount3 -uz $MERGED" 'TERM unmounts the merged view'

printf '== scenario 2: S4 + teldrive with one failed attempt and retry ==\n'
reset_state
: > "$STUB_TD_FAIL_ONCE_FILE"
S4_ACCESS_KEY=test-access-key S4_SECRET_KEY=test-secret-key \
  S4_ENDPOINT_URL=s3.example.test S4_MEDIA_BUCKET=test-bucket S4_PREFIX=media \
  TELDRIVE_ENABLED=true TELEDRIVE_API_KEY=test-api-key \
  TELEDRIVE_API_HOST=http://teldrive.test:8080 \
  sh "$ENTRYPOINT" > "$TMP/ep2.out" 2>&1 &
EP_PID=$!
if wait_for_log "$STUB_LOG" "$FULL_BRANCHES $MERGED"; then
  pass 'all three branches are merged after the teldrive retry'
else
  fail 'all three branches are merged after the teldrive retry'
fi
assert_contains "$STUB_LOG" 'mergerfs -f -o ' 'mergerfs -f is still the first argument'
assert_contains "$STUB_LOG" "$S4_ONLY_BRANCHES $MERGED" 'mergerfs starts with local + S4 only'
assert_contains "$STUB_LOG" "$FULL_BRANCHES $MERGED" 'mergerfs is rebuilt with the teldrive branch'
assert_contains "$STUB_LOG" 'fusermount3 -uz ' 'mergerfs rebuild unmounts the old merged view'
assert_contains "$STUB_LOG" "rclone mount s4:test-bucket/media $S4_MOUNT --read-only --allow-other --vfs-cache-mode full" 'S4 mount is read-only with full VFS cache'
assert_contains "$STUB_LOG" "--cache-dir $CACHE_DIR/s4 --vfs-cache-max-size 8G" 'S4 cache dir and 8G cap'
assert_contains "$STUB_LOG" '--dir-cache-time 72h --poll-interval 0' 'S4 dir cache and poll interval'
assert_contains "$STUB_LOG" '--vfs-read-chunk-size 32M --vfs-read-chunk-size-limit 256M' 'S4 read chunk sizes'
assert_contains "$STUB_LOG" '--rc --rc-addr 127.0.0.1:5572 --rc-no-auth' 'S4 rc address is 5572'
assert_contains "$STUB_LOG" 's4env TYPE=s3 PROVIDER=Mega ACCESS_KEY_ID=set SECRET_ACCESS_KEY=set ENDPOINT=set' 'S4 env-only config with Mega provider'
assert_contains "$STUB_LOG" "rclone-teldrive mount teldrive: $TELDRIVE_MOUNT --read-only --allow-other --vfs-cache-mode full" 'teldrive mount is read-only with full VFS cache'
assert_contains "$STUB_LOG" "--cache-dir $CACHE_DIR/teldrive --vfs-cache-max-size 4G" 'teldrive cache dir and 4G cap'
assert_contains "$STUB_LOG" '--rc --rc-addr 127.0.0.1:5573 --rc-no-auth' 'teldrive rc address is 5573'
assert_contains "$STUB_LOG" 'tdenv TYPE=teldrive API_HOST=set API_KEY=set' 'teldrive env-only config'
assert_contains "$STUB_LOG" 'teldrive-attempt-failed' 'first teldrive attempt fails'
TD_ATTEMPTS=$(grep -Fc -e 'rclone-teldrive mount teldrive: ' "$STUB_LOG")
if [ "$TD_ATTEMPTS" -ge 2 ]; then
  pass 'teldrive mount is retried by the supervisor'
else
  fail 'teldrive mount is retried by the supervisor'
fi
assert_contains "$TMP/ep2.out" 'degraded mode' 'degraded mode logged while teldrive is unavailable'

if stop_entrypoint; then
  pass 'full run exits 0 on TERM'
else
  fail 'full run exits 0 on TERM'
fi

l_merged=$(last_line_no "fusermount3 -uz $MERGED" "$STUB_LOG")
l_td=$(last_line_no "fusermount3 -uz $TELDRIVE_MOUNT" "$STUB_LOG")
l_s4=$(last_line_no "fusermount3 -uz $S4_MOUNT" "$STUB_LOG")
if [ -n "$l_merged" ] && [ -n "$l_td" ] && [ -n "$l_s4" ] &&
  [ "$l_merged" -lt "$l_td" ] && [ "$l_td" -lt "$l_s4" ]; then
  pass 'TERM unmount order is merged -> teldrive -> s4'
else
  fail 'TERM unmount order is merged -> teldrive -> s4'
fi

printf '== scenario 3: teldrive enabled but key missing ==\n'
reset_state
S4_ACCESS_KEY=test-access-key S4_SECRET_KEY=test-secret-key \
  S4_ENDPOINT_URL=s3.example.test S4_MEDIA_BUCKET=test-bucket \
  TELDRIVE_ENABLED=true TELEDRIVE_API_KEY='' \
  sh "$ENTRYPOINT" > "$TMP/ep3.out" 2>&1 &
EP_PID=$!
if wait_for_log "$STUB_LOG" "$S4_ONLY_BRANCHES $MERGED"; then
  pass 'S4-only branch set without a teldrive key'
else
  fail 'S4-only branch set without a teldrive key'
fi
assert_not_contains "$STUB_LOG" 'rclone-teldrive ' 'no teldrive attempt when key is missing'
assert_contains "$TMP/ep3.out" 'degraded mode' 'degraded mode logged for missing teldrive key'
if stop_entrypoint; then
  pass 'missing-key run exits 0 on TERM'
else
  fail 'missing-key run exits 0 on TERM'
fi

printf '== scenario 4: teldrive key set but branch disabled ==\n'
reset_state
S4_ACCESS_KEY=test-access-key S4_SECRET_KEY=test-secret-key \
  S4_ENDPOINT_URL=s3.example.test S4_MEDIA_BUCKET=test-bucket \
  TELDRIVE_ENABLED=false TELEDRIVE_API_KEY=test-api-key \
  sh "$ENTRYPOINT" > "$TMP/ep4.out" 2>&1 &
EP_PID=$!
if wait_for_log "$STUB_LOG" "$S4_ONLY_BRANCHES $MERGED"; then
  pass 'S4-only branch set when teldrive is disabled'
else
  fail 'S4-only branch set when teldrive is disabled'
fi
assert_not_contains "$STUB_LOG" 'rclone-teldrive ' 'no teldrive attempt when disabled'
assert_contains "$TMP/ep4.out" 'degraded mode' 'degraded mode logged for disabled teldrive branch'
if stop_entrypoint; then
  pass 'disabled-branch run exits 0 on TERM'
else
  fail 'disabled-branch run exits 0 on TERM'
fi

printf '== healthcheck ==\n'
printf '/dev/sda1 / ext4 rw 0 0\n' > "$BAD_MOUNTS"
if MOUNTS_FILE="$BAD_MOUNTS" MERGED="$MERGED" LOCAL_BRANCH="$LOCAL_BRANCH" \
  sh "$HEALTHCHECK" > /dev/null 2>&1; then
  fail 'healthcheck fails when merged mount is absent'
else
  pass 'healthcheck fails when merged mount is absent'
fi
printf 'jellyfin-media %s fuse.mergerfs rw 0 0\n' "$MERGED" > "$GOOD_MOUNTS"
if MOUNTS_FILE="$GOOD_MOUNTS" MERGED="$MERGED" LOCAL_BRANCH="$LOCAL_BRANCH" \
  sh "$HEALTHCHECK" > /dev/null 2>&1; then
  pass 'healthcheck succeeds with a mergerfs mount and writable local branch'
else
  fail 'healthcheck succeeds with a mergerfs mount and writable local branch'
fi

rm -rf "$TMP"
printf '== result: %s passed, %s failed ==\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
