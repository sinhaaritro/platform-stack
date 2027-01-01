# Backup Architecture

> **Scope:** This document describes the technical architecture of the backup system — how Velero, rclone, and IaC work together to protect each storage tier. For the strategy overview, see [README.md](./README.md). For restore procedures, see [RUNBOOKS.md](./RUNBOOKS.md).

---

## Velero — Tier 2: K8s State & Longhorn PVCs

### How Velero Works in This Stack

Velero is the primary backup tool for Kubernetes-managed data. It backs up both **K8s resource manifests** (Deployments, Secrets, ConfigMaps) and **Longhorn PVC data** (via file-system-level backup using Kopia).

```mermaid
---
config:
  theme: redux
  look: neo
  layout: elk
---
flowchart LR
  subgraph Diagram["Velero Backup Flow"]
    Schedule["Velero Schedule\n(cron)"] --> Backup["Velero Backup\n(per namespace)"]
    Backup -->|"1. Snapshots\nK8s resources"| Resources["K8s API\n(resources JSON)"]
    Backup -->|"2. Runs hooks"| Hook["Pre-backup Hook\n(e.g., pg_dump)"]
    Hook --> PVC["Longhorn PVC\n(now contains DB dump)"]
    Backup -->|"3. fs-backup\n(Kopia)"| PVC
    PVC -->|"Encrypted\nKopia repo"| BSL["Backup Storage\nLocation (S3)"]
    BSL --> SWFS["B: SeaweedFS\n(local)"]
    BSL --> AWS["C: AWS S3\n(offsite)"]
  end

  style Schedule fill:#E1BEE7
  style Backup fill:#BBDEFB
  style Hook fill:#FFE0B2
  style PVC fill:#FFF9C4
  style SWFS fill:#C8E6C9
  style AWS fill:#BBDEFB
  style Diagram fill:transparent
```

### Global Opt-Out / Per-Schedule Opt-In

Velero is configured with **volume backup disabled globally**. Each schedule explicitly enables it:

```yaml
# Global default (values.yaml)
configuration:
  defaultVolumesToFsBackup: false   # Opt-Out globally

# Per-schedule override (schedule.yaml)
spec:
  template:
    defaultVolumesToFsBackup: true  # Opt-In for this schedule
```

**Why this pattern?** Not all namespaces contain data worth backing up at the PVC level. K8s resources are always captured (from Git/ArgoCD anyway), but PVC data backup is expensive and should only happen for stateful apps that need it.

### Backup Storage Locations (BSL)

| BSL Name | Provider | Destination | Role | Status |
|---|---|---|---|---|
| `default` | SeaweedFS (S3-compatible) | `velero` bucket on `seaweedfs-s3.storage.svc:8333` | **B** — Local fast backup | 🔜 Planned (configured, not targeted by schedules yet) |
| `aws` | AWS S3 | `hyperion-velero-backups` in `ap-southeast-1` | **C** — Cloud offsite | ✅ Active |

**Current state:** All schedules target `storageLocation: aws` only. The SeaweedFS BSL is configured and ready but not yet used by any schedule.

**Target state:** Schedules will write to **both** BSLs — SeaweedFS for fast local restore, AWS for disaster recovery. The SeaweedFS BSL provides the "B" in ABC.

### S3 Tier Selection (Per-Cluster)

AWS S3 storage tier is chosen **per cluster** based on importance, not as a blanket policy:

| Cluster Importance | S3 Tier | $/GB/month | Restore Latency | Use When |
|---|---|---|---|---|
| Critical | S3 Standard | ~$0.025 | Milliseconds | Cluster hosts irreplaceable data or auth services |
| Important | Glacier Instant Retrieval | ~$0.005 | Milliseconds | Cluster data is important but rarely restored |
| Standard | Glacier Flexible Retrieval | ~$0.004 | 3-5 hours | Lower-priority clusters, cost optimization |
| Archive | Glacier Deep Archive | ~$0.001 | 12 hours | Long-term compliance retention only |

> **⚠️ RTO Impact:** If a cluster uses Glacier Flexible or Deep Archive, the Glacier retrieval time **adds** to the RTO. A 12-hour RTO is not achievable with Glacier Deep Archive unless data is pre-warmed.

### Encryption at Rest

All Velero backup repositories are encrypted using Kopia's built-in encryption. The repository password is stored as a SealedSecret:

```yaml
# Sealed in Git, decrypted at runtime by the SealedSecret controller
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: velero-repo-credentials
  namespace: backup
spec:
  encryptedData:
    repository-password: AgB6tp/...  # Encrypted
```

### Pre-Backup Hook Patterns

Two patterns exist for ensuring database consistency before Velero snapshots a PVC:

#### Pattern 1: Inline Annotation Hook

Velero executes a command inside the app container before snapshotting its PVC. Used when the app container has the necessary tools (e.g., `pg_dump`).

```yaml
# Deployment patch — adds hook annotation
metadata:
  annotations:
    pre.hook.backup.velero.io/container: main
    pre.hook.backup.velero.io/command: >-
      ["/bin/sh", "-c",
       "PGPASSWORD=$DB_PASSWORD pg_dump -h $DB_HOSTNAME
        -U $DB_USERNAME -f /data/backups/<APP>-db.sql
        -c -C -O $DB_DATABASE_NAME"]
```

**When to use:** The app container has the DB client tools. The dump file is written to the same PVC that Velero backs up.

#### Pattern 2: Separate CronJob + PVC

A dedicated CronJob runs the DB dump to a separate PVC. Velero then backs up that PVC. Used when the app container doesn't have the right tools, or when the dump needs to happen in a different namespace.

```yaml
# CronJob — runs BEFORE the Velero schedule
spec:
  schedule: "0 20 * * *"   # 30-60 min before Velero
  jobTemplate:
    spec:
      template:
        spec:
          containers:
            - name: pg-dump
              image: postgres:14-alpine
              command: ["/bin/sh", "-c", "pg_dump ... -f /backup/<APP>-db.sql"]
              volumeMounts:
                - name: backup-volume
                  mountPath: /backup
          volumes:
            - name: backup-volume
              persistentVolumeClaim:
                claimName: <APP>-db-backup   # Dedicated backup PVC
```

**When to use:** The app container lacks DB tools, or the DB is shared (e.g., a centralized PostgreSQL instance serving multiple apps).

### Current Backup Schedules

All schedules use a staggered daily window to avoid I/O contention:

| Schedule Name | Cron (UTC) | IST Equivalent | Namespace | Label Selector | PVC Backup | Retention |
|---|---|---|---|---|---|---|
| `daily-security` | `0 21 * * *` | 02:30 AM | `security` | None (full namespace) | ✅ fs-backup | 45 days |
| `daily-obsidian` | `30 21 * * *` | 03:00 AM | `personal` | `app: obsidian` | ✅ fs-backup | 30 days |
| `ssl-certs` | `30 21 * * 6` | 03:00 AM (Sun) | `*` (all) | `backuplabel.certificate: "true"` | ❌ Resources only | 60 days |
| `daily-penpot` | `0 22 * * *` | 03:30 AM | `development` | `app.kubernetes.io/name: penpot` | ✅ fs-backup (DB dump PVC) | 30 days |

> **Not every app uses Velero.** Immich provides its own in-app DB dump and stores all data on the NAS, so it has **no** Velero schedule. See [Immich — NAS-Owned Backup](./README.md#immich--nas-owned-backup-no-velero) and [`docs/runbooks/restore-immich.md`](../runbooks/restore-immich.md).

> **Adding a new schedule:** Create a new Kustomize component under `velero/components/schedules/<app-name>/` with a `schedule.yaml` and `restore.yaml`. Add the component to the cluster overlay's `kustomization.yaml`.

### Deleting Backups

> **Gotcha:** `kubectl delete backups.velero.io <name>` does **not** permanently delete a backup — it only removes the CR. The S3 data remains and Velero's backup-sync recreates the CR from object storage within ~2 minutes.

To permanently delete a backup (S3 data + CR), use a `DeleteBackupRequest` (equivalent to `velero delete backup <name> --confirm`):
```bash
cat <<EOF | kubectl apply -f -
apiVersion: velero.io/v1
kind: DeleteBackupRequest
metadata:
  name: dbr-<backup-name>
  namespace: backup
spec:
  backupName: <backup-name>
EOF
```
The request auto-removes when done; the backup CR will not resurrect afterwards.

---

## rclone — Tier 4: NFS User Data

> **Status (2026-11-19):** 🟢 Active on the NAS. Tier-4 user data (Immich, Obsidian) is backed up by the NAS-owned `nas_server` rclone timer. Kubernetes is not in the data path.

### Why Per-App rclone (Not Whole-NFS)

User data on NFS serves multiple apps with different criticality levels:

| App | NFS Data | Criticality | Backup Need |
|---|---|---|---|
| Photo manager (e.g., Immich) | Photos, videos + `backups/` DB dumps | 🔴 Critical (irreplaceable) | NAS-owned; offsite rclone daily (03:00 IST / 21:30 UTC), new uploads `GLACIER_IR` |
| Media server (e.g., Jellyfin) | Movies, TV shows | 🟢 Low (re-downloadable) | None or weekly |
| Notes app (e.g., Obsidian) | Markdown vaults | 🟠 High | Daily, many versions |
| Download client | Torrents | 🟢 Low (re-downloadable) | None |

Backing up the *entire* NFS share treats all data equally — wasting cloud storage on re-downloadable movies while under-protecting irreplaceable photos. Per-app rclone solves this.

### Target Architecture (NAS-owned)

Offsite backups run on the NAS/Proxmox host (`atlas`), not in Kubernetes. The `nas_server` Ansible role installs:

- `/usr/local/sbin/nas-server-rclone-backup.sh` and per-job systemd timers (`nas-server-rclone-<job>.timer`)
- `/usr/local/sbin/nas-server-rclone-restore.sh` (thaw → poll → copy → verify)
- `/root/.config/rclone/rclone.conf` with the `[aws]` S3 and `[vault]` crypt remotes

Per-job policy (source, target, mode, schedule, storage class, excludes) comes from `topology.nodes.<node>.storage.backup.rclone.jobs`. The NAS is the single owner; do not run an in-cluster CronJob.

> **Immich:** media and the in-app DB dumps live on the NAS. Offsite is NAS-owned rclone; the DB is restored through Immich's maintenance UI. See [`docs/runbooks/restore-immich.md`](../runbooks/restore-immich.md).

### In-Cluster App Object Backups (rclone CronJob — Penpot)

In-cluster apps with object-storage data (not Kubernetes PVCs) use a separate rclone CronJob instead of Velero. Penpot is the first app:

- Source: SeaweedFS S3 bucket `hyperion-penpot` (`seaweedfs-s3.storage.svc.cluster.local:8333`).
- Destination: AWS S3 `s3://hyperion-app-backups/apps/penpot/assets/` — a client-side `rclone crypt` remote (`penpot-crypt`, contents + filenames encrypted).
- Job: `penpot-assets-backup` CronJob in `development`, daily at `21:45 UTC` (before the `22:00 UTC` Velero `daily-penpot` backup).
- Config: SealedSecret `penpot-rclone` (`rclone.conf`) with SeaweedFS source credentials, AWS backup credentials (shared `sa-musashi` IAM user), and a Penpot-specific crypt password/salt.
- Retention: S3 bucket versioning + `noncurrent_version_expiration_days = 30`; `--max-delete 100` guard in the sync. rclone crypt exposes no hashes, so sync uses size + modtime rather than `--checksum`.
- Penpot's PostgreSQL dump is **not** in this bucket — it is backed up by Velero/Kopia to `hyperion-velero-backups` via the `penpot-db-dump` pre-backup hook.
- Restore: one-off rclone Job using the same `penpot-rclone` secret — see [`docs/runbooks/restore-penpot.md`](../runbooks/restore-penpot.md).

> Other apps add a prefix under `apps/<app>/assets/` and their own crypt password/salt; they do not get a new bucket. Future clusters get their own `<cluster>-velero-backups` and `<cluster>-app-backups` buckets; observability exports (logs/metrics/traces) will use a separate `<cluster>-observability-backups` bucket later.

---

## IaC & Observability — Tiers 1 & 3

### Tier 1: Proxmox VMs — IaC Is the Backup

VMs are **never** backed up as disk images. The recovery path is:

```
Git Repository
    └── OpenTofu → Provision VMs on Proxmox
          └── Ansible → Configure OS, install packages, join K8s
                └── kubeadm → Bootstrap Kubernetes cluster
                      └── ArgoCD → Deploy all applications from Git
                            └── Velero → Restore app data from S3
```

**What this means:**
-   The Git repository is the ultimate source of truth.
-   A complete server loss (fire, theft) is recoverable: buy new hardware → run Tofu/Ansible → restore data from AWS S3.
-   VM images are large (10-50GB each) and change frequently. Backing them up would be expensive and redundant given the IaC approach.

### Tier 3: SeaweedFS Observability — Not Backed Up

SeaweedFS stores logs (Loki) and metrics (Mimir). This data is:

-   **Ephemeral** — governed by retention policies (30-365 days depending on tenant).
-   **Replayable** — log collectors (Alloy) re-ingest from application stdout. Metrics are re-scraped by Prometheus.
-   **Non-critical** — losing historical logs/metrics is inconvenient but not catastrophic.

If SeaweedFS data is lost, the observability stack simply starts fresh. Historical data is gone, but current data begins accumulating immediately.

---

## Related Documentation

| Document | Relationship |
|---|---|
| [README.md](./README.md) | Backup overview, ABC strategy, RPO/RTO, coverage matrix |
| [RUNBOOKS.md](./RUNBOOKS.md) | Generic restore procedures for all workload types |
| [MONITORING.md](./MONITORING.md) | Backup verification, alerting, dashboards |
| [CAPACITY_PLANNING.md](./CAPACITY_PLANNING.md) | Backup size estimation, AWS S3 cost model |
