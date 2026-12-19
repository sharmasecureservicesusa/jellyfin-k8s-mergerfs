# Jellyfin on Kubernetes with mergerfs

`charts/jellyfin-media` installs Jellyfin 12.4 on Kubernetes and unifies three media sources into a
single library at `/media` using mergerfs. Chart `appVersion` is `12.4`; the storage sidecar image is
published at `ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/storage`.

## What the chart does

| Branch | Source | Mounted with | Writable |
|---|---|---|---|
| `local` | 30 GB physical ext4 drive on the node | Kubernetes `local` PersistentVolume, mounted at `/mnt/disk` in the sidecar | Yes (`=RW`). All new files go here |
| `s4` | MEGA S4 object storage (S3-compatible) bucket | `rclone mount` (stock rclone 1.76.1, `s3` backend, `provider = Mega`) at `/mnt/s4` | No (`=NC`) |
| `teldrive` | A Teldrive server (Telegram-backed drive) | `rclone mount` (tgdrive/rclone fork 1.76.1, `teldrive` backend) at `/mnt/teldrive` | No (`=NC`) |

The sidecar builds the branch list from the mounts that are actually up:
`/mnt/disk/media=RW[:/mnt/s4=NC][:/mnt/teldrive=NC]` and runs mergerfs on `/mnt/media` with
`category.create=ff`, `moveonenospc=true` and `minfreespace`, so writes land on the local drive only.
Jellyfin sees one merged library at `/media` and never mounts the raw disk. If a remote is unavailable,
the sidecar continues in degraded mode with local only (or local + S4) instead of crash-looping.

## Architecture

```mermaid
graph TD
    DISK["30 GB ext4 drive on node"] --> PV["local PV + PVC with nodeAffinity"]
    S4["MEGA S4 bucket"] --> RCLONE["rclone mount /mnt/s4 =NC"]
    TD["Teldrive server Deployment + Postgres"] --> TRCLONE["rclone-teldrive mount /mnt/teldrive =NC"]
    PV --> SIDECAR["storage native sidecar (privileged, /dev/fuse)"]
    RCLONE --> SIDECAR
    TRCLONE --> SIDECAR
    SIDECAR --> MERGED["mergerfs /mnt/media (Bidirectional emptyDir)"]
    MERGED --> JF["Jellyfin 12.4 /media (HostToContainer)"]
    JF --> SVC["Service 8096 (ClusterIP by default)"]
```

| Component | Details | Source |
|---|---|---|
| `storage` native sidecar | `initContainers` entry with `restartPolicy: Always`, `securityContext.privileged: true`, `startupProbe` running `healthcheck.sh` (`failureThreshold: 30`, `periodSeconds: 5`). Mounts `disk` → `/mnt/disk` and shared `media` emptyDir → `/mnt/media` with `mountPropagation: Bidirectional`. `/dev/fuse` comes from privileged mode. Resources: 100m/256Mi requests, 1Gi memory limit | `charts/jellyfin-media/templates/deployment.yaml`, `docker/storage/entrypoint.sh`, `docker/storage/healthcheck.sh` |
| `jellyfin` container | `jellyfin/jellyfin:12.4`, port 8096, `config` PVC → `/config`, `cache` emptyDir → `/cache`, `transcode` emptyDir (`sizeLimit: 10Gi`), `media` → `/media` with `mountPropagation: HostToContainer`. Startup (`failureThreshold: 60`), liveness, readiness probes on `GET /health` (body `Healthy`). Never privileged | `charts/jellyfin-media/templates/deployment.yaml` |
| Local disk PV/PVC | A **`local`** PersistentVolume (not `hostPath`) with `nodeAffinity` on `kubernetes.io/hostname`; PVC binds with `volumeName` and matching `storageClassName`. Only the sidecar mounts it | `templates/pv-local-disk.yaml`, `templates/pvc-local-disk.yaml`, `templates/pvc-config.yaml` |
| Teldrive server + database | Separate Deployment (`ghcr.io/tgdrive/teldrive:2.0.19`, `args: ["serve"]`) plus `postgres:16-alpine` StatefulSet (1 replica, 5Gi PVC, `pg_isready` probes) and headless Service | `templates/teldrive-deployment.yaml`, `templates/teldrive-postgres.yaml`, `templates/teldrive-service.yaml`, `templates/teldrive-secret.yaml` |
| Service / test | `ClusterIP` Service on 8096, optional Ingress disabled by default, `helm test` hook curls `/health` for `Healthy` | `templates/service.yaml`, `templates/tests/test-health.yaml` |

Root templates: `templates/_helpers.tpl`, `templates/NOTES.txt`, `templates/secret-storage.yaml`.
Deployment is `replicas: 1` with `strategy: Recreate` (the local volume is RWO) and
`terminationGracePeriodSeconds: 60` so the sidecar can unmount cleanly.

**Kubernetes 1.29 or newer is required** because the `storage` container is a native sidecar
(`initContainers` with `restartPolicy: Always`). CI proves it on k3s `v1.35.11+k3s1`. The shared
`emptyDir` + `Bidirectional` → `HostToContainer` propagation pattern works on k3s and DOKS.

### Pinned components

| Component | Version / source |
|---|---|
| Jellyfin | `jellyfin/jellyfin:12.4` |
| rclone (S4) | `rclone/rclone:1.76.1` → `/usr/local/bin/rclone` |
| rclone fork (Teldrive) | tgdrive/rclone `v1.76.1` zip → `/usr/local/bin/rclone-teldrive` |
| mergerfs | static `2.42.0` |
| Teldrive server | `ghcr.io/tgdrive/teldrive:2.0.19` |
| Postgres | `postgres:16-alpine` |
| Storage image base | `alpine:3.21` + `fuse3 ca-certificates tzdata wget` |
| Helm / k3s (CI) | `v3.22.2` / `v1.35.11+k3s1` |

## 1. Prepare the node's 30 GB disk

`scripts/prepare-node-disk.sh` runs as root on the node and is **fully unattended** (no prompts, no
`read`, no confirmations):

```sh
sudo scripts/prepare-node-disk.sh --device /dev/sdX --format --mount-point /mnt/jellyfin-disk
```

| Flag | Meaning |
|---|---|
| `--device /dev/sdX` | Physical device to format/mount. Use this **or** `--loop-file` |
| `--loop-file PATH --size 30G` | Loop file standing in for the drive (used by E2E with `/mnt/jellyfin-disk.img --size 30G`); no `fstab` entry is added for loop files |
| `--mount-point PATH` | Mount point, default `/mnt/jellyfin-disk` |
| `--label NAME` | Filesystem label, default `JELLYFIN_MEDIA` |
| `--format` | Format to ext4 |
| `--force` | Required to format a device that already has a filesystem. Never formats an existing filesystem without it |
| `--dry-run` | Print the planned actions without changing anything (used by `tests/prepare_node_disk_test.sh`) |

The script adds an `/etc/fstab` entry by `UUID=` with `defaults,nofail,noatime` (skipped for loop
files), creates `media/{Movies,Shows,Music}` and `.cache/`, runs `chown 0:0`, and prints `df -h` for
the mount point at the end. Match the mount point with `localDisk.path` and the size with
`localDisk.size`.

Relevant `localDisk` values: `enabled: true`, `path: /mnt/jellyfin-disk`, `size: 30Gi`,
`nodeHostname` (required, schema-enforced), `storageClassName: jellyfin-local-disk`,
`reclaimPolicy: Retain`, `existingClaim: ""` (skip PV/PVC creation and use an existing claim).

## 2. Provide credentials

Use `storage.existingSecret` with a Secret named `jellyfin-storage` containing:

| Key | Value |
|---|---|
| `S4_ACCESS_KEY` | S4 access key |
| `S4_SECRET_KEY` | S4 secret key |
| `S4_ENDPOINT_URL` | Endpoint **host only, no `https://` scheme** (rclone adds the scheme) |
| `S4_MEDIA_BUCKET` | Bucket name |
| `TELEDRIVE_API_KEY` | Optional: enables the teldrive branch (see §5) |

```sh
kubectl create secret generic jellyfin-storage -n jellyfin \
  --from-literal=S4_ACCESS_KEY="$S4_ACCESS_KEY" \
  --from-literal=S4_SECRET_KEY="$S4_SECRET_KEY" \
  --from-literal=S4_ENDPOINT_URL="$S4_ENDPOINT_URL" \
  --from-literal=S4_MEDIA_BUCKET="$S4_MEDIA_BUCKET"
```

The sidecar configures S4 from environment only — no rclone config file is written:
`RCLONE_CONFIG_S4_TYPE=s3`, `RCLONE_CONFIG_S4_PROVIDER=Mega`,
`RCLONE_CONFIG_S4_ACCESS_KEY_ID`, `RCLONE_CONFIG_S4_SECRET_ACCESS_KEY`,
`RCLONE_CONFIG_S4_ENDPOINT`; remote `s4:${S4_MEDIA_BUCKET}/${S4_PREFIX:-}`. If you prefer values,
`--set storage.s4.accessKey=...`, `secretKey`, `endpoint`, `bucket`, `prefix` produce
`templates/secret-storage.yaml` — note those values live in the Helm release, so `existingSecret` is
recommended. **Never commit secrets, rclone configs or kubeconfigs**; never print, echo, `cat` or
upload them (CI uses `::add-mask::` for derived values). To rotate a key, recreate the Secret and
restart the deployment; do not paste the value into shell history, issue comments or logs.

## 3. Install with Helm

Helm `v3.22.2`. `localDisk.nodeHostname` is required by `values.schema.json` and must equal the
node's `kubernetes.io/hostname` label (`kubectl get nodes`); it drives the `local` PV's nodeAffinity.

```sh
helm upgrade --install jf charts/jellyfin-media -n jellyfin --create-namespace \
  --set localDisk.nodeHostname=<node> \
  --set storage.existingSecret=jellyfin-storage \
  -f my-values.yaml --wait
```

The storage image repository is `ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/storage` with
`storage.image.pullPolicy: IfNotPresent`. `storage.image.tag` is pinned to the **verified** immutable
tag `sha-6e74940` (CI run [50461284424](https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs/actions/runs/50461284424)); the `image` CI job also publishes `sha-<short>`, `latest` and
`12.4-sha` with `GITHUB_TOKEN` for every main push. An empty `storage.image.tag` falls back to
`12.4-sha` (`.Chart.AppVersion-sha`). Override the pin with:

```sh
--set storage.image.tag=sha-<short>
```

Add `imagePullSecrets: []` entries if the
registry needs credentials. `helm status jf -n jellyfin` shows `templates/NOTES.txt`, including the
Teldrive API-key instructions. Useful local checks before installing: `helm lint`,
`helm unittest charts/jellyfin-media`, and `helm template ... | kubeconform -strict -summary
-kubernetes-version 1.35.0` (`charts/jellyfin-media/ci/ci-values.yaml` is the CI values file).

### Install from the published artifacts

`.github/workflows/publish.yml` publishes the chart after CI succeeds on `main`: as an **OCI artifact
in GitHub Packages (GHCR)** and as a **chart repo on this repository's GitHub Pages**. GHCR OCI is
the primary distribution path:

```sh
helm registry login ghcr.io -u <github-user>
helm install jf oci://ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/charts/jellyfin-media \
  --version 0.1.7 -n jellyfin --create-namespace \
  --set localDisk.nodeHostname=<node> \
  --set storage.existingSecret=jellyfin-storage \
  --set imagePullSecrets[0].name=<ghcr-pull-secret> \
  --wait
```

`0.1.7` is the verified chart version (Publish run
[50461361743](https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs/actions/runs/50461361743),
`0.1.<publish run number>`; see `VERSION.txt` / `index.yaml` for newer ones). The published `0.1.7`
storage image defaults to `:12.4-sha` (`.Chart.AppVersion-sha` with an empty `storage.image.tag`),
while the in-repo chart pins `:sha-6e74940`.
Because this GitHub repo is PRIVATE, pulling
`ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/storage` in the cluster needs an
imagePullSecret — pass its name with `--set imagePullSecrets[0].name=<ghcr-pull-secret>`.

The GitHub Pages chart repo is the same chart served over HTTPS. For this private repo the site has
an opaque domain (`https://automatic-adventure-kk79ep1.pages.github.io/`), not the
`<owner>.github.io/<repo>` form used by public repos; `publish.yml` resolves the actual URL at
package time with `gh api repos/<owner>/<repo>/pages --jq .html_url`, so `index.yaml`, the landing
page and the verification step always use the correct base URL. Get the current URL with that `gh api`
call (or `actions/configure-pages`'s `base_url` output):

```sh
helm repo add jellyfin https://automatic-adventure-kk79ep1.pages.github.io/
helm repo update
helm install jf jellyfin/jellyfin-media --version 0.1.7 -n jellyfin --create-namespace \
  --set localDisk.nodeHostname=<node> \
  --set storage.existingSecret=jellyfin-storage \
  --set imagePullSecrets[0].name=<ghcr-pull-secret> \
  --wait
```

The Pages site serves `index.yaml` (generated by `helm repo index`), the
`jellyfin-media-<version>.tgz` package, `VERSION.txt` (chart, version, app-version, commit, CI run)
and an `index.html` landing page with both install commands. No secret values are ever written into
`index.yaml` or `index.html`.

**Pages caveat:** this GitHub repo is PRIVATE, so the Pages site is only reachable to users
authenticated with GitHub/Enterprise access and a plain unauthenticated `helm repo add` may fail —
use the GHCR OCI path above as the primary distribution method. Pages must also be enabled once:
`publish.yml` tries `POST /repos/<owner>/<repo>/pages` with `build_type=workflow` through the `gh` CLI
using a `pages: write` token, which needs repo admin/maintainer rights and fails with
`Resource not accessible by integration` for a `GITHUB_TOKEN`. Enable it manually once
(Settings → Pages → Source: GitHub Actions), or with an admin `gh api` call.

### Verified deployment

| Component | Working version | Verified by |
|---|---|---|
| Helm chart | `0.1.7` (`Chart.yaml`/`publish.yml` uses `0.1.<publish run number>`) | k3s E2E [50462429577](https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs/actions/runs/50462429577) and DOKS E2E [50464779608](https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs/actions/runs/50464779608) |
| Storage image | `ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/storage:sha-6e74940` (pinned in `values.yaml`; `12.4-sha` / `latest` are rolling equivalents) | CI [50461284424](https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs/actions/runs/50461284424) + both E2Es |
| Jellyfin / rclone / mergerfs / Teldrive | `12.4` / `1.76.1` / `2.42.0` / `2.0.19` | pinned in `Chart.yaml`, Dockerfile and chart values |

Both E2Es ran the full flow: 30 GB ext4 loop disk, S4 merged read-only, local-only writes, Jellyfin
startup wizard, library scan, direct stream and HLS transcode, degraded Teldrive WARN (only allowed
warning), `helm test`, persistence after pod deletion, and cluster/resource teardown.

## 4. The 30 GB space budget

| Default | Value | Chart value | Purpose |
|---|---|---|---|
| `S4_VFS_CACHE_MAX_SIZE` | `8G` | `storage.vfs.s4CacheMaxSize` | S4 `--vfs-cache-mode full` cache |
| `TELDRIVE_VFS_CACHE_MAX_SIZE` | `4G` | `storage.vfs.teldriveCacheMaxSize` | Teldrive VFS cache |
| `MERGERFS_MINFREESPACE` | `2G` | `storage.mergerfs.minFreeSpace` | Free-space headroom on the RW branch |
| `CACHE_DIR` | `$DISK_DIR/.cache` | fixed in `entrypoint.sh` | `.cache/s4` and `.cache/teldrive`, **outside** the merged view |

**Math:** 8G + 4G + 2G = 14G reserved on the 30 GB drive, leaving **about 16 GB for local media**.
`config.size: 5Gi` is a PVC on the default StorageClass, while `cache` and `transcode` (`sizeLimit:
10Gi`) are emptyDirs on the node — that ephemeral config/transcode usage is accounted for off the
physical drive, not inside the 16 GB. Because the cache directory is `$DISK_DIR/.cache` and the merged
root is `$DISK_DIR/media` (`/mnt/disk/media`), Jellyfin never scans VFS cache files.

Tune with `storage.vfs.s4CacheMaxSize`, `storage.vfs.teldriveCacheMaxSize` and
`storage.mergerfs.minFreeSpace`, which map to the sidecar env vars above. Larger caches speed up
remote playback but shrink local media space; smaller caches increase S4/Teldrive reads. Other useful
sidecar defaults: `DISK_DIR=/mnt/disk`, `LOCAL_BRANCH=/mnt/disk/media`, `S4_MOUNT=/mnt/s4`,
`TELDRIVE_MOUNT=/mnt/teldrive`, `MERGED=/mnt/media`, `TELDRIVE_RETRY_INTERVAL=60`. External binary
paths are overridable (`RCLONE_BIN`, `RCLONE_TELDRIVE_BIN`, `MERGERFS_BIN`, `MOUNTS_FILE`) for
`tests/entrypoint_test.sh`.

## 5. Teldrive API key (one manual step)

`teldrive.server.enabled` defaults to `true`: a separate Deployment runs
`ghcr.io/tgdrive/teldrive:2.0.19` with `TELDRIVE_HTTP_ADDRESS=0.0.0.0:8080`,
`TELDRIVE_TELEGRAM_APP_ID` / `TELDRIVE_TELEGRAM_APP_HASH` (from
`teldrive.server.telegram.appId` / `appHash`, set by CI from the `TELEGRAM_APP_ID` /
`TELEGRAM_API_HASH` org secrets), `/health/live` and `/health/ready` probes, and a
`postgres:16-alpine` StatefulSet. `teldrive.service.enabled` (default `false`) exposes the web UI on
ClusterIP port 8080. A Teldrive API key can only be created by a person:

1. Port-forward the service: `kubectl -n jellyfin port-forward svc/<fullname>-teldrive 8080:8080`
   (get the actual `<fullname>` from `helm status jf -n jellyfin` / `kubectl get svc -n jellyfin`).
2. Open `http://127.0.0.1:8080`, log in with your **phone number and code**, then go to
   **Settings → API keys** and create a key.
3. Store the key as an org secret:
   `gh secret set TELEDRIVE_API_KEY --org sharmasecureservicesusa --visibility all`.
4. Supply it to the chart either with
   `helm upgrade jf charts/jellyfin-media -n jellyfin --set storage.teldriveApiKey=<api-key>` (prefer
   `--set-string`/an existing Secret to keep it out of shell history), or add `TELEDRIVE_API_KEY` to
   `jellyfin-storage` and restart the deployment. `templates/NOTES.txt` repeats these steps.

`TELEDRIVE_API_HOST` defaults to `http://<fullname>-teldrive:8080`; set
`teldrive.externalApiHost` to point the rclone fork at an existing Teldrive server, and
`teldrive.server.enabled=false` to omit the in-chart server. Set `teldrive.enabled=false` to drop the
teldrive mount branch entirely. Note the spelling: rclone-side variables use `TELEDRIVE_` (with an E),
while the server's own variables use `TELDRIVE_` (no E), e.g. `TELDRIVE_SECURITY_DATA_KEY`.

**Degraded mode:** until `TELEDRIVE_API_KEY` exists, the branch list is S4 + local only. The sidecar
starts with `TELDRIVE_ENABLED=false` and retries the `rclone-teldrive mount` every
`TELDRIVE_RETRY_INTERVAL=60` seconds in its 10-second supervisor loop; when teldrive comes up later
the changed branch set triggers a mergerfs rebuild. CI turns a missing key into the
`::warning::TELEDRIVE_API_KEY not set — teldrive branch untested (degraded mode verified)` warning
rather than a failure, and asserts the storage logs mention degraded mode. When the key is present,
`RCLONE_CONFIG_TELDRIVE_TYPE=teldrive`, `RCLONE_CONFIG_TELDRIVE_API_HOST` /
`RCLONE_CONFIG_TELDRIVE_API_KEY` (equivalent to `--teldrive-api-host` / `--teldrive-api-key`) and a
separate `--rc-addr 127.0.0.1:5573` are used; S4 uses `127.0.0.1:5572`.

## 6. Operations

| Topic | How |
|---|---|
| Reach Jellyfin | Port 8096, Service `ClusterIP` by default; `service.type` accepts `NodePort` / `LoadBalancer`. Optional Ingress is disabled by default. For local access: `kubectl -n jellyfin port-forward svc/<fullname> 8096:8096` |
| Timezone | `timezone: America/Vancouver` (Kelowna, BC), passed as `TZ` |
| Hardware acceleration | `jellyfin.hardwareAcceleration.enabled=false` by default; enabling mounts `/dev/dri` hostPath into the Jellyfin container |
| Public URL | Optional `JELLYFIN_PublishedServerUrl` env var |
| Health check | `helm test jf -n jellyfin` runs `templates/tests/test-health.yaml`, which curls `/health` and expects `Healthy` |
| Upgrades / removal | `helm upgrade ... --wait` (keys are preserved via `lookup`), `helm uninstall jf -n jellyfin`. `localDisk.reclaimPolicy: Retain` keeps the PV after uninstall, so a released PV may need manual cleanup before a reinstall; `localDisk.existingClaim` can reuse a claim |

## 7. Troubleshooting

Check the sidecar first: `kubectl -n jellyfin logs <pod> -c storage` and
`kubectl -n jellyfin describe pod <pod>`, then `kubectl -n jellyfin exec <pod> -c storage -- cat
/proc/mounts` for mount types (`/mnt/disk` ext4, `/mnt/s4` / `/mnt/teldrive` `fuse.rclone`,
`/mnt/media` `fuse.mergerfs`; `/media` `fuse.mergerfs` in the Jellyfin container).

| Symptom | Check / fix |
|---|---|
| Jellyfin never starts | The native sidecar `startupProbe` runs `healthcheck.sh` with `failureThreshold: 30` × `periodSeconds: 5` (~150 s). `healthcheck.sh` exits 0 only when `/mnt/media` is `fuse.mergerfs` in `/proc/mounts` **and** `/mnt/disk/media` is writable (touch/remove a dotfile). Jellyfin's own startup probe has `failureThreshold: 60`. Requires Kubernetes >= 1.29 |
| mergerfs remount loop | mergerfs daemonizes by default: without `-f` the launcher PID exits immediately and the supervisor keeps remounting a healthy mount every few seconds. `-f` is the **first** argument; `tests/entrypoint_test.sh` asserts this |
| FUSE mount fails | `/dev/fuse` is available through `securityContext.privileged: true` on the `storage` sidecar only; the `jellyfin` container is never privileged. Image has `fuse3` and `fusermount3` |
| `/media` empty in Jellyfin | Shared `media` emptyDir needs `mountPropagation: Bidirectional` on the sidecar and `HostToContainer` on Jellyfin. Both are set in `templates/deployment.yaml`; don't change one without the other |
| Stuck / hung mounts | Unmount with `fusermount3 -uz` in this order: `$MERGED` (`/mnt/media`), teldrive (`/mnt/teldrive`), then S4 (`/mnt/s4`). `entrypoint.sh` does exactly this on `TERM`/`INT`, waits for children, then exits 0; `terminationGracePeriodSeconds: 60` gives it room |
| Degraded mode logs | If S4 credentials are missing or S4 `rclone mount` fails (it waits up to 60 s to appear in `/proc/mounts`), the sidecar logs an error and continues local-only without crash-looping. Teldrive retries every `TELDRIVE_RETRY_INTERVAL=60`. A branch-set change rebuilds mergerfs: kill it, `fusermount3 -uz $MERGED`, start again |
| PVC stuck `Pending` | `localDisk.nodeHostname` must match the node's `kubernetes.io/hostname` used in the `local` PV nodeAffinity; the PVC binds by `volumeName` and needs the matching `storageClassName: jellyfin-local-disk`. `Retain` leaves released PVs behind; use `kubectl get pv,pvc -n jellyfin` and `kubectl describe pvc`, or `localDisk.existingClaim` |
| Teldrive fails with `secure blob key must decode to 32 bytes` | `security.data-key` must base64-decode to exactly 32 bytes (44 base64 chars). `randBytes 32` **already returns base64** — never `randBytes 32 | b64enc` (double encoding). `templates/teldrive-secret.yaml` uses `lookup` to preserve keys across upgrades, `randAlphaNum 48` for the signing key and `randAlphaNum 32` for the DB password. Never rotate the data key on its own: data encrypted with the old key becomes unreadable |
| Teldrive server unreachable | It listens on `127.0.0.1:8080` by default; `TELDRIVE_HTTP_ADDRESS=0.0.0.0:8080` is set by the chart. Check `/health/live`, `/health/ready` and the Postgres StatefulSet |
| CI/E2E failure | On failure `.github/workflows/e2e.yml` collects `kubectl get all,pv,pvc -A`, `describe pod`, logs for every container (including `--previous`), and `dmesg | tail` under `diag/`, strips lines matching secret values, and uploads them as an artifact with 7-day retention. Download with `gh run download <run-id>` and inspect `diag/` |

Never print secrets, rclone configs or kubeconfigs, and never upload them in artifacts; CI uses
`::add-mask::` for values derived from a secret.

## 8. CI and E2E

`.github/workflows/ci.yml` runs on push to `main`, PRs and `workflow_dispatch` with
`concurrency: ci-${{ github.ref }}`, `cancel-in-progress: true` and minimal `permissions`:

| Job (`ubuntu-24.04`) | What it runs |
|---|---|
| `lint` | shellcheck on `docker/storage/*.sh`, `scripts/**/*.sh`, `tests/*.sh`; hadolint on the Dockerfile; actionlint on workflows; yamllint on chart values/ci files |
| `unit` | `sh tests/entrypoint_test.sh`, `bash tests/prepare_node_disk_test.sh` |
| `chart` | `helm lint` (default values, `ci/ci-values.yaml`, `teldrive.server.enabled=false`), `helm unittest charts/jellyfin-media`, `helm template ... | kubeconform -strict -summary -kubernetes-version 1.35.0` |
| `image` | buildx build with `load: true`; smoke-test `rclone version`, `rclone-teldrive version`, `rclone-teldrive help backend teldrive` contains `api-key`, `mergerfs --version` reports 2.42.0; on `main`, push `sha-<short>`, `latest` and `12.4-sha` using `GITHUB_TOKEN` with `permissions: packages: write` |

`.github/workflows/e2e.yml` (triggered by `workflow_dispatch`, or `workflow_run` of CI on `main` with
`conclusion == 'success'`) runs one `e2e` job with `timeout-minutes: 60` on
**`ubuntu-24.04-16core`**, since the disk image, VFS caches and transcoding need more RAM/CPU/disk:

1. 30 GB loop disk: `sudo scripts/prepare-node-disk.sh --loop-file /mnt/jellyfin-disk.img --size 30G --format --mount-point /mnt/jellyfin-disk`; assert ext4 and ≥ 29 G with `df -BG`.
2. Install k3s `v1.35.11+k3s1` (`--write-kubeconfig-mode 644 --disable traefik --node-name jellyfin-e2e`) plus Helm `v3.22.2`; wait for `/readyz` and a Ready node.
3. Build the storage image locally, `docker save | sudo k3s ctr images import -` (avoids GHCR auth for the private repo), set `storage.image.tag` with `pullPolicy: Never`.
4. Create the `jellyfin-storage` Secret from the `S4_*` env (plus `TELEDRIVE_API_KEY` if set) with `--from-literal`, never echoing values; then `helm upgrade --install jf charts/jellyfin-media -n jellyfin -f charts/jellyfin-media/ci/ci-values.yaml --set localDisk.nodeHostname=jellyfin-e2e --set storage.existingSecret=jellyfin-storage ... --wait --timeout 15m`.
5. Mount checks through `kubectl exec`: `/mnt/disk` ext4 ~30G, `/mnt/s4` `fuse.rclone`, `/mnt/media` `fuse.mergerfs`, Jellyfin `/media` `fuse.mergerfs`, S4 listed by `rclone lsf s4:$BUCKET --max-depth 1` (count only).
6. **Write-routing test**: generate a 10 s sample with `/usr/lib/jellyfin-ffmpeg/ffmpeg` into `/media/Movies/CI Sample (2026)/CI Movie (2026).mkv`; assert it exists on the host under `/mnt/jellyfin-disk/media/Movies/...` and is **absent** from S4. The video *file* is named `CI Movie (2026).mkv` (not `CI Sample (2026).mkv`) because Jellyfin's `MovieResolver` ignores any file whose name matches `\bsample\b`; the movie is still named `CI Sample (2026)` from its folder.
7. `scripts/ci/jellyfin-api.sh` drives the full Jellyfin 12.4 startup flow: wizard (`/Startup/Configuration`, `/Startup/User`, `/Startup/RemoteAccess`, `/Startup/Complete`), auth via `/Users/AuthenticateByName`, library creation and scan, direct stream (`206`), and HLS `master.m3u8` → variant playlist → first segment. API calls use `Authorization: MediaBrowser Token="<token>"`, not the `api_key` query param.
8. Teldrive server Ready + `/health/ready` 200. If `TELEDRIVE_API_KEY` is set: `/mnt/teldrive` `fuse.rclone`, branch present, `rclone-teldrive lsd teldrive:` works. Otherwise the `::warning::` above and degraded-mode log assertion (the only allowed WARN).
9. `helm test jf -n jellyfin`, then **persistence**: delete the Jellyfin pod, wait for Ready, confirm the CI movie still exists on the local disk and `GET /Library/VirtualFolders` still lists the library without rerunning the wizard.
10. `if: failure()` collects `diag/` (secret lines stripped, 7-day artifact); `if: always()` runs `helm uninstall`, `k3s-uninstall.sh`, `umount`, `losetup -d` (best effort). A `$GITHUB_STEP_SUMMARY` table records PASS / WARN / FAIL per check.

Watch runs with `gh run watch --exit-status`, inspect failures with `gh run view <id> --log-failed`, or
start E2E manually with `gh workflow run e2e.yml`. The k3s E2E and the CI / Publish workflows use
ephemeral k3s clusters or standard GitHub-hosted runners — free tier only, no managed clusters. In
addition, `.github/workflows/e2e-doks.yml` creates ephemeral **PAID DOKS clusters** (explicitly
authorized by the user as an exception to GEMINI.md §3's free-tier-only rule), which are **always
deleted after the E2E test**; that near-mandatory deletion is the cost control. Actions are pinned by
full commit SHA with a `# vX` comment, `timeout-minutes` set on every job, and only the confirmed
runner labels `ubuntu-24.04` / `ubuntu-24.04-16core` are used.

### Publish pipeline

The build/test/deploy chain is **`CI` → `Publish` → `E2E DOKS`**. `.github/workflows/publish.yml`
starts from `workflow_run` of CI success on `main`, or manually with `gh workflow run publish.yml`
(`workflow_dispatch`). It publishes **both** the OCI chart to GitHub Packages (GHCR) and the Helm
chart repo to this repository's GitHub Pages. All jobs are `ubuntu-24.04` with `timeout-minutes: 15`
and actions pinned by full commit SHA with `# vX` comments.

| Job | What it does |
|---|---|
| `package` | Helm `v3.22.2`; chart version `0.1.<publish run number>` (`0.1.$GITHUB_RUN_NUMBER`); resolves the real Pages base URL via `gh api .../pages --jq .html_url` (`pages: read`), `helm lint`, `helm package --app-version 12.4`, `helm repo index dist --url "$PAGES_BASE_URL"`; generates `dist/index.yaml`, `dist/VERSION.txt` and the `dist/index.html` landing page; uploads the `helm-chart` Actions artifact |
| `ghcr` | `helm registry login ghcr.io` with `GITHUB_TOKEN` (`packages: write`), then `helm push ... oci://ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/charts`. The resulting install source is `oci://ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/charts/jellyfin-media` |
| `pages` | Enables Pages with the GitHub Actions source via `gh api` (idempotent, `pages: write`, needs admin rights); pinned `actions/configure-pages`, `actions/upload-pages-artifact` and `actions/deploy-pages` with `environment: github-pages`; verifies `index.yaml`, `index.html` and configure-pages' `base_url` all match the resolved Pages URL |

The `helm-chart` Actions artifact is the handoff between the `package`, `ghcr` and `pages` jobs.
Permissions are minimal per job: `contents: read` for `package`, plus `packages: write` for `ghcr`
and `pages: write` / `id-token: write` for `pages`. The `.github/workflows/e2e-doks.yml` workflow
then consumes the published OCI chart (see §3).

### Ephemeral DOKS E2E

`.github/workflows/e2e-doks.yml` triggers from `workflow_run` of `Publish` success on `main`, or
`workflow_dispatch`, closing the `CI` → `Publish` → `E2E DOKS` chain. This is the one **paid**
workflow: an ephemeral DigitalOcean Kubernetes cluster, explicitly authorized by the user as an
exception to GEMINI.md §3's free-tier-only rule. It is always deleted after the test.

| Item | Value |
|---|---|
| Runner / timeouts | `ubuntu-24.04` only; `e2e` `timeout-minutes: 60`, `cleanup` `timeout-minutes: 15` |
| Cluster | `jf-doks-e2e-<run_id>-<run_attempt>`, 1 node, `--ha=false` explicitly disables the $40/mo HA control plane (DOKS 1.36+ defaults HA on); `doctl` via pinned `digitalocean/action-doctl` v2.5.2 |
| `workflow_dispatch` inputs | `chart_version` (empty → latest publish / OCI chart version), `region` (default `sfo3`), `size` (default `s-4vcpu-8gb`), `doks_version` (empty → doctl latest), `keep_debug` |
| Token discovery | Org secret listing is HTTP 403, so `.github/workflows/secrets-probe.yml` reports presence/length only for `DOCTL_API_KEY`, `DIGITALOCEAN_ACCESS_TOKEN`, `DO_API_TOKEN`, `DO_TOKEN`; the first non-empty is used and masked |
| Node disk prep | Managed nodes have no SSH: a privileged Job runs the real `scripts/prepare-node-disk.sh` from a ConfigMap with `Bidirectional` propagation and a 30 GB ext4 loop file. The only `hostPath` is `/mnt` for node prep; the chart's 30 GB drive remains a `local` PV |
| Helm install | `helm upgrade --install jf oci://ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/charts/jellyfin-media --version 0.1.<publish run number> --wait --timeout 15m`, with `localDisk.nodeHostname` from the DOKS node's `kubernetes.io/hostname`, a `ghcr-auth` pull Secret from `GITHUB_TOKEN` for the private storage image, and the `jellyfin-storage` Secret from the `S4_*` env |

Checks (PASS / WARN / FAIL in `$GITHUB_STEP_SUMMARY`): mounts (`/mnt/disk` ext4, `/mnt/s4`
`fuse.rclone`, `/mnt/media` `fuse.mergerfs`, Jellyfin `/media` `fuse.mergerfs`), S4 entries visible in
`/media`, write-routing (CI movie on the node disk and absent from S4), the full
`scripts/ci/jellyfin-api.sh` flow (wizard, auth, library scan, direct stream, HLS transcode segment),
Teldrive server Ready + `/health/ready` 200 with `::warning::TELEDRIVE_API_KEY not set — teldrive
branch untested (degraded mode verified)` when the key is missing, `helm test`, and persistence after
pod deletion (movie still on the local disk and `GET /Library/VirtualFolders` without rerunning the
wizard). On failure, a secret-stripped `diag/` artifact is uploaded with 7-day retention;
`keep_debug` keeps an extra diagnostics artifact but **never skips cluster teardown**. Kubeconfigs,
tokens and secret values are never printed.

**Deletion is near-mandatory cost control.** The `e2e` job's `if: always()` step runs `helm
uninstall` and `doctl kubernetes cluster delete --dangerous --force --interactive=false` (also removes
associated load balancers/volumes/snapshots), verifies deletion, and cleans up only volumes tagged
with this run's unique cluster name. A separate `cleanup` job (`needs: [e2e]`, `if: always()`,
`ubuntu-24.04`, 15 min) re-resolves the token and deletes the cluster if it still exists — the safety
net if the `e2e` job times out or is cancelled. `concurrency` never cancels a run while a paid
cluster may exist. That cleanup job also runs a **post-run billing sweep**: deletes ALL unattached
Block Storage volumes (`droplet_ids` empty), E2E-owned droplets, load balancers, snapshots and
reserved IPs (matched by `jf-doks-e2e-` name/tags), then verifies zero E2E clusters and zero
unattached volumes remain and fails loudly otherwise.

**Pricing** (DigitalOcean DOKS, verified 17 Nov 2026 at
https://docs.digitalocean.com/products/kubernetes/details/pricing/): the control plane is free; an
HA control plane costs $40/month (we do **not** enable HA). Worker nodes are Droplets billed **per
second** with a minimum of 60 seconds / $0.01 per node, and bundled plans are capped at 672 hours
(28 days) per month. Load balancers, Block Storage volumes and NFS are billed separately at their
own rates; each node includes an outbound transfer allowance with overage $0.01/GiB. The E2E uses
`s-4vcpu-8gb` (approximately $48/month when run continuously, so a ~1-hour test costs a few cents
of node time) plus two 5Gi Block Storage volumes (`config` + teldrive Postgres) prorated per
GB-month; the ClusterIP Service avoids load-balancer charges. **No DOKS free tier or free-trial
credit is assumed**, so there are no credit expiry dates to track; cost notes are also written to
`$GITHUB_STEP_SUMMARY`.

```sh
gh workflow run e2e-doks.yml -f chart_version=0.1.<n>
gh run watch --exit-status
gh run view <id> --log-failed
```

For a full account-wide sweep (all `jf-doks-e2e-*` clusters, all unattached volumes, and optionally
**every** remaining billable resource), use `.github/workflows/cleanup-doks.yml`:

```sh
gh workflow run cleanup-doks.yml                       # E2E-owned + all unattached volumes
gh workflow run cleanup-doks.yml -f dry_run=true      # inventory only, no deletions
gh workflow run cleanup-doks.yml -f purge_all_billable=true -f cluster=jf-doks-e2e-<run_id>-1
```

It inventories clusters, volumes, droplets, load balancers, snapshots and reserved IPs into `diag/`,
deletes with `doctl ... delete --force` / `doctl kubernetes cluster delete --dangerous --force`, verifies no
E2E clusters or unattached volumes remain, and writes a `$GITHUB_STEP_SUMMARY` table. `workflow_run`
is deliberately not used: `CI` → `Publish` → `E2E DOKS` already reaches GitHub's three-level chain
limit, so automatic cleanup lives inside the DOKS workflow and this standalone one is the manual
sweep. Manual panic cleanup for a single cluster:

```sh
doctl kubernetes cluster delete jf-doks-e2e-<run_id>-<attempt> --dangerous --force
doctl compute volume list -o json | jq -r '.[] | select((.droplet_ids // []) | length == 0) | .id' \
  | while IFS= read -r id; do doctl compute volume delete "$id" --force; done
```

Never print kubeconfigs or tokens while doing this.

### Definition of done

- [ ] CI green on `main` (lint, unit, chart, image).
- [ ] E2E green on `ubuntu-24.04-16core`: 30 GB disk mounted, S4 merged, writes land on the local disk only, Jellyfin indexes the library and streams it (direct + HLS), data persists after the pod restarts, and `helm test` passes.
- [ ] Teldrive server healthy; teldrive branch either verified or explicitly WARN-degraded.
- [ ] README documents node disk prep, the install command, the 30 GB space budget, the Teldrive API-key step, and troubleshooting.
- [ ] No secret values in any log, artifact or committed file.
- [ ] Published chart: GHCR OCI chart at `oci://ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/charts/jellyfin-media` plus the GitHub Pages chart repo (opaque private-repo Pages URL resolved by `publish.yml`) with `index.yaml`, `VERSION.txt` and `index.html`.
- [ ] DOKS E2E green on `ubuntu-24.04` from the published OCI chart, with the ephemeral PAID cluster verified deleted after the run.
