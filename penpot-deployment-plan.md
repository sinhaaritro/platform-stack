# Penpot Deployment & Backup Plan — Hyperion

> Status: Phase 1 deployed; Phase 2 backup manifests are implemented in Git and awaiting OpenTofu apply, ArgoCD sync, and verification. Target cluster: `hyperion`, shared namespace `development`.
>
> **Phasing:** Phase 1 (Penpot deployment) is live. Phase 2 (backup) manifests are in place; the AWS bucket/SSE apply, Argo sync, and restore/backup verification remain to be run.

## 1. Decisions

| Topic | Decision |
|---|---|
| Namespace | `development` (new shared/common namespace for future apps; declared in Hyperion `system-patches/namespaces.yaml`) |
| Chart | `penpot/penpot` from `https://helm.penpot.app`, version `1.17.0` (app `2.20.0`) |
| URL | `https://penpot.hyperion.aritrosinha.dpdns.org` (Traefik websecure + cert-manager) |
| Auth | Local accounts (registration + password login); no Authentik/OIDC, no SMTP; MCP enabled with key-only auth (no OAuth); telemetry disabled |
| Database | Shared `postgresql-19` in `storage`; `penpot` DB/user created by app init-db job; `fileDataBackend: db` (Penpot 2.20 treats legacy-db as read-only and uses db) |
| Valkey | Shared `valkey` in `storage` (required by Penpot; no separate Redis) |
| Objects storage | SeaweedFS S3 bucket `hyperion-penpot` (`objectsStorage.storageBackend: s3`; `persistence.assets.enabled: false`) |
| Backup | **Phase 2 implemented in manifests (apply/sync/verification pending):** daily, 30-day retention; DB via `pg_dump` + Velero/Kopia; assets via rclone crypt CronJob to `s3://hyperion-app-backups/apps/penpot/assets`; label-scoped; reuse single IAM user; monitoring/alerting included |
| ArgoCD | Add `penpot` to `kubernetes/bootstrap/hyperion/appset-apps-hyperion.yaml` (wave `15`, after `postgresql-19` at wave 13) |

## 1.1 Scope & Accepted Trial Risk

### Phase 1 (now) — Deployment only
Implement:
- Namespace `development` as a shared/common namespace (other future apps will also live here; all Penpot resource names use the `penpot` prefix and app labels to avoid collisions).
- Penpot app chart + init-db + secrets + S3 bucket provisioning + ingress/cert + ArgoCD registration.

Do **not** implement in Phase 1:
- rclone backup CronJob.
- `penpot-db-dump` / backup PVC.
- Velero schedule or restore template.
- AWS app backup bucket `hyperion-app-backups`, IAM policy updates, or AWS encryption config.
- `penpot-rclone` secret or `docs/runbooks/restore-penpot.md`.

**Accepted risk until Phase 2 is applied and verified:** Penpot data has no offsite backup yet. Design data lives in shared PostgreSQL 19 and assets live in single-node `local-path-seaweedfs` storage. Losing the PostgreSQL data or the SeaweedFS node loses the work. Do not put irreplaceable designs in Penpot until the backup jobs and restore drill are verified.

### Phase 2 (next) — Backup
Design confirmed and manifests implemented; OpenTofu apply, ArgoCD sync, and verification pending. All backup content in §§1.2 and 6–8 below is the approved design.

## 1.2 Backup Decisions — Confirmed

> Approved design. **Not yet implemented** — no backup resources exist yet.

| Topic | Confirmed decision |
|---|---|
| **Data in scope** | **Only** PostgreSQL `penpot` database + SeaweedFS bucket `hyperion-penpot`. Everything else is regenerable from IaC/Git: Kubernetes manifests/config, Valkey cache/sessions, SeaweedFS filer metadata and bucket/user config, PostgreSQL server/statefulset/init-db, logs, monitoring data, exporter temp files. Recovery-only secrets are preserved separately: SealedSecrets master key (Ansible Vault), Penpot API secret key, Velero Kopia repository password, rclone crypt password+salt, offline copies. |
| **Schedule** | **Daily.** rclone asset sync and Velero DB dump run in the same backup window (e.g. rclone `21:45 UTC`, Velero `22:00 UTC`). |
| **Retention** | **30 days** for both: Velero TTL `720h`; asset bucket S3 `noncurrent_version_expiration_days = 30`. Old restore points expire after 30 days; live data is untouched. RPO ≈ 24h; no WAL/PITR. |
| **Who backs up DB** | **Velero + Kopia.** `penpot-db-dump` Deployment + PVC `penpot-db-backup` in `development`; pre-backup hook runs `pg_dump`; label-scoped Velero schedule `daily-penpot` copies encrypted dump PVC to existing AWS `s3://hyperion-velero-backups`. |
| **Who backs up assets** | **rclone CronJob.** `penpot-assets-backup` in `development` syncs only SeaweedFS `hyperion-penpot` to AWS S3 bucket `hyperion-app-backups` under `apps/penpot/assets/` through a client-side encrypted rclone `crypt` remote (`penpot-crypt`). Velero does not back up S3 buckets. |
| **Encryption** | **Client-side.** DB dump: Velero/Kopia encryption. Assets: rclone `crypt` encrypts contents and filenames before upload; crypt password+salt stored in a SealedSecret for the CronJob and offline in a password manager/Ansible Vault, separate from the NAS rclone crypt key. Destination S3 bucket also uses SSE-S3 default encryption as defense-in-depth. |
| **Shared namespace & label scoping** | `development` remains shared. All Penpot backup resources carry Penpot labels (`app.kubernetes.io/name: penpot`, plus component labels for dump/backup); the Velero schedule is label-scoped so future apps in `development` are not backed up accidentally. Persistent data backup scope remains only Penpot-labeled resources. |
| **IAM** | Reuse the **single existing IAM user**: `sa-musashi` / `velero-backup` (group `backup-operators`), policy `VeleroBackupPolicy` in `tofu/stacks/cloud/aws_kyoto`. Extend policy resources with the asset backup bucket ARNs; one key serves both Velero and rclone. |
| **Monitoring / alerting** | **Included in backup implementation:** alert on backup job failures/staleness, missed Velero schedules, BSL unreachable, and rclone CronJob failure; add to existing monitoring/backup docs. |
| **Restore/verification** | Included: restore procedure + `docs/runbooks/restore-penpot.md`; verify via restore drill. |

### Backup tool boundaries and retention mechanics (Velero + rclone)

- **Velero cannot back up S3 buckets or individual S3 objects.** It backs up Kubernetes API resources and PersistentVolume data (storage snapshots or Kopia filesystem backup). That is why the PostgreSQL `pg_dump` PVC is backed up by Velero, while SeaweedFS bucket `hyperion-penpot` is backed up by rclone.
- **rclone does not back up Kubernetes resources, PVCs, or PostgreSQL.** It only mirrors the configured S3-compatible bucket to the client-side encrypted backup remote.
- **Velero retention is per schedule TTL:** `daily-penpot` = 30 days (`720h`), `daily-obsidian` = 30 days, `daily-security` = 45 days, `ssl-certs` = 60 days. TTL controls how long each backup remains listed/restorable.
- **S3 `noncurrent_version_expiration_days` is different from backup TTL:** it only deletes old hidden versions after an object is overwritten/deleted. Current objects are untouched. The existing 14-day setting on `hyperion-velero-backups` is hidden-version cleanup only, not a 14-day backup lifespan. The asset backup bucket uses 30-day noncurrent-version cleanup to match the agreed 30-day retention. Optionally align `hyperion-velero-backups` to 30 days for consistency; not required for restore availability.
- **Split destinations are intentional:** existing `hyperion-velero-backups` receives Velero/Kopia DB dumps (Penpot schedule TTL 30 days); `hyperion-app-backups` receives rclone-crypt assets under `apps/penpot/assets/` with its own 30-day noncurrent-version lifecycle. Both use the single existing `sa-musashi` / `velero-backup` IAM user with policy extended for the app bucket.

### Bucket model (multi-app / multi-cluster)

| Scope | Bucket | Contents |
|---|---|---|
| NAS user data (existing) | `atlas-homelab` | NAS-owned rclone crypt backups (Obsidian, Immich, etc.); not Kubernetes-managed. |
| Cluster Velero/Kopia | `<cluster>-velero-backups` (Hyperion: `hyperion-velero-backups`) | All Velero/Kopia backups for that cluster: K8s resources, PVCs, DB dump PVCs, service-layer schedules. Retention is per Velero schedule TTL. |
| Cluster app object backups | `<cluster>-app-backups` (Hyperion: `hyperion-app-backups`) | rclone crypt app assets; one prefix per app, e.g. `apps/penpot/assets/`, `apps/<future-app>/assets/`. Each app has its own crypt password/salt; no per-app bucket. |
| Cluster observability (future) | `<cluster>-observability-backups` | Logs/metrics/traces exports, prefixes per signal (Loki/Mimir/Tempo). Deferred until needed. |

All buckets in this account use the same region (`ap-southeast-1`), IAM user/key (`sa-musashi`), account, versioning, block-public-access, and SSE-S3; lifecycle/retention differs per bucket and Velero TTL is per schedule. A future cluster gets its own `<cluster>-velero-backups` and, if it has object-backed apps, `<cluster>-app-backups`.

## 2. Application Catalog — `kubernetes/apps/services/penpot/`

### `base/` (Phase 1)
- `kustomization.yaml` — Kustomize `helmCharts` entry using `valuesFile: values.yaml`, release name `penpot`, namespace `development`.
- `values.yaml` — generic contract only (no real cluster values/secrets):
  - `config.publicUri` placeholder (needs HTTPS)
  - flags: `enable-registration enable-login-with-password disable-email-verification enable-mcp enable-access-tokens` (MCP key-only; no OAuth)
  - `config.telemetryEnabled: false`
  - `config.fileDataBackend: db` (PostgreSQL-backed design data; Penpot 2.20 treats legacy-db as read-only fallback; not `storage`)
  - `config.objectsStorage.storageBackend: s3`, with S3 bucket/region/endpoint placeholders and existing-secret key references
  - `config.existingSecret: penpot-secrets` (`apiSecretKey` key), `config.postgresql.existingSecret: penpot-db-credentials`, `config.redis.existingSecret: penpot-secrets`
  - `persistence.assets.enabled: false` (assets live in S3)
  - chart ingress disabled (we write our own Traefik Ingress)
  - resource requests/limits defaults

### `components/init-db/` (Phase 1)
- PreSync Job (wave `-1`) using `postgres:19-alpine`.
- Creates role/database if missing, idempotently:
  - admin password from `postgres-19-admin` (bridged from `storage`)
  - DB user/password/name from `penpot-db-credentials`
  - `PG_HOST=postgresql-19.storage.svc.cluster.local`
- No Postgres extensions required.

### `components/secrets/` (Phase 1, cluster-agnostic bridge)
- `ClusterSecretStore` using `eso-kubernetes-backend` service account in `security`, remote namespace `storage` (PreSync wave `-3`).
- `ExternalSecret` bridging `postgres-19-admin` from `storage` (PreSync wave `-2`).
- `ExternalSecret` bridging the SeaweedFS bucket credentials (e.g. `hyperion-penpot-s3` → `penpot-s3` in `development`).

### `components/backup-assets/` — **Phase 2 implemented**
- CronJob `penpot-assets-backup` in `development`, schedule `45 21 * * *` UTC (before Velero at 22:00 UTC).
- Runs pinned `rclone/rclone:1.76.1` image with config mounted read-only from sealed secret `penpot-rclone` (`rclone.conf`).
- Syncs only `seaweedfs:hyperion-penpot` → client-side encrypted `penpot-crypt:` remote wrapping `aws:hyperion-app-backups/apps/penpot/assets`.
- Args: `sync --max-delete 100 --fast-list`; client-side encryption via rclone `crypt` (contents + filenames), S3 bucket versioning preserves overwritten/deleted versions for 30 days. rclone crypt has no hash overlap, so sync compares size + modtime instead of `--checksum`.
- No local backup PVC for assets; backups go directly to AWS S3.

### `components/backup-db/` — **Phase 2 implemented**
- `penpot-db-dump` Deployment + 1Gi Longhorn PVC `penpot-db-backup`, labeled for Penpot backup selection (`app.kubernetes.io/name: penpot`, `app.kubernetes.io/component: db-backup`).
- Image `postgres:19-alpine`, non-root securityContext, sleep entrypoint.
- Velero pre-backup hook annotation runs:
  `pg_dump -h $DB_HOSTNAME -U $DB_USERNAME -d $DB_DATABASE_NAME -f /backup/penpot-db.sql -c -C -O`
- Loads `DB_USERNAME`/`DB_PASSWORD`/`DB_DATABASE_NAME` from `penpot-db-credentials` and sets `DB_HOSTNAME=postgresql-19.storage.svc.cluster.local`.
- Velero schedule `daily-penpot` (TTL 30 days) backs up the dump PVC with Kopia encryption to `s3://hyperion-velero-backups`.

## 3. Hyperion Cluster Wiring — `kubernetes/clusters/hyperion/penpot/`

### Phase 1 `kustomization.yaml`
- `namespace: development`
- resource: `../../../apps/services/penpot/base`
- components: app `init-db`, app `secrets`, and local `components/config`, `components/secrets`, `components/ingress`.
- Include app `backup-assets` and `backup-db` components for Phase 2 (Hyperion kustomization includes both).

### `components/config/` (Phase 1)
Explicit env patches, per `docs/app_pattern/07-configuration-pattern.md`:
- `PENPOT_PUBLIC_URI=https://penpot.hyperion.aritrosinha.dpdns.org` on backend/frontend/exporter/admin-console as applicable
- `PENPOT_DATABASE_HOST=postgresql-19.storage.svc.cluster.local`, DB name `penpot`, port `5432`
- S3 bucket `hyperion-penpot`, endpoint `http://seaweedfs-s3.storage.svc.cluster.local:8333` (FQDN required by frontend nginx resolver), region `us-east-1`
- flags/telemetry patches where chart env differs

### `components/secrets/` (Phase 1)
All SealedSecrets in `development`:
- `penpot-db-credentials`: `DB_USERNAME`, `DB_PASSWORD`, `DB_DATABASE_NAME`
- `penpot-secrets`: `api-secret-key`, `redis-uri` (pointing at `redis-valkey.storage.svc.cluster.local:6379`, dedicated DB index `/2`; Immich uses `/1`, password from valkey secret)
- **Phase 2 (sealed in `sealed-penpot-rclone.yaml`):** `penpot-rclone`: `rclone.conf` with `[seaweedfs]` source remote, `[aws]` backup remote, and client-side encrypted `[penpot-crypt]` remote wrapping `aws:hyperion-app-backups/apps/penpot/assets` (source bucket creds + AWS backup creds + separate crypt password/salt)
- Because `development` will be shared with future apps, keep all Penpot-owned names (`penpot-*`) and labels (`app.kubernetes.io/name: penpot` where applicable) prefixed distinctly.

### `components/ingress/` (Phase 1)
- Ingress `penpot` in `development`, `ingressClassName: traefik`, entrypoint `websecure`, host `penpot.hyperion.aritrosinha.dpdns.org`, backend service `penpot` port `8080` (chart frontend Service name is `penpot`).
- Certificate `penpot-tls` using ClusterIssuer `letsencrypt-prod-aritrosinha`, `backuplabel.certificate: "true"`.
- Verify WebSocket upgrade and ~350 MB upload path through Traefik.

### Namespace and ArgoCD (Phase 1)
- Add `development` Namespace to `kubernetes/clusters/hyperion/system-patches/namespaces.yaml`.
- Add entry in `kubernetes/bootstrap/hyperion/appset-apps-hyperion.yaml`:
  ```yaml
  - app: penpot
    namespace: development
    serverSideApply: "true"
    replace: "false"
    wave: "15"
    waitFor: "Deployment/penpot-backend,Deployment/penpot-frontend"
  ```

## 4. SeaweedFS Bucket Provisioning (Phase 1)

- Add `kubernetes/clusters/hyperion/seaweedfs/components/penpot-bucket/`:
  - `sealed-hyperion-penpot-s3.yaml` (SealedSecret in `storage`, keys `access_key`/`secret_key`).
  - `job.yaml` — PostSync Job `s3-penpot-provision`, copied from the existing bucket template pattern, creates bucket `hyperion-penpot`, S3 user with scoped actions, and bucket isolation.
  - `kustomization.yaml`.
- Register component in `kubernetes/clusters/hyperion/seaweedfs/kustomization.yaml` and add replacement to inject the live SeaweedFS image into `s3-penpot-provision`.
- Credentials are consumed by:
  - Penpot backend via bridged ExternalSecret `penpot-s3` (Phase 1).
  - rclone backup CronJob via `penpot-rclone` config (Phase 2, implemented).

## 5. AWS OpenTofu Changes — `tofu/stacks/cloud/aws_kyoto/` — **Phase 2 implemented (apply pending)**

- `schema.tfvars`:
  - Add S3 bucket entry `app-backups` / `hyperion-app-backups` in `ap-southeast-1`:
    - `versioning = true`
    - `block_public_access = true`
    - `force_destroy = false`
    - `noncurrent_version_expiration_days = 30`
  - Extend `velero-backup-policy` IAM policy resources to include `arn:aws:s3:::hyperion-app-backups` and `.../*`; reuse the existing single IAM user `sa-musashi` (`velero-backup`, group `backup-operators`).
- `main.tf`:
  - Add explicit S3 server-side encryption configuration (SSE-S3 AES256) for all managed buckets as defense-in-depth for client-side encrypted objects.
- Client-side encryption (rclone crypt for assets, Velero/Kopia for DB) is configured in-cluster, not by S3 Tofu settings.
- Run `tofu plan` / apply after review; do not commit generated credential outputs. Reuse the existing backup IAM credential or create a dedicated user only if separate least-privilege IAM is chosen later.

## 6. Backup & Restore Design — **Phase 2, implemented in manifests (apply/sync/verification pending)**

> Implemented in Git; OpenTofu apply, Argo sync, and backup/restore verification still need to be run. Data in scope is only the Penpot database and `hyperion-penpot` asset bucket.

### Where backups will live
| Backup | Location | Managed by / encryption |
|---|---|---|
| Penpot DB dump + labeled Penpot resources | `s3://hyperion-velero-backups` (AWS `ap-southeast-1`) | Velero schedule `daily-penpot`; Kopia client-side encryption |
| Penpot S3 assets (`hyperion-penpot`) | AWS `s3://hyperion-app-backups/apps/penpot/assets` (`ap-southeast-1`) | rclone CronJob; rclone `crypt` client-side encryption (contents + filenames) |
| Live source assets | SeaweedFS bucket `hyperion-penpot` | SeaweedFS (not a backup) |
| Recovery keys/config | SealedSecrets in Git + offline copies: master key, API secret key, Kopia repo password, crypt password+salt | Sealed Secrets / operator |

- **Velero does not invoke rclone and does not back up S3 buckets.** Velero backs up Kubernetes resources and PVC data (the `pg_dump` PVC).
- **rclone is a separate backup path.** It copies S3 objects bucket-to-bucket; it does not manage Kubernetes resources, and Velero does not know about it.
- **rclone restore is also separate.** Phase 2 provides the `penpot-rclone` crypt configuration; the runbook documents a one-off restore Job using it.
  - A documented one-off restore procedure in `docs/runbooks/restore-penpot.md`.
- Existing NAS host rclone restore tooling (`nas-server-rclone-restore.sh`, `/root/.config/rclone/rclone.conf`) is for the NAS `vault:` crypt remote and is **not** reused for Penpot; Penpot's in-cluster CronJob uses its own mounted config at e.g. `/etc/rclone/rclone.conf` with a separate crypt password+salt.

### Velero schedule (Phase 2, implemented)
- Added `kubernetes/clusters/hyperion/velero/components/schedules/penpot/`:
  - `schedule.yaml`: `daily-penpot`, `0 22 * * *` UTC, `includedNamespaces: [development]`, `storageLocation: aws`, `defaultVolumesToFsBackup: true`, TTL `720h` (30 days), `labelSelector: app.kubernetes.io/name: penpot`.
  - `restore.yaml`: restore template mapping `development → restore`, `restorePVs: true`, `existingResourcePolicy: none`.
  - `kustomization.yaml` (schedule only; restore template is manual).
- Added `./components/schedules/penpot` to `kubernetes/clusters/hyperion/velero/kustomization.yaml`.
- Update `docs/backup/ARCHITECTURE.md` and `docs/backup/RUNBOOKS.md` with the new schedule and Penpot restore path.

### Restore procedure (Phase 2 outline)
1. **Database:**
   - List Velero backups for schedule `daily-penpot`; create a namespace-mapped Velero Restore into `restore` with `restorePVs: true`.
   - Mount the restored `penpot-db-backup` PVC in a temporary pod, extract `/backup/penpot-db.sql`.
   - Scale Penpot down in `development`; recreate/clean the `penpot` DB on `postgresql-19`; restore with `psql -U postgres -d penpot -f penpot-db.sql` using admin bridge credentials.
2. **Assets:**
   - Ensure bucket `hyperion-penpot` exists and Penpot S3 user/credentials are valid; scale Penpot workloads to zero and suspend `penpot-assets-backup` during restore.
   - Run a one-off restore Job (or local rclone) using `penpot-rclone` config:
     `rclone sync penpot-crypt: seaweedfs:hyperion-penpot` (through the rclone crypt remote)
   - Verify object counts/checksums; verify bucket access via Penpot credentials.
3. **Start Penpot** and confirm login, design load, image/font/thumbnail retrieval, export, and websocket functionality.
4. **Cleanup** temporary restore namespace/pod and re-enable backup CronJob.

> Consistency note: `pg_dump` and rclone run in the same backup window but are not atomic. Restore both and expect possible orphan/missing asset references; Penpot's garbage collector can clean orphans.

## 7. Validation & Rollout

### Phase 1 — Deployment
1. `python .agent/skills/kubernetes-management/scripts/validate_structure.py .`
2. `inflate_chart.py` / `kustomize build` for `clusters/hyperion/penpot` and `clusters/hyperion/seaweedfs`; assert no `.invalid` placeholders remain.
3. Seal secrets with `kubeseal` (using Hyperion public cert) into `clusters/hyperion/...`; verify no plaintext secrets committed.
4. Sync ArgoCD; watch waves: postgresql-19 already existing → `seaweedfs` bucket job → `penpot` init-db → app deployments.
5. Test login/registration, project creation, file upload/download, image rendering, exporter, HTTPS cert.
6. No backup validation in Phase 1.

### Phase 2 — Backup (manifests implemented; validation pending)
1. Apply AWS OpenTofu changes and confirm bucket/IAM/encryption.
2. Sync `hyperion-penpot` and `hyperion-velero` via ArgoCD; confirm sealed `penpot-rclone`, dump Deployment/PVC, rclone CronJob, and `daily-penpot` schedule are applied.
3. Manually run rclone CronJob and verify encrypted objects in `hyperion-app-backups/apps/penpot/assets/`; manually trigger `pg_dump`/Velero backup and verify.
4. Verify monitoring/alerts for backup job failure, staleness, Velero schedule/BSL health, and rclone CronJob failure.
5. Perform a Penpot restore drill into a non-production namespace/path using the new runbook.

## 8. Files to Change

### Phase 1 — New
- `kubernetes/apps/services/penpot/base/{kustomization.yaml,values.yaml}`
- `kubernetes/apps/services/penpot/components/{init-db,secrets}/...`
- `kubernetes/clusters/hyperion/penpot/{kustomization.yaml,components/...}`
- `kubernetes/clusters/hyperion/seaweedfs/components/penpot-bucket/...`

### Phase 1 — Modified
- `kubernetes/bootstrap/hyperion/appset-apps-hyperion.yaml`
- `kubernetes/clusters/hyperion/system-patches/namespaces.yaml`
- `kubernetes/clusters/hyperion/seaweedfs/kustomization.yaml`

### Phase 2 — Implemented new files
- `kubernetes/apps/services/penpot/components/{backup-assets,backup-db}/...`
- `kubernetes/clusters/hyperion/penpot/components/secrets/sealed-penpot-rclone.yaml`
- `kubernetes/clusters/hyperion/velero/components/schedules/penpot/{kustomization.yaml,schedule.yaml,restore.yaml}`
- `kubernetes/clusters/hyperion/velero/components/alerts/{kustomization.yaml,prometheus-rules.yaml}`
- `docs/runbooks/restore-penpot.md`

### Phase 2 — Implemented modifications
- `kubernetes/clusters/hyperion/penpot/kustomization.yaml`
- `kubernetes/clusters/hyperion/penpot/components/secrets/kustomization.yaml`
- `kubernetes/clusters/hyperion/velero/kustomization.yaml`
- `tofu/stacks/cloud/aws_kyoto/schema.tfvars`
- `tofu/stacks/cloud/aws_kyoto/main.tf`
- `docs/backup/ARCHITECTURE.md`
- `docs/backup/RUNBOOKS.md`
- `docs/backup/MONITORING.md`
- `docs/backup/README.md`

## 9. Assumptions / Open Points

- `fileDataBackend: db` (Penpot 2.20 treats legacy-db as read-only and auto-uses db); design data remains in PostgreSQL 19.
- `development` is a shared/common namespace for future apps; Penpot must keep its resource names/labels namespaced and its Phase 2 backup schedule label-scoped.
- Backup setup manifests are implemented; until OpenTofu apply and Argo sync complete and a restore drill passes, Penpot has no offsite backup and single-node SeaweedFS storage risk remains.
- Phase 2 uses **client-side encryption**: Velero/Kopia for DB dumps; rclone `crypt` for assets (contents + filenames). Destination bucket SSE-S3 is defense-in-depth only. rclone crypt password+salt must be stored in a SealedSecret and an offline password manager; losing it makes backups unreadable.
- App backup bucket is `hyperion-app-backups` with prefix `apps/penpot/assets/`; 30-day noncurrent-version retention is confirmed.
- Monitoring/alerting for backup failures/staleness is included as PrometheusRule manifests in `kubernetes/clusters/hyperion/velero/components/alerts/`; Hyperion's Mimir ruler currently has a pre-existing S3 signature error when syncing rules, so rule evaluation/notification wiring still needs to be resolved before alerts fire.
- Only the `aritrosinha` hostname is configured initially; add `strawslabs` ingress/cert later if public exposure is needed.
- SeaweedFS in Hyperion uses single-node `local-path-seaweedfs` storage; the rclone app backup is the offsite protection for `hyperion-penpot`, not replication.
- rclone crypt recovery material (plaintext password + salt) must be moved off this host into a password manager / Ansible Vault; a copy was written to `/tmp/opencode/penpot-rclone-crypt-recovery.txt` during implementation.
