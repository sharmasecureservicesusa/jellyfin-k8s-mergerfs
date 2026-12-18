#!/bin/sh
# shellcheck shell=sh
set -eu

DISK_DIR=${DISK_DIR:-/mnt/disk}
LOCAL_BRANCH=${LOCAL_BRANCH:-$DISK_DIR/media}
CACHE_DIR=${CACHE_DIR:-$DISK_DIR/.cache}
S4_MOUNT=${S4_MOUNT:-/mnt/s4}
TELDRIVE_MOUNT=${TELDRIVE_MOUNT:-/mnt/teldrive}
MERGED=${MERGED:-/mnt/media}
S4_VFS_CACHE_MAX_SIZE=${S4_VFS_CACHE_MAX_SIZE:-8G}
TELDRIVE_VFS_CACHE_MAX_SIZE=${TELDRIVE_VFS_CACHE_MAX_SIZE:-4G}
MERGERFS_MINFREESPACE=${MERGERFS_MINFREESPACE:-2G}
TELDRIVE_ENABLED=${TELDRIVE_ENABLED:-false}
TELDRIVE_RETRY_INTERVAL=${TELDRIVE_RETRY_INTERVAL:-60}
SUPERVISOR_INTERVAL=${SUPERVISOR_INTERVAL:-10}

RCLONE_BIN=${RCLONE_BIN:-/usr/local/bin/rclone}
RCLONE_TELDRIVE_BIN=${RCLONE_TELDRIVE_BIN:-/usr/local/bin/rclone-teldrive}
MERGERFS_BIN=${MERGERFS_BIN:-/usr/local/bin/mergerfs}
FUSERMOUNT_BIN=${FUSERMOUNT_BIN:-/usr/bin/fusermount3}
MOUNTS_FILE=${MOUNTS_FILE:-/proc/mounts}

S4_ACCESS_KEY=${S4_ACCESS_KEY:-}
S4_SECRET_KEY=${S4_SECRET_KEY:-}
S4_ENDPOINT_URL=${S4_ENDPOINT_URL:-}
S4_MEDIA_BUCKET=${S4_MEDIA_BUCKET:-}
S4_PREFIX=${S4_PREFIX:-}
TELEDRIVE_API_KEY=${TELEDRIVE_API_KEY:-}
TELEDRIVE_API_HOST=${TELEDRIVE_API_HOST:-}

S4_REMOTE="s4:${S4_MEDIA_BUCKET}/${S4_PREFIX}"

S4_PID=""
TD_PID=""
MFS_PID=""
TIMER_PID=""
S4_UP=false
TD_UP=false
CURRENT_BRANCHES=""

log() {
  printf '[storage] %s\n' "$*" >&2
}

pid_alive() {
  [ -n "$1" ] && kill -0 "$1" 2>/dev/null
}

mount_is_up() {
  grep -Fq " $1 $2 " "$MOUNTS_FILE" 2>/dev/null
}

kill_child() {
  kc_pid=$1
  if [ -n "$kc_pid" ]; then
    kill "$kc_pid" 2>/dev/null || :
    wait "$kc_pid" 2>/dev/null || :
  fi
}

wait_for_mount() {
  wf_pid=$1
  wf_mp=$2
  wf_fs=$3
  wf_timeout=${4:-60}
  wf_i=0
  while [ "$wf_i" -lt "$wf_timeout" ]; do
    if mount_is_up "$wf_mp" "$wf_fs" && pid_alive "$wf_pid"; then
      return 0
    fi
    if ! pid_alive "$wf_pid"; then
      return 1
    fi
    sleep 1
    wf_i=$((wf_i + 1))
  done
  return 1
}

s4_credentials_available() {
  [ -n "$S4_ACCESS_KEY" ] && [ -n "$S4_SECRET_KEY" ] &&
    [ -n "$S4_ENDPOINT_URL" ] && [ -n "$S4_MEDIA_BUCKET" ]
}

s4_healthy() {
  pid_alive "$S4_PID" && mount_is_up "$S4_MOUNT" fuse.rclone
}

td_healthy() {
  pid_alive "$TD_PID" && mount_is_up "$TELDRIVE_MOUNT" fuse.rclone
}

current_branches() {
  cb="$LOCAL_BRANCH=RW"
  if [ "$S4_UP" = true ]; then
    cb="$cb:$S4_MOUNT=NC"
  fi
  if [ "$TD_UP" = true ]; then
    cb="$cb:$TELDRIVE_MOUNT=NC"
  fi
  printf '%s' "$cb"
}

start_mergerfs() {
  branches=$(current_branches)
  CURRENT_BRANCHES=$branches
  # -f must be the first argument: mergerfs daemonizes without it and the
  # supervisor would keep remounting a healthy mount (sibling repo lesson 1).
  "$MERGERFS_BIN" -f -o "allow_other,cache.files=partial,dropcacheonclose=true,category.create=ff,moveonenospc=true,minfreespace=${MERGERFS_MINFREESPACE},fsname=jellyfin-media" \
    "$branches" "$MERGED" &
  MFS_PID=$!
  log "mergerfs started (pid $MFS_PID), branches: $branches"
}

stop_mergerfs() {
  if [ -n "$MFS_PID" ]; then
    kill_child "$MFS_PID"
    MFS_PID=""
  fi
  "$FUSERMOUNT_BIN" -uz "$MERGED" || :
}

start_s4() {
  if ! s4_credentials_available; then
    log 'ERROR: S4 credentials missing; degraded mode (local only)'
    return 1
  fi
  "$RCLONE_BIN" mount "$S4_REMOTE" "$S4_MOUNT" \
    --read-only --allow-other --vfs-cache-mode full \
    --cache-dir "$CACHE_DIR/s4" --vfs-cache-max-size "$S4_VFS_CACHE_MAX_SIZE" \
    --dir-cache-time 72h --poll-interval 0 \
    --vfs-read-chunk-size 32M --vfs-read-chunk-size-limit 256M \
    --rc --rc-addr 127.0.0.1:5572 --rc-no-auth &
  S4_PID=$!
  if wait_for_mount "$S4_PID" "$S4_MOUNT" fuse.rclone 60; then
    S4_UP=true
    log "S4 mount up (pid $S4_PID)"
    return 0
  fi
  log 'ERROR: S4 mount failed; degraded mode (local only)'
  kill_child "$S4_PID"
  S4_PID=""
  S4_UP=false
  return 1
}

start_teldrive() {
  if [ "$TELDRIVE_ENABLED" != true ]; then
    log 'teldrive branch disabled; degraded mode (no teldrive branch)'
    return 1
  fi
  if [ -z "$TELEDRIVE_API_KEY" ]; then
    log 'teldrive enabled but TELEDRIVE_API_KEY is missing; degraded mode (no teldrive branch)'
    return 1
  fi
  export RCLONE_CONFIG_TELDRIVE_TYPE=teldrive
  export RCLONE_CONFIG_TELDRIVE_API_HOST="$TELEDRIVE_API_HOST"
  export RCLONE_CONFIG_TELDRIVE_API_KEY="$TELEDRIVE_API_KEY"
  "$RCLONE_TELDRIVE_BIN" mount teldrive: "$TELDRIVE_MOUNT" \
    --read-only --allow-other --vfs-cache-mode full \
    --cache-dir "$CACHE_DIR/teldrive" --vfs-cache-max-size "$TELDRIVE_VFS_CACHE_MAX_SIZE" \
    --dir-cache-time 72h --poll-interval 0 \
    --vfs-read-chunk-size 32M --vfs-read-chunk-size-limit 256M \
    --rc --rc-addr 127.0.0.1:5573 --rc-no-auth &
  TD_PID=$!
  if wait_for_mount "$TD_PID" "$TELDRIVE_MOUNT" fuse.rclone 60; then
    TD_UP=true
    log "teldrive mount up (pid $TD_PID)"
    return 0
  fi
  log 'ERROR: teldrive mount failed; degraded mode, will retry'
  kill_child "$TD_PID"
  TD_PID=""
  TD_UP=false
  return 1
}

shutdown() {
  trap '' TERM INT
  log 'signal received; unmounting'
  "$FUSERMOUNT_BIN" -uz "$MERGED" || :
  if [ "$TD_UP" = true ]; then
    "$FUSERMOUNT_BIN" -uz "$TELDRIVE_MOUNT" || :
  fi
  if [ "$S4_UP" = true ]; then
    "$FUSERMOUNT_BIN" -uz "$S4_MOUNT" || :
  fi
  kill_child "$TIMER_PID"
  kill_child "$MFS_PID"
  kill_child "$TD_PID"
  kill_child "$S4_PID"
  log 'shutdown complete'
  exit 0
}

mkdir -p "$LOCAL_BRANCH/Movies" "$LOCAL_BRANCH/Shows" "$LOCAL_BRANCH/Music" \
  "$CACHE_DIR/s4" "$CACHE_DIR/teldrive" "$S4_MOUNT" "$TELDRIVE_MOUNT" "$MERGED"

# Env-only S4 configuration; no rclone.conf is ever written.
export RCLONE_CONFIG_S4_TYPE=s3
export RCLONE_CONFIG_S4_PROVIDER=Mega
export RCLONE_CONFIG_S4_ACCESS_KEY_ID="$S4_ACCESS_KEY"
export RCLONE_CONFIG_S4_SECRET_ACCESS_KEY="$S4_SECRET_KEY"
export RCLONE_CONFIG_S4_ENDPOINT="$S4_ENDPOINT_URL"

trap 'shutdown' TERM INT

start_s4 || :
start_teldrive || :
start_mergerfs

elapsed=0
TELDRIVE_NEXT_ATTEMPT=$TELDRIVE_RETRY_INTERVAL
while :; do
  # A backgrounded sleep plus `wait` keeps TERM/INT handling prompt on POSIX sh.
  sleep "$SUPERVISOR_INTERVAL" &
  TIMER_PID=$!
  wait "$TIMER_PID" || :
  TIMER_PID=""
  elapsed=$((elapsed + SUPERVISOR_INTERVAL))

  if [ "$S4_UP" = true ] && ! s4_healthy; then
    log 'ERROR: S4 mount died; degraded mode until it is restored'
    S4_UP=false
    kill_child "$S4_PID"
    S4_PID=""
  fi
  if [ "$S4_UP" != true ] && s4_credentials_available; then
    log 'restarting S4 mount'
    start_s4 || :
  fi

  if [ "$TD_UP" = true ] && ! td_healthy; then
    log 'ERROR: teldrive mount died; degraded mode until it is restored'
    TD_UP=false
    kill_child "$TD_PID"
    TD_PID=""
  fi
  if [ "$TELDRIVE_ENABLED" = true ] && [ -n "$TELEDRIVE_API_KEY" ] &&
    [ "$TD_UP" != true ] && [ "$elapsed" -ge "$TELDRIVE_NEXT_ATTEMPT" ]; then
    TELDRIVE_NEXT_ATTEMPT=$((elapsed + TELDRIVE_RETRY_INTERVAL))
    log 'teldrive branch unavailable; degraded mode, retrying mount'
    start_teldrive || :
  fi

  branches=$(current_branches)
  if [ "$branches" != "$CURRENT_BRANCHES" ] || ! pid_alive "$MFS_PID" ||
    ! mount_is_up "$MERGED" fuse.mergerfs; then
    log "rebuilding mergerfs, branches: $branches"
    stop_mergerfs
    start_mergerfs
  fi
done
