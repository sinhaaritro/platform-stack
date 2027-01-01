# Penpot Restore Runbook

**Use case:** disaster recovery, database corruption/deletion, asset loss, or full cluster rebuild.

Penpot has two independent backup halves and both must be restored from the same backup window:

| Piece | Backup location | Backup tool | Restore tool |
|---|---|---|---|
| PostgreSQL `penpot` DB | `s3://hyperion-velero-backups` (PVC `penpot-db-backup` in backup `daily-penpot`) | Velero + Kopia, `pg_dump` pre-hook | Velero restore + `psql` |
| SeaweedFS assets (`hyperion-penpot`) | `s3://hyperion-app-backups/apps/penpot/assets/` | rclone CronJob `penpot-assets-backup`, rclone `crypt` | one-off rclone Job using `penpot-rclone` |

> **Consistency:** both halves run daily (assets 21:45 UTC, Velero 22:00 UTC) but are not atomic. Restore both from the same backup window and expect a few orphan/missing asset references; Penpot's garbage collector cleans orphans.

> **Recovery key:** asset restore requires the `rclone.conf` crypt password/salt. It is in sealed secret `penpot-rclone`; you can recover it offline with the Ansible Vault-escrowed SealedSecrets master key (`kubeseal --recovery-unseal --recovery-private-key master.secret.yaml`), or keep an optional separate offline copy. Losing both the SealedSecret path and master key makes the asset backup unreadable.

---

## Prerequisites

> **Postgres version note:** PostgreSQL pod/service names are version-specific. Discover them before starting and substitute them in the commands below:
> ```bash
> PG_SVC=$(kubectl -n storage get svc -o name | sed 's#service/##' | grep -E '^postgresql-[0-9]+$' | head -1)
> PG_POD=$(kubectl -n storage get pods -o name | sed 's#pod/##' | grep -E '^postgresql-[0-9]+-[0-9]+$' | head -1)
> PG_VERSION=${PG_SVC#postgresql-}
> echo "svc=$PG_SVC pod=$PG_POD version=$PG_VERSION"
> ```

> **Maintenance/pause check first:** Penpot has no maintenance component. Before Step 2.3, scale its deployments (`penpot-backend`, `penpot-frontend`, `penpot-exporter`, `penpot-admin-console`, `penpot-mcp`) to 0, suspend the `penpot-assets-backup` CronJob, and temporarily disable ArgoCD auto-sync for `hyperion-penpot` if enabled. Verify 0 replicas before restoring the DB or assets; re-enable ArgoCD only after verification.

- Cluster is running with ArgoCD, PostgreSQL 19 (`storage`), and SeaweedFS S3 (`storage`) available.
- Velero is healthy and its AWS BSL is Available:
  ```bash
  kubectl get deploy velero -n backup
  kubectl get bsl aws -n backup
  ```
- `penpot-rclone` and `penpot-db-credentials` exist/decrypt in `development`.
- `restore` namespace does not exist or is empty: `kubectl get ns restore`.

---

## 1. Find the backup

```bash
kubectl get backups.velero.io -n backup \
  -l velero.io/schedule-name=daily-penpot \
  -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,START:.status.startTimestamp' --no-headers | sort -k3

LATEST_BACKUP=$(kubectl get backups.velero.io -n backup \
  -l velero.io/schedule-name=daily-penpot \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | tail -1)
echo "$LATEST_BACKUP"

kubectl get backup "$LATEST_BACKUP" -n backup \
  -o jsonpath='{.status.phase}{"\n"}{.spec.includedNamespaces}{"\n"}'
```

Continue only when the backup phase is `Completed` and it includes `development`.

---

## 2. Restore the database dump

### 2.1 Restore the Velero backup into `restore`

The `restore.yaml` in Git is a template; it is not applied by ArgoCD.

```bash
kubectl create namespace restore

sed "s/BACKUP_NAME/$LATEST_BACKUP/" \
  kubernetes/clusters/hyperion/velero/components/schedules/penpot/restore.yaml \
  | kubectl apply -f -

kubectl -n backup wait --for=jsonpath='{.status.phase}'=Completed restore/penpot-restore --timeout=30m
kubectl get restore penpot-restore -n backup -o jsonpath='{.status.phase}{"\n"}'
```

The restored `penpot-db-backup` PVC is now in `restore`.

### 2.2 Mount the dump and verify it

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: penpot-db-restore
  namespace: restore
spec:
  restartPolicy: Never
  containers:
    - name: psql
      image: postgres:19-alpine  # update to postgres:${PG_VERSION}-alpine if the cluster uses another major version
      command: ["sleep", "3600"]
      volumeMounts:
        - name: backup
          mountPath: /backup
  volumes:
    - name: backup
      persistentVolumeClaim:
        claimName: penpot-db-backup
EOF

kubectl wait pod/penpot-db-restore -n restore --for=condition=Ready --timeout=120s
kubectl exec -n restore penpot-db-restore -- ls -lh /backup/penpot-db.sql
kubectl exec -n restore penpot-db-restore -- head -20 /backup/penpot-db.sql
```

### 2.3 Stop Penpot and restore PostgreSQL

Stop all Penpot workloads so nothing writes during the DB restore and suspend the asset job:

```bash
kubectl -n development scale deploy \
  penpot-backend penpot-frontend penpot-exporter penpot-admin-console penpot-mcp \
  --replicas=0
kubectl -n development patch cronjob penpot-assets-backup \
  -p '{"spec":{"suspend":true}}'
```

> If ArgoCD auto-sync/self-heal is enabled, temporarily disable auto-sync for `hyperion-penpot` while restoring, then re-enable it after verification.

Load the PostgreSQL admin credentials and terminate remaining connections:

```bash
ADMIN_USER=$(kubectl -n development get secret penpot-postgres-admin -o jsonpath='{.data.POSTGRES_USER}' | base64 -d)
ADMIN_PW=$(kubectl -n development get secret penpot-postgres-admin -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)
PENPOT_DB_USER=$(kubectl -n development get secret penpot-db-credentials -o jsonpath='{.data.DB_USERNAME}' | base64 -d)

kubectl exec -n storage "$PG_POD" -- \
  env PGPASSWORD="$ADMIN_PW" psql -U "$ADMIN_USER" -d postgres -v ON_ERROR_STOP=1 \
  -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'penpot' AND pid <> pg_backend_pid();"
```

The dump was created with `pg_dump -c -C -O` (clean, create database, no owner). Run it against the maintenance database; it drops and recreates `penpot` and reconnects:

```bash
kubectl exec -n restore penpot-db-restore -- cat /backup/penpot-db.sql | \
  kubectl exec -i -n storage "$PG_POD" -- \
    env PGPASSWORD="$ADMIN_PW" psql -U "$ADMIN_USER" -d postgres -v ON_ERROR_STOP=1
```

Restore object ownership to the Penpot role and verify the schema. The dump contains the `public`, `drizzle`, and `nitrate` schemas (admin-console uses `nitrate`), so reassign all non-system schemas and their objects. Note: `REASSIGN OWNED BY postgres` fails because Postgres owns system/extension objects.

```bash
kubectl exec -n storage "$PG_POD" -- \
  env PGPASSWORD="$ADMIN_PW" psql -U "$ADMIN_USER" -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER DATABASE penpot OWNER TO \"$PENPOT_DB_USER\";"

kubectl exec -i -n storage "$PG_POD" -- \
  env PGPASSWORD="$ADMIN_PW" psql -U "$ADMIN_USER" -d penpot -v ON_ERROR_STOP=1 <<SQL
ALTER SCHEMA public OWNER TO "$PENPOT_DB_USER";
ALTER SCHEMA drizzle OWNER TO "$PENPOT_DB_USER";
ALTER SCHEMA nitrate OWNER TO "$PENPOT_DB_USER";
SELECT format('ALTER TABLE %I.%I OWNER TO %I;', schemaname, tablename, '$PENPOT_DB_USER')
FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND tableowner = '$ADMIN_USER' \gexec
SELECT format('ALTER SEQUENCE %I.%I OWNER TO %I;', schemaname, sequencename, '$PENPOT_DB_USER')
FROM pg_sequences WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND sequenceowner = '$ADMIN_USER' \gexec
SELECT format('ALTER VIEW %I.%I OWNER TO %I;', schemaname, viewname, '$PENPOT_DB_USER')
FROM pg_views WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND viewowner = '$ADMIN_USER' \gexec
SELECT format('ALTER MATERIALIZED VIEW %I.%I OWNER TO %I;', schemaname, matviewname, '$PENPOT_DB_USER')
FROM pg_matviews WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND matviewowner = '$ADMIN_USER' \gexec
SELECT format('ALTER FUNCTION %I.%I(%s) OWNER TO %I;', n.nspname, p.proname, pg_get_function_identity_arguments(p.oid), '$PENPOT_DB_USER')
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND pg_get_userbyid(p.proowner) = '$ADMIN_USER' \gexec
SQL

kubectl exec -n storage "$PG_POD" -- \
  env PGPASSWORD="$ADMIN_PW" psql -U "$ADMIN_USER" -d penpot -c '\dn'
kubectl exec -n storage "$PG_POD" -- \
  env PGPASSWORD="$ADMIN_PW" psql -U "$ADMIN_USER" -d penpot \
  -c "SELECT schemaname, tableowner, count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') GROUP BY 1,2 ORDER BY 1,2;"
```

---

## 3. Restore assets from `hyperion-app-backups`

Keep Penpot workloads at 0 replicas and keep `penpot-assets-backup` suspended while restoring.

```bash
kubectl -n development get secret penpot-rclone
# The target bucket must exist (provisioned by ArgoCD seaweedfs app):
#   bucket: hyperion-penpot
```

Run a one-off restore Job using the same `penpot-rclone` secret:

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: penpot-assets-restore
  namespace: development
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: rclone
          image: rclone/rclone:1.76.1
          args:
            - sync
            - --config
            - /etc/rclone/rclone.conf
            - --max-delete
            - "100"
            - --fast-list
            - --log-level
            - INFO
            - "penpot-crypt:"
            - seaweedfs:hyperion-penpot
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          env:
            - name: HOME
              value: /tmp
            - name: XDG_CACHE_HOME
              value: /tmp/.cache
          volumeMounts:
            - name: rclone-config
              mountPath: /etc/rclone
              readOnly: true
            - name: tmp
              mountPath: /tmp
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: "1"
              memory: 512Mi
      volumes:
        - name: rclone-config
          secret:
            secretName: penpot-rclone
            defaultMode: 0444
            items:
              - key: rclone.conf
                path: rclone.conf
        - name: tmp
          emptyDir:
            sizeLimit: 256Mi
EOF

kubectl wait job/penpot-assets-restore -n development --for=condition=Complete --timeout=2h
kubectl logs -n development job/penpot-assets-restore
```

Verify a sample/object count if needed by running the same Job pattern with `rclone lsf` or `rclone size` against `seaweedfs:hyperion-penpot`. Keep the asset CronJob suspended until verification is complete so it cannot delete backup objects if the source bucket is incomplete.

---

## 4. Start Penpot and verify

```bash
kubectl -n development scale deploy \
  penpot-backend penpot-frontend penpot-exporter penpot-admin-console penpot-mcp \
  --replicas=1

# Re-enable ArgoCD auto-sync if it was disabled, or sync hyperion-penpot.
kubectl -n development patch cronjob penpot-assets-backup \
  -p '{"spec":{"suspend":false}}'
kubectl -n development rollout status deploy/penpot-backend deploy/penpot-frontend deploy/penpot-exporter
```

Verify:
1. Log in to `https://penpot-hyperion.aritrosinha.dpdns.org`.
2. Open the restored projects/files; confirm pages, layers, and saved history load.
3. Load images, fonts, thumbnails, and downloaded/exported files (asset round-trip through SeaweedFS S3).
4. Confirm MCP plugin connects if used.
5. Check Velero: `kubectl get schedules -n backup` includes `daily-penpot`; next backup should contain a fresh `penpot-db.sql`.
6. Check the rclone CronJob next run or trigger one manually:
   `kubectl -n development create job --from=cronjob/penpot-assets-backup penpot-assets-backup-manual`
   and confirm it succeeds; delete the manual job afterward.

---

## 5. Cleanup

```bash
kubectl delete job penpot-assets-restore -n development --ignore-not-found
kubectl delete pod penpot-db-restore -n restore --ignore-not-found
kubectl delete restore penpot-restore -n backup --ignore-not-found
kubectl delete namespace restore --ignore-not-found
```

---

## Related Documentation

| Document | Relationship |
|---|---|
| [Backup Architecture](../backup/ARCHITECTURE.md) | Velero/rclone architecture and schedules |
| [Restore Runbooks](../backup/RUNBOOKS.md) | Generic restore templates A–E |
| [Backup Monitoring](../backup/MONITORING.md) | Backup alerting and restore drill rotation |
| [Penpot Deployment Plan](../../penpot-deployment-plan.md) | Penpot deployment and Phase 2 backup decisions |
