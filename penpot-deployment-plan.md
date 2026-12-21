# Penpot Deployment & Backup Plan — Hyperion

> Status: Draft for implementation. Target cluster: `hyperion`, new namespace `development`.
>
> **Phasing:** Phase 1 deploys Penpot only. **Backup is deliberately deferred to Phase 2**, to be implemented only if Penpot is kept. The backup design is preserved below for later activation.

## 1. Decisions

| Topic | Decision |
|---|---|
| Namespace | `development` (new shared/common namespace for future apps; declared in Hyperion `system-patches/namespaces.yaml`) |
| Chart | `penpot/penpot` from `https://helm.penpot.app`, version `1.17.0` (app `2.20.0`) |
| URL | `https://penpot.hyperion.aritrosinha.dpdns.org` (Traefik websecure + cert-manager) |
| Auth | Local accounts (registration + password login); no Authentik/OIDC, no SMTP, MCP disabled, telemetry disabled |
| Database | Shared `postgresql-19` in `storage`; `penpot` DB/user created by app init-db job; `fileDataBackend: legacy-db` |
| Valkey | Shared `valkey` in `storage` (required by Penpot; no separate Redis) |
| Objects storage | SeaweedFS S3 bucket `hyperion-penpot` (`objectsStorage.storageBackend: s3`; `persistence.assets.enabled: false`) |
| Backup | **Deferred to Phase 2** — assets via rclone CronJob → AWS S3 `hyperion-penpot-backups`; DB via `pg_dump` + Velero schedule |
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
- AWS backup bucket `hyperion-penpot-backups`, IAM policy updates, or AWS encryption config.
- `penpot-rclone` secret or `docs/runbooks/restore-penpot.md`.

**Accepted risk while backup is deferred:** Penpot data has no offsite backup. Design data lives in shared PostgreSQL 19 and assets live in single-node `local-path-seaweedfs` storage. Losing the PostgreSQL data or the SeaweedFS node loses the work. Treat Phase 1 as a trial; do not put irreplaceable designs in Penpot until Phase 2 backup is enabled.

### Phase 2 (later, conditional) — Backup
Implement only if Penpot is deemed worth keeping. All backup content in §§6–8 below is the reference design for that phase.

## 2. Application Catalog — `kubernetes/apps/services/penpot/`

### `base/` (Phase 1)
- `kustomization.yaml` — Kustomize `helmCharts` entry using `valuesFile: values.yaml`, release name `penpot`, namespace `development`.
- `values.yaml` — generic contract only (no real cluster values/secrets):
  - `config.publicUri` placeholder (needs HTTPS)
  - flags: `enable-registration enable-login-with-password disable-email-verification` (no `enable-mcp`)
  - `config.telemetryEnabled: false`
  - `config.fileDataBackend: legacy-db` (PostgreSQL-backed design data; not `storage`)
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

### `components/backup-assets/` — **Phase 2, deferred**
- CronJob `penpot-assets-backup` in `development`.
- Runs pinned `rclone/rclone` image with config mounted read-only from sealed secret `penpot-rclone`.
- Schedules daily before Velero (e.g. `15 21 * * *` UTC).
- Syncs only `seaweedfs:hyperion-penpot` → `aws:hyperion-penpot-backups/hyperion-penpot`.
- Uses `--max-delete` guard, `--s3-server-side-encryption AES256`, and `--checksum` where supported; S3 bucket versioning preserves overwritten/deleted versions.
- No local backup PVC for assets; backups go directly to AWS S3.

### `components/backup-db/` — **Phase 2, deferred**
- `penpot-db-dump` Deployment with a small Longhorn PVC `penpot-db-backup`.
- Image `postgres:19-alpine`, non-root securityContext, sleep entrypoint.
- Velero pre-backup hook annotation runs:
  `pg_dump -h postgresql-19.storage.svc.cluster.local -U $DB_USERNAME -d $DB_DATABASE_NAME -f /backup/penpot-db.sql -c -C -O`
- Loads DB credentials from `penpot-db-credentials`.

## 3. Hyperion Cluster Wiring — `kubernetes/clusters/hyperion/penpot/`

### Phase 1 `kustomization.yaml`
- `namespace: development`
- resource: `../../../apps/services/penpot/base`
- components: app `init-db`, app `secrets`, and local `components/config`, `components/secrets`, `components/ingress`.
- Do **not** include app `backup-assets` or app `backup-db` until Phase 2.

### `components/config/` (Phase 1)
Explicit env patches, per `docs/app_pattern/07-configuration-pattern.md`:
- `PENPOT_PUBLIC_URI=https://penpot.hyperion.aritrosinha.dpdns.org` on backend/frontend/exporter/admin-console as applicable
- `PENPOT_DATABASE_HOST=postgresql-19.storage.svc.cluster.local`, DB name `penpot`, port `5432`
- S3 bucket `hyperion-penpot`, endpoint `http://seaweedfs-s3.storage.svc:8333`, region `us-east-1`
- flags/telemetry patches where chart env differs

### `components/secrets/` (Phase 1)
All SealedSecrets in `development`:
- `penpot-db-credentials`: `DB_USERNAME`, `DB_PASSWORD`, `DB_DATABASE_NAME`
- `penpot-secrets`: `api-secret-key`, `redis-uri` (pointing at `redis-valkey.storage.svc.cluster.local:6379`, dedicated DB index `/2`; Immich uses `/1`, password from valkey secret)
- **Phase 2 only:** `penpot-rclone`: `rclone.conf` with `[seaweedfs]` and `[aws]` remotes (source bucket creds + AWS backup creds)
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
  - rclone backup CronJob via `penpot-rclone` config (**Phase 2 only**).

## 5. AWS OpenTofu Changes — `tofu/stacks/cloud/aws_kyoto/` — **Phase 2, deferred**

Do not apply these in Phase 1.

- `schema.tfvars`:
  - Add S3 bucket entry `penpot-assets` / `hyperion-penpot-backups` in `ap-southeast-1`:
    - `versioning = true`
    - `block_public_access = true`
    - `force_destroy = false`
    - `noncurrent_version_expiration_days = 30` (adjustable)
  - Extend `velero-backup-policy` IAM policy resources to include `arn:aws:s3:::hyperion-penpot-backups` and `.../*` (existing `velero-backup` user / `backup-operators` group).
- `main.tf`:
  - Add explicit S3 server-side encryption configuration (SSE-S3 AES256; optionally SSE-KMS) and optionally a bucket policy denying non-TLS access.
- Run `tofu plan` / apply after review; do not commit generated credential outputs. Use existing generated AWS backup credentials in the cluster SealedSecret, or create a dedicated IAM user if least-privilege separation is preferred.

## 6. Backup & Restore Design — **Phase 2, deferred reference**

> Nothing in this section is built in Phase 1. Keep it as the design to activate if Penpot is retained.

### Where backups will live
| Backup | Location | Managed by |
|---|---|---|
| Penpot DB dump + namespace resources | `s3://hyperion-velero-backups` (AWS `ap-southeast-1`) | Velero |
| Penpot S3 assets (`hyperion-penpot`) | `s3://hyperion-penpot-backups/hyperion-penpot/` (AWS `ap-southeast-1`) | rclone CronJob |
| Live source assets | `s3://hyperion-penpot` (in-cluster SeaweedFS) | SeaweedFS |
| Credentials/config | SealedSecrets in Git + offline recovery copy | Sealed Secrets / operator |

- **Velero does not invoke rclone and does not back up S3 buckets.** Velero backs up Kubernetes resources and PVC data (the `pg_dump` PVC).
- **rclone is a separate backup path.** It copies S3 objects bucket-to-bucket; it does not manage Kubernetes resources, and Velero does not know about it.
- **rclone restore is also separate.** There is currently no rclone restore configuration for Penpot; Phase 2 adds:
  - The same `penpot-rclone` configuration (or a one-off restore Job manifest using it) in the runbook.
  - A documented one-off restore procedure in `docs/runbooks/restore-penpot.md`.
- Existing NAS host rclone restore tooling (`nas-server-rclone-restore.sh`, `/root/.config/rclone/rclone.conf`) is for the NAS `vault:` crypt remote and is **not** reused for Penpot; Penpot's in-cluster CronJob uses its own mounted config at e.g. `/etc/rclone/rclone.conf`.

### Velero schedule (Phase 2)
- Add `kubernetes/clusters/hyperion/velero/components/schedules/penpot/`:
  - `schedule.yaml`: schedule daily (e.g. `0 22 * * *` UTC), `includedNamespaces: [development]`, `storageLocation: aws`, `defaultVolumesToFsBackup: true`, TTL e.g. `720h` (30 days) or `1080h` (45 days). Since `development` is shared, scope with `labelSelector` matching Penpot-owned resources/PVCs (`app.kubernetes.io/name: penpot`) rather than backing up every app's data in the namespace; ensure the dump Deployment/PVC carry that label.
  - `restore.yaml`: restore template mapping `development → restore`, `restorePVs: true`, `existingResourcePolicy: none`.
  - `kustomization.yaml`.
- Add `./components/schedules/penpot` to `kubernetes/clusters/hyperion/velero/kustomization.yaml`.
- Update `docs/backup/ARCHITECTURE.md` and `docs/backup/RUNBOOKS.md` with the new schedule and Penpot restore path.

### Restore procedure (Phase 2 outline)
1. **Database:**
   - List Velero backups for schedule `daily-penpot`; create a namespace-mapped Velero Restore into `restore` with `restorePVs: true`.
   - Mount the restored `penpot-db-backup` PVC in a temporary pod, extract `/backup/penpot-db.sql`.
   - Scale Penpot down in `development`; recreate/clean the `penpot` DB on `postgresql-19`; restore with `psql -U postgres -d penpot -f penpot-db.sql` using admin bridge credentials.
2. **Assets:**
   - Ensure bucket `hyperion-penpot` exists and Penpot S3 user/credentials are valid; scale Penpot workloads to zero and suspend `penpot-assets-backup` during restore.
   - Run a one-off restore Job (or local rclone) using `penpot-rclone` config:
     `rclone sync aws:hyperion-penpot-backups/hyperion-penpot seaweedfs:hyperion-penpot --checksum`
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

### Phase 2 — Backup (later)
1. Apply AWS OpenTofu changes and confirm bucket/IAM/encryption.
2. Seal `penpot-rclone`, add backup components to cluster kustomization, add Velero schedule.
3. Manually run rclone CronJob and verify objects/encryption in `hyperion-penpot-backups`; manually trigger `pg_dump`/Velero backup and verify.
4. Perform a Penpot restore drill into a non-production namespace/path using the new runbook.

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

### Phase 2 — Deferred new files
- `kubernetes/apps/services/penpot/components/{backup-assets,backup-db}/...`
- `kubernetes/clusters/hyperion/velero/components/schedules/penpot/{kustomization.yaml,schedule.yaml,restore.yaml}`
- `docs/runbooks/restore-penpot.md`

### Phase 2 — Deferred modifications
- `kubernetes/clusters/hyperion/penpot/kustomization.yaml`
- `kubernetes/clusters/hyperion/penpot/components/secrets/` (add `penpot-rclone`)
- `kubernetes/clusters/hyperion/velero/kustomization.yaml`
- `tofu/stacks/cloud/aws_kyoto/schema.tfvars`
- `tofu/stacks/cloud/aws_kyoto/main.tf`
- `docs/backup/ARCHITECTURE.md`
- `docs/backup/RUNBOOKS.md`

## 9. Assumptions / Open Points

- `fileDataBackend: legacy-db` (chart default PG-backed behavior). Use `db` instead only if desired; both keep design data in PostgreSQL 19.
- `development` is a shared/common namespace for future apps; Penpot must keep its resource names/labels namespaced and its Phase 2 backup schedule label-scoped.
- Backup setup is intentionally **Phase 2**; until activated, Penpot has no offsite backup and single-node SeaweedFS storage risk is accepted for the trial.
- Phase 2 assets backup uses AWS SSE-S3 (AES256) at rest + TLS, not rclone crypt. If client-side encryption is required, wrap the AWS remote in an rclone `crypt` remote and store/recover the crypt password+ salt separately.
- Backup bucket name `hyperion-penpot-backups` and 30-day noncurrent retention are proposed defaults.
- Only the `aritrosinha` hostname is configured initially; add `strawslabs` ingress/cert later if public exposure is needed.
- SeaweedFS in Hyperion uses single-node `local-path-seaweedfs` storage; Phase 2 rclone backup is the offsite protection for `hyperion-penpot`, not replication.
