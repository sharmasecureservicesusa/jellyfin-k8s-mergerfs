# GEMINI.md — Build instructions for `jellyfin-k8s-mergerfs`

You are Gemini CLI working inside the repo `sharmasecureservicesusa/jellyfin-k8s-mergerfs`
(private, already created, default branch `main`). Read this whole file before acting.
Work in the phases below, in order. Stop at each **STOP** marker, summarize, and wait for the user.

---

## 1. Goal

Build a Jellyfin media server that runs on Kubernetes and installs with Helm. The media library
combines three sources into one directory using **mergerfs**:

| Branch | Source | Mounted with | Writable |
|---|---|---|---|
| `local` | A **30 GB physical drive** on the node (ext4) | Kubernetes `local` PersistentVolume | Yes. All new files go here |
| `s4` | MEGA S4 object storage (S3-compatible) bucket | `rclone mount` (stock rclone, `s3` backend, `provider = Mega`) | No (`=NC`) |
| `teldrive` | A Teldrive server (Telegram-backed drive) | `rclone mount` (tgdrive/rclone fork, `teldrive` backend) | No (`=NC`) |

Jellyfin sees one merged library at `/media`. CI must test and verify this with GitHub Actions
workflows on the right runner sizes.

---

## 2. Facts already verified (do not re-discover; trust these)

### GitHub org
- Org: `sharmasecureservicesusa`, **Enterprise** plan, 2FA required.
- The `gh` token **cannot** list org secrets, variables, or runners (HTTP 403, needs `admin:org`).
  Do not try `gh auth refresh`. Check if a secret exists only from inside a workflow, by
  presence and length. Never print the value.
- Repo already contains `.github/workflows/secrets-probe.yml`. It ran on 2026-12-17 with these results:

| Secret | Status |
|---|---|
| `S4_ACCESS_KEY` | present |
| `S4_SECRET_KEY` | present |
| `S4_ENDPOINT_URL` | present, **host only, no `https://` scheme** (rclone handles that) |
| `S4_MEDIA_BUCKET` | present |
| `TELEGRAM_APP_ID` | present |
| `TELEGRAM_API_HASH` | present |
| `TAILSCALE_OAUTH_CLIENT_ID` / `TAILSCALE_OAUTH_CLIENT_SECRET` | present (not needed for this project) |
| `TELEDRIVE_API_KEY` | **missing** |
| `TELEDRIVE_API_HOST` | **missing** |
| `GHCR_PAT` | missing (use `GITHUB_TOKEN` instead) |

  Use the names above exactly. Note the spelling: rclone-side variables use `TELEDRIVE_`
  (with an E), while the Teldrive server's own config variables use `TELDRIVE_` (no E).
  This matches the sibling repo `repo-bflgsw` and is intentional.
- A Teldrive API key can only be created by a person: they log in with a phone number and code in
  the Teldrive web UI, then go to Settings → API keys. So the chart must **run its own Teldrive
  server** (using `TELEGRAM_APP_ID` and `TELEGRAM_API_HASH`). The teldrive branch must start in
  **degraded mode** (S4 + local only) until `TELEDRIVE_API_KEY` exists. CI must turn a missing
  key into a `::warning::`, not a failure.

### Runners (these labels are confirmed to work in this org)
| Job type | `runs-on` | Why |
|---|---|---|
| Lint, unit tests, helm unittest, kubeconform, secrets probe | `ubuntu-24.04` | Light work. Uses the standard hosted runner |
| Docker image build (+ push to GHCR) | `ubuntu-24.04` | Building one Alpine image is enough for this runner |
| End-to-end k3s + Jellyfin + 30 GB loop disk + ffmpeg transcode | `ubuntu-24.04-16core` | Needs more RAM/CPU and disk for the 30 GB disk image, VFS caches, and transcoding. Already proven in `repo-bflgsw/e2e-k3s.yml` |

Do **not** invent other larger-runner labels (for example `-4core` or `-8core`). Jobs with a label
that does not exist wait in the queue forever. Set `timeout-minutes` on every job.

### Pinned versions (verified 2026-12-16)
| Component | Version / source |
|---|---|
| Jellyfin | `jellyfin/jellyfin:12.4` (12.x is current stable; API unchanged from 10.x, see §6) |
| rclone (S4) | `rclone/rclone:1.76.1` image → copy `/usr/local/bin/rclone` |
| rclone fork (Teldrive) | `https://github.com/tgdrive/rclone/releases/download/v1.76.1/rclone-v1.76.1-linux-amd64.zip`. Binary goes in as `/usr/local/bin/rclone-teldrive`. Options: `--teldrive-api-host`, `--teldrive-api-key` (env `RCLONE_CONFIG_TELDRIVE_API_HOST` / `_API_KEY`) |
| mergerfs | `https://github.com/trapexit/mergerfs/releases/download/2.42.0/mergerfs-2.42.0-static-linux_amd64.tar.gz`, sha256 `0cf8692e1687c8a1140c714966c6f5f4b498a1537f1a0bef5665082ecb35fc12` |
| Teldrive server | `ghcr.io/tgdrive/teldrive:2.0.19` (distroless, nonroot, `ENTRYPOINT teldrive`, `CMD serve`, port 8080, `/health/live`, `/health/ready`) |
| Postgres for Teldrive | `postgres:16-alpine` (proven with Teldrive in `repo-bflgsw`) |
| k3s (CI) | `v1.35.11+k3s1` |
| Helm | `v3.22.2`; helm-unittest `v1.3.0`; kubeconform `v0.8.0` |
| Base image for storage sidecar | `alpine:3.21` + `fuse3 ca-certificates tzdata` |

Compute sha256 for any download you add and verify it with `sha256sum -c`. The tgdrive zip
sha256 used before was `37aae7e377518a2a68e2ccdd67a5d59342b06724e37abb5b4556097a403f28f6`.
Re-check it before you pin it.

### Lessons from the sibling repo `repo-bflgsw` (Plex version). Do not repeat these bugs
1. **mergerfs must run with `-f` (foreground).** mergerfs daemonizes by default. If a supervisor
   watches the launcher PID, that PID exits right away, and the supervisor keeps remounting a
   healthy mount every few seconds. Put `-f` first in the mergerfs args and add a unit test for it.
2. **Teldrive `security.data-key` must base64-decode to exactly 32 bytes.** In Helm, `randBytes 32`
   **already returns base64**. Never write `randBytes 32 | b64enc`. That double-encodes the key and
   Teldrive fails with `secure blob key must decode to 32 bytes`. `signing-key` must be at least 32
   characters (`randAlphaNum 48`). Keep existing keys across upgrades with `lookup`. Never rotate
   the data key on its own, because data encrypted with the old key can no longer be read.
3. Teldrive listens on `127.0.0.1:8080` by default. Set `TELDRIVE_HTTP_ADDRESS=0.0.0.0:8080`.
4. A shared `emptyDir` + `mountPropagation: Bidirectional` (privileged sidecar) →
   `HostToContainer` (Jellyfin) works on both k3s and DOKS.

---

## 3. User preferences (hard rules)
- Scripts must be **fully unattended**: no prompts, no `read`, no interactive confirmations.
  Control everything with flags or env vars. Destructive actions need an explicit `--force` flag.
- Never print, echo, `cat`, or upload secrets, rclone configs, or kubeconfigs. Add
  `::add-mask::` for any value derived from a secret.
- Cloud resources: free tier only. This project uses ephemeral runner clusters (k3s), so no
  paid cloud. If you ever propose a managed cluster, note its free-tier limits and expiry dates.
- Canadian user (Kelowna, BC). Use `TZ=America/Vancouver` as the chart default.
- Use the `gh` CLI for GitHub operations. Commits must end with the trailer
  `Co-authored-by: Perplexity <noreply@perplexity.ai>` only if the user asks for it. Otherwise use normal commits.
- Pin every action by full commit SHA with a `# vX` comment. Keep `permissions:` to the minimum each job needs.

---

## 4. Target repository layout

```
.
├── GEMINI.md                         # this file
├── README.md                         # user-facing install + ops guide
├── .gitignore / .helmignore / .dockerignore
├── docker/storage/
│   ├── Dockerfile                    # alpine + rclone + rclone-teldrive + mergerfs static
│   ├── entrypoint.sh                 # POSIX sh supervisor (see §5.1)
│   └── healthcheck.sh                # exit 0 only when merged mount is healthy
├── scripts/
│   ├── prepare-node-disk.sh          # format/mount the 30 GB drive on the node (unattended)
│   └── ci/jellyfin-api.sh            # helper used by E2E to drive Jellyfin API
├── charts/jellyfin-media/
│   ├── Chart.yaml                    # apiVersion v2, appVersion "12.4"
│   ├── values.yaml
│   ├── values.schema.json            # validate localDisk.size, required nodeHostname, etc.
│   ├── ci/ci-values.yaml             # values used by kubeconform + E2E
│   ├── templates/
│   │   ├── _helpers.tpl
│   │   ├── NOTES.txt
│   │   ├── pv-local-disk.yaml        # local PV (30Gi) with nodeAffinity
│   │   ├── pvc-local-disk.yaml
│   │   ├── pvc-config.yaml           # Jellyfin /config (default StorageClass)
│   │   ├── secret-storage.yaml       # S4 + TELEDRIVE_API_KEY (skipped if existingSecret)
│   │   ├── deployment.yaml           # Jellyfin + native sidecar "storage"
│   │   ├── service.yaml              # 8096
│   │   ├── teldrive-secret.yaml      # signing/data keys, DB password (lookup-preserved)
│   │   ├── teldrive-deployment.yaml
│   │   ├── teldrive-service.yaml
│   │   ├── teldrive-postgres.yaml    # StatefulSet + headless Service + PVC
│   │   └── tests/test-health.yaml    # helm test: curl /health == "Healthy"
│   └── tests/                        # helm-unittest suites
│       ├── deployment_test.yaml
│       ├── localdisk_test.yaml
│       ├── teldrive_secret_test.yaml
│       └── storage_secret_test.yaml
├── tests/
│   ├── entrypoint_test.sh            # stub rclone/mergerfs, assert args + degraded logic
│   └── prepare_node_disk_test.sh     # dry-run mode assertions
└── .github/workflows/
    ├── secrets-probe.yml             # exists already
    ├── ci.yml                        # lint + unit + chart tests + image build
    └── e2e.yml                       # k3s end-to-end on ubuntu-24.04-16core
```

---

## 5. Component specifications

### 5.1 Storage sidecar image (`docker/storage`)
Multi-stage Dockerfile. Final image is `alpine:3.21` with `fuse3 ca-certificates tzdata wget`
and these binaries:
`/usr/local/bin/rclone`, `/usr/local/bin/rclone-teldrive`, `/usr/local/bin/mergerfs`,
`entrypoint.sh`, `healthcheck.sh`. Add OCI labels, with
`org.opencontainers.image.source=https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs`
so the GHCR package links to the repo.

`entrypoint.sh` (POSIX `sh`, `set -eu`, passes shellcheck) does the following:
1. Env defaults:
   - `DISK_DIR=/mnt/disk` (the 30 GB drive root)
   - `LOCAL_BRANCH=$DISK_DIR/media`
   - `CACHE_DIR=$DISK_DIR/.cache` (VFS caches live on the physical drive, outside the merged view)
   - `S4_MOUNT=/mnt/s4`, `TELDRIVE_MOUNT=/mnt/teldrive`, `MERGED=/mnt/media`
   - `S4_VFS_CACHE_MAX_SIZE=8G`, `TELDRIVE_VFS_CACHE_MAX_SIZE=4G`, `MERGERFS_MINFREESPACE=2G`
   - `TELDRIVE_ENABLED=false`, `TELDRIVE_RETRY_INTERVAL=60`
   - These defaults leave about 16 GB of the 30 GB drive for local media. Document the math in README.
2. Create `$LOCAL_BRANCH/{Movies,Shows,Music}` and the cache dirs.
3. Configure S4 using env only, with no config file written:
   `RCLONE_CONFIG_S4_TYPE=s3`, `RCLONE_CONFIG_S4_PROVIDER=Mega`,
   `RCLONE_CONFIG_S4_ACCESS_KEY_ID=$S4_ACCESS_KEY`, `RCLONE_CONFIG_S4_SECRET_ACCESS_KEY=$S4_SECRET_KEY`,
   `RCLONE_CONFIG_S4_ENDPOINT=$S4_ENDPOINT_URL`. The remote is `s4:${S4_MEDIA_BUCKET}/${S4_PREFIX:-}`.
4. `rclone mount` S4 → `$S4_MOUNT` with `--read-only --allow-other --vfs-cache-mode full
   --cache-dir $CACHE_DIR/s4 --vfs-cache-max-size $S4_VFS_CACHE_MAX_SIZE --dir-cache-time 72h
   --poll-interval 0 --vfs-read-chunk-size 32M --vfs-read-chunk-size-limit 256M --rc
   --rc-addr 127.0.0.1:5572 --rc-no-auth`. Wait up to 60 s for it to show in `/proc/mounts`.
   If S4 credentials are missing or the mount fails, log an error and continue **degraded**
   (local only). Do not crash-loop.
5. If `TELDRIVE_ENABLED=true` and `TELEDRIVE_API_KEY` is set, try to mount
   `rclone-teldrive mount teldrive: $TELDRIVE_MOUNT --read-only ...`, with
   `RCLONE_CONFIG_TELDRIVE_TYPE=teldrive`, `..._API_HOST=$TELEDRIVE_API_HOST`, `..._API_KEY=$TELEDRIVE_API_KEY`
   and its own cache dir and `--rc-addr 127.0.0.1:5573`. If that fails, keep retrying every
   `TELDRIVE_RETRY_INTERVAL` in the supervisor loop.
6. Build the mergerfs branches from the mounts that are actually up:
   `$LOCAL_BRANCH=RW[:$S4_MOUNT=NC][:$TELDRIVE_MOUNT=NC]`. Run:
   `mergerfs -f -o allow_other,cache.files=partial,dropcacheonclose=true,category.create=ff,moveonenospc=true,minfreespace=$MERGERFS_MINFREESPACE,fsname=jellyfin-media <branches> $MERGED &`
   (`-f` must come **first**. See lesson 1.)
7. Supervisor loop every 10 s:
   - If an rclone mount dies, restart it.
   - If the set of mounted branches changes (for example, teldrive comes up later), rebuild
     mergerfs: kill it, `fusermount3 -uz $MERGED`, then start it again with the new branches.
   - If mergerfs exits, rebuild it.
8. On `TERM`/`INT`, unmount in this order: `$MERGED`, then the teldrive mount, then the S4 mount
   (`fusermount3 -uz`). Wait for the children to exit, then exit 0.
9. `healthcheck.sh` exits 0 only when `$MERGED` is `fuse.mergerfs` in `/proc/mounts` **and**
   `$LOCAL_BRANCH` is writable (touch and remove a dotfile).
10. Make every external binary path an overridable env var (`RCLONE_BIN`, `RCLONE_TELDRIVE_BIN`,
   `MERGERFS_BIN`, `MOUNTS_FILE`) so `tests/entrypoint_test.sh` can stub them.

### 5.2 30 GB physical drive
- `scripts/prepare-node-disk.sh` runs on the node as root and is unattended. Flags:
  `--device /dev/sdX` **or** `--loop-file PATH --size 30G` (the CI loop file stands in for the drive),
  `--mount-point /mnt/jellyfin-disk` (default), `--label JELLYFIN_MEDIA`, `--format`, `--force`, `--dry-run`.
  - It never formats a device that already has a filesystem unless `--force` is given.
  - It adds an `/etc/fstab` entry by `UUID=` with `defaults,nofail,noatime` (skipped for loop files).
  - It creates `media/{Movies,Shows,Music}` and `.cache/`, then runs `chown 0:0`.
  - It prints `df -h` for the mount point at the end.
- The chart creates a **`local` PersistentVolume** (not hostPath) so the scheduler pins the pod to
  the node that has the drive:
  ```yaml
  localDisk:
    enabled: true
    path: /mnt/jellyfin-disk        # where the drive is mounted on the node
    size: 30Gi
    nodeHostname: ""                # REQUIRED (schema-enforced) → nodeAffinity kubernetes.io/hostname
    storageClassName: jellyfin-local-disk
    reclaimPolicy: Retain
    existingClaim: ""               # skip PV/PVC creation and use this claim
  ```
  The PVC binds with `volumeName` set to the PV and the matching `storageClassName`. Mount it at
  `/mnt/disk` in the storage sidecar only. Jellyfin never mounts the raw disk.

### 5.3 Jellyfin Deployment
- `replicas: 1`, `strategy: Recreate` (the volume is RWO on local disk).
- Pod spec:
  - **Native sidecar**: an `initContainers` entry named `storage` with `restartPolicy: Always`,
    `securityContext.privileged: true`, and a `startupProbe` that runs `healthcheck.sh` with
    `failureThreshold: 30, periodSeconds: 5`. Native sidecars need Kubernetes 1.29 or newer;
    k3s 1.35 qualifies. The startup probe makes Jellyfin wait until the merged mount exists.
    Volumes: `disk` → `/mnt/disk`, `media` (emptyDir) → `/mnt/media` with
    `mountPropagation: Bidirectional`, `/dev/fuse` comes from privileged mode. Env comes from
    the storage Secret plus `TELDRIVE_ENABLED` and `TELEDRIVE_API_HOST`. `TELEDRIVE_API_HOST`
    defaults to `http://<fullname>-teldrive:8080`; `teldrive.externalApiHost` overrides it.
    Resources: requests 100m/256Mi, limit memory 1Gi.
  - `jellyfin` container: `jellyfin/jellyfin:12.4`, port 8096. Volumes: `config` PVC → `/config`,
    `cache` emptyDir → `/cache`, `transcode` emptyDir (sizeLimit 10Gi) for transcodes,
    `media` → `/media` with `mountPropagation: HostToContainer`. Probes on `GET /health`
    (body `Healthy`): startup (failureThreshold 60), liveness, readiness. Env: `TZ`,
    `JELLYFIN_PublishedServerUrl` (optional). Optional `/dev/dri` hostPath behind
    `jellyfin.hardwareAcceleration.enabled=false`.
- `terminationGracePeriodSeconds: 60` so the sidecar can unmount cleanly.
- Service: `ClusterIP` by default with `service.type` configurable (NodePort/LoadBalancer).
  Optional Ingress is disabled by default.

### 5.4 Teldrive server (`teldrive.server.enabled`, default `true`)
- A separate Deployment (not a sidecar) running `ghcr.io/tgdrive/teldrive:2.0.19`, `args: ["serve"]`.
  Env:
  - `TELDRIVE_HTTP_ADDRESS=0.0.0.0:8080`
  - `TELDRIVE_DATABASE_URL=postgres://teldrive:$(POSTGRES_PASSWORD)@<fullname>-teldrive-db:5432/teldrive?sslmode=disable`
  - `TELDRIVE_TELEGRAM_APP_ID`, `TELDRIVE_TELEGRAM_APP_HASH` (from values, set by CI from the `TELEGRAM_*` secrets)
  - `TELDRIVE_SECURITY_SIGNING_KEY`, `TELDRIVE_SECURITY_DATA_KEY`
  Probes: `/health/live` and `/health/ready`. Pod `securityContext`: `runAsNonRoot`, uid 65532,
  `readOnlyRootFilesystem` with an emptyDir at `/var/cache/teldrive`.
- Postgres StatefulSet `postgres:16-alpine`, 1 replica, 5Gi PVC on the default StorageClass,
  `pg_isready` probes.
- `teldrive-secret.yaml` follows lesson 2 exactly: `lookup` the existing Secret and reuse it.
  Otherwise use `randAlphaNum 48` for the signing key, `randBytes 32` for the data key
  (no `b64enc` on the data key), and `randAlphaNum 32` for the DB password. Put both secret
  templates under `stringData`, or under `data` with a single `b64enc`. Write a unit test that
  decodes the generated data key and asserts it is 32 bytes (44 base64 chars).
- `teldrive.service.enabled` exposes the web UI (ClusterIP 8080). NOTES.txt explains the manual
  step: port-forward the UI, log in with phone and code, create an API key, run
  `gh secret set TELEDRIVE_API_KEY --org sharmasecureservicesusa --visibility all` (the user does
  this, not you), then `helm upgrade --set storage.teldriveApiKey=...` or use the existing Secret.

### 5.5 values.yaml essentials
```yaml
image:   { repository: jellyfin/jellyfin, tag: "12.4", pullPolicy: IfNotPresent }
storage:
  image: { repository: ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/storage, tag: "", pullPolicy: IfNotPresent }  # tag "" → .Chart.AppVersion-sha via CI
  existingSecret: ""              # keys: S4_ACCESS_KEY S4_SECRET_KEY S4_ENDPOINT_URL S4_MEDIA_BUCKET [TELEDRIVE_API_KEY]
  s4: { accessKey: "", secretKey: "", endpoint: "", bucket: "", prefix: "" }
  teldriveApiKey: ""
  vfs: { s4CacheMaxSize: 8G, teldriveCacheMaxSize: 4G }
  mergerfs: { minFreeSpace: 2G }
localDisk: {...see 5.2...}
config:  { size: 5Gi, storageClassName: "" }
teldrive:
  enabled: true                   # mount branch
  externalApiHost: ""             # use an existing Teldrive server instead of the in-chart one
  server: { enabled: true, image: {...}, telegram: { appId: "", appHash: "" }, signingKey: "", dataKey: "" }
  postgres: { image: {...}, size: 5Gi }
  service: { enabled: false, port: 8080 }
timezone: America/Vancouver
imagePullSecrets: []
```

---

## 6. Jellyfin 12.4 API (verified against `v12.4` source)
`StartupController` (policy `FirstTimeSetupOrElevated`, so no auth is needed before setup is complete):
1. `POST /Startup/Configuration` `{"UICulture":"en-US","MetadataCountryCode":"CA","PreferredMetadataLanguage":"en"}`
2. `GET /Startup/User` (call this first; it initializes the default user), then
   `POST /Startup/User` `{"Name":"ci-admin","Password":"<random>"}`
3. `POST /Startup/RemoteAccess` `{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}`
4. `POST /Startup/Complete`
5. `POST /Users/AuthenticateByName` `{"Username":"ci-admin","Pw":"<random>"}` with header
   `Authorization: MediaBrowser Client="ci", Device="gha", DeviceId="gha-$RUN_ID", Version="1.0"`.
   Read `AccessToken` and send `Authorization: MediaBrowser Token="<token>"` on every later call.
   Do not use the `api_key` query param.
6. `POST /Library/VirtualFolders?name=Movies&collectionType=movies&paths=/media/Movies&refreshLibrary=true`
   with body `{"LibraryOptions":{}}`. This returns 204.
7. Poll `GET /Items?Recursive=true&IncludeItemTypes=Movie` until the CI movie shows up.
8. Direct stream: `GET /Videos/{id}/stream?static=true` with `Range: bytes=0-1048575`. Expect 206
   and more than 0 bytes.
9. Transcode: `GET /Videos/{id}/master.m3u8?MediaSourceId={id}&VideoCodec=h264&AudioCodec=aac&MaxStreamingBitrate=2000000`.
   Follow it to the variant playlist, fetch the first `.ts`/`.mp4` segment, and expect more than 0 bytes.

Put this flow in `scripts/ci/jellyfin-api.sh` (bash, `curl` + `jq`, unattended). It talks to
`http://127.0.0.1:8096` through `kubectl port-forward`.

---

## 7. GitHub Actions workflows

### 7.1 `ci.yml` (on push to `main`, PRs, `workflow_dispatch`)
- `concurrency: ci-${{ github.ref }}`, `cancel-in-progress: true`. Default `permissions: contents: read`.
- Job `lint` (`ubuntu-24.04`, 15 min):
  - shellcheck on `docker/storage/*.sh`, `scripts/**/*.sh`, `tests/*.sh`
  - hadolint on the Dockerfile
  - actionlint on the workflows
  - yamllint on the chart values and ci files
- Job `unit` (`ubuntu-24.04`, 15 min): `sh tests/entrypoint_test.sh`, `bash tests/prepare_node_disk_test.sh`.
- Job `chart` (`ubuntu-24.04`, 15 min):
  - `helm lint` with default values, `ci/ci-values.yaml`, and `teldrive.server.enabled=false`
  - `helm unittest charts/jellyfin-media`
  - `helm template ... | kubeconform -strict -summary -kubernetes-version 1.35.0` (`-skip` CRDs if any)
- Job `image` (`ubuntu-24.04`, 30 min, `needs: [lint, unit]`, `permissions: packages: write` on main only):
  - buildx build with `load: true`
  - Smoke test: `rclone version`, `rclone-teldrive version`, and `rclone-teldrive help backend teldrive`
    output must contain `api-key`; `mergerfs --version` must report 2.42.0
  - On `main`: push to `ghcr.io/sharmasecureservicesusa/jellyfin-k8s-mergerfs/storage` with tags
    `sha-<short>` and `latest`, logging in with `GITHUB_TOKEN`

### 7.2 `e2e.yml`
- Triggers: `workflow_dispatch` (inputs: `keep_debug` bool), and `workflow_run` of `CI` on `main`
  with `conclusion == 'success'`.
- One job `e2e` on **`ubuntu-24.04-16core`**, `timeout-minutes: 60`, `permissions: contents: read`.
- Steps:
  1. Checkout (for `workflow_run`, use `ref: ${{ github.event.workflow_run.head_sha }}`).
  2. **30 GB drive**: `sudo scripts/prepare-node-disk.sh --loop-file /mnt/jellyfin-disk.img --size 30G --format --mount-point /mnt/jellyfin-disk`.
     Assert the filesystem is ext4 and the size is ≥ 29 G with `df -BG`.
  3. Install k3s `v1.35.11+k3s1` with `--write-kubeconfig-mode 644 --disable traefik --node-name jellyfin-e2e`.
     Wait for `/readyz` and the node to be Ready. Install Helm v3.22.2.
  4. Build the storage image locally and run `docker save | sudo k3s ctr images import -`. This
     avoids GHCR auth for a private repo. Set `storage.image.tag` to that local tag with
     `pullPolicy: Never`.
  5. `kubectl create ns jellyfin`, then create the `jellyfin-storage` Secret from the `S4_*` env
     (and `TELEDRIVE_API_KEY` if it is set) using `--from-literal`. Never echo.
  6. `helm upgrade --install jf charts/jellyfin-media -n jellyfin -f charts/jellyfin-media/ci/ci-values.yaml`
     `--set localDisk.nodeHostname=jellyfin-e2e --set storage.existingSecret=jellyfin-storage`
     `--set teldrive.server.telegram.appId=$TELEGRAM_APP_ID --set teldrive.server.telegram.appHash=$TELEGRAM_API_HASH`
     `--wait --timeout 15m`.
  7. Verify the mounts. Run these through `kubectl exec`:
     - storage: `/mnt/disk` is ext4 and about 30G; `/mnt/s4` is `fuse.rclone`; `/mnt/media` is `fuse.mergerfs`
     - jellyfin: `/media` is `fuse.mergerfs`
     - `rclone lsf s4:$BUCKET --max-depth 1 | head`. List the count only; S4 entries must also show in `/media`
  8. **Write-routing test**: in the jellyfin container, generate a 10 s test video with
     `/usr/lib/jellyfin-ffmpeg/ffmpeg -f lavfi -i testsrc2=size=640x360:rate=24 -f lavfi -i sine=frequency=440 -t 10 -c:v libx264 -c:a aac`
     into `/media/Movies/CI Sample (2026)/CI Sample (2026).mkv`. Then check two things:
     - It exists on the **host** under `/mnt/jellyfin-disk/media/Movies/...`
     - It is **absent** from S4 (`rclone lsf "s4:$BUCKET/Movies/CI Sample (2026)/"` returns nothing)
  9. Run `scripts/ci/jellyfin-api.sh` for the full §6 flow: wizard, auth, library, scan, direct
     stream, and HLS transcode segment.
  10. Teldrive: the server pod must be Ready and `GET /health/ready` must return 200 from inside the
     cluster. If `TELEDRIVE_API_KEY` is set: `/mnt/teldrive` must be `fuse.rclone`, it must appear in
     the mergerfs branches, and `rclone-teldrive lsd teldrive:` must work. Otherwise emit
     `::warning::TELEDRIVE_API_KEY not set — teldrive branch untested (degraded mode verified)`
     and assert the storage logs say degraded mode.
  11. `helm test jf -n jellyfin`.
  12. **Persistence test**: delete the Jellyfin pod and wait for Ready. The CI movie must still exist
      on the local disk, and the library must still be there (`GET /Library/VirtualFolders`)
      without running the wizard again.
  13. `if: failure()`: collect `kubectl get all,pv,pvc -A`, `describe pod`, logs for every
      container (with `--previous` too), and `dmesg | tail`. Save them under `diag/` and upload as
      an artifact (7-day retention). Before uploading, strip lines that match the secret values.
  14. `if: always()`: `helm uninstall`, `k3s-uninstall.sh`, `umount` and `losetup -d`. This is
      best effort, since the runner is ephemeral.
- Write a `$GITHUB_STEP_SUMMARY` table with PASS, WARN, or FAIL for each check.

---

## 8. Phases and stop points

**Phase 0: Read-only orientation.** Run `git status`, `gh repo view`, and `gh run list -L 5`.
Confirm the secrets probe result above is still valid. You can re-run it with
`gh workflow run secrets-probe.yml`. **STOP**, then report.

**Phase 1: Scaffold.** Create every file in §4. Use real, complete content and no placeholders or
TODO stubs. Run local checks if the tools exist: `shellcheck`, `helm lint`, `helm unittest`,
`helm template | kubeconform`, `sh tests/entrypoint_test.sh`. **STOP**. Show the file tree and
check results, and ask before pushing.

**Phase 2: Push and CI.** Commit with clear messages, then `git push`. Watch with
`gh run watch --exit-status`. If it fails, use `gh run view <id> --log-failed`, fix the root
cause, and push again. Never weaken or skip a test to get green. **STOP** when CI is green.

**Phase 3: E2E.** Run `gh workflow run e2e.yml`, or let `workflow_run` start it. Debug failures from
the diag artifact. The run is done when every check is PASS. The only allowed WARN is the Teldrive
key check. **STOP**. Report the run URL and summary table.

### Definition of done
- [ ] CI green on `main` (lint, unit, chart, image).
- [ ] E2E green on `ubuntu-24.04-16core`: the 30 GB disk mounted, S4 merged, writes land on the
      local disk only, Jellyfin indexes the library and streams it (direct + HLS), data persists
      after the pod restarts, and helm test passes.
- [ ] Teldrive server healthy. Teldrive branch is either verified or explicitly WARN-degraded.
- [ ] README documents: node disk prep, install command, the 30 GB space budget, the Teldrive
      API-key step, and troubleshooting (`fusermount3 -uz`, propagation, degraded mode).
- [ ] No secret values in any log, artifact, or committed file.

## 9. Do not
- Do not run `gh auth refresh`/`login`, or try to read org secrets through the API.
- Do not use runner labels other than those in §2.
- Do not use `randBytes | b64enc`, run mergerfs without `-f`, or use hostPath for the 30 GB drive.
- Do not give the jellyfin container `privileged: true`. Only the storage sidecar needs it.
- Do not create paid cloud resources. Do not force-push `main`. Do not delete or rename existing org repos.
