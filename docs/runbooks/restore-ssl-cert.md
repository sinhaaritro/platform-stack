# SSL Certificates Restore Runbook

**Use Case**: Any scenario — loss, corruption, deletion, or full rebuild of SSL TLS Certificates.

**Behavior**: Restores labeled Certificates and their TLS Secrets **in-place** across all namespaces using `existingResourcePolicy: update`. Cert-manager revalidates the restored keypair (dnsNames match) → stays Ready, **no new LE orders**.

> **CRITICAL — Pause cert-manager first (Step 0)**: The restore is **not** order-independent with respect to cert-manager. If cert-manager is running while the TLS Secrets are missing, it immediately starts **issuing new certificates** (creates `CertificateRequest`/`Order`/`Challenge` and sets `Issuing=True`). Restoring the Secrets afterwards does **not** cancel that in-flight issuance — the Certificate shows `Ready=True` but stays stuck in `Issuing=True` ("still loading" in UIs) until the order completes, and you get avoidable Let's Encrypt orders. **Scale cert-manager to 0 before restoring, then bring it back up only after the restore is `Completed`.**

---

## Step 0 — Pause cert-manager (MANDATORY before restore)

Scale the cert-manager Deployments (`cert-manager`, `cert-manager-cainjector`, `cert-manager-webhook`) to 0 so it cannot race the restore. Do this through GitOps — ArgoCD self-heal will revert a raw `kubectl scale`.

1. Enable the maintenance component for the cluster (e.g. `hyperion`, and any other cluster being restored):

   `kubernetes/clusters/hyperion/cert-manager/kustomization.yaml` — uncomment:
   ```yaml
   - ../../../apps/infrastructure/cert-manager/components/maintenance
   ```
   This applies `apps/infrastructure/cert-manager/components/maintenance/patch-scale-zero.yaml`, setting `replicas: 0` on all three Deployments.

2. Commit, push, and let ArgoCD sync (or `kubectl apply -k kubernetes/clusters/hyperion/cert-manager/`).

3. **Verify cert-manager is actually down before continuing** — do not proceed until both commands show 0 replicas and no pods:
   ```bash
   kubectl -n networking get deploy cert-manager cert-manager-cainjector cert-manager-webhook
   kubectl -n networking get pods -l app.kubernetes.io/instance=cert-manager
   ```

4. **(Optional) Baseline — no certs were issued before the restore.** Confirm no ACME issuance is in flight (expected `0` on a fresh rebuild where Step 0 was done before cert-manager ever ran):
   ```bash
   kubectl get orders.acme.cert-manager.io -A --no-headers | wc -l
   ```
   If the count is non-zero, cert-manager was already issuing before it was paused. Delete the in-flight objects so that, after the restore, cert-manager **adopts the restored keypairs** instead of completing stale orders:
   ```bash
   kubectl delete orders.acme.cert-manager.io -A --all
   kubectl delete certificaterequests.cert-manager.io -A --all
   kubectl delete challenges.acme.cert-manager.io -A --all
   ```

> **Full cluster rebuild — DR ordering**: the uncomment/re-comment of the maintenance component is the whole trick. The full order is:
>
> 1. **Uncomment** the maintenance component in Git **before** the cluster is rebuilt (so cert-manager deploys at 0 replicas in its wave — ArgoCD's `WaitFor=Deployment/cert-manager` still passes at 0/0 replicas and does not block later waves).
> 2. Let ArgoCD install the apps (waves 0 → 15). Velero (wave 2) is up before cert-manager (wave 3), and Velero has **no cert-manager dependency** (AWS BSL uses public TLS, the in-cluster SeaweedFS BSL is plain HTTP, and its creds come from SealedSecrets) — it starts, backs up and restores fine with zero certs present.
> 3. Run the Velero ssl-certs restore (Steps 1–3 below) while cert-manager is still at 0 replicas.
> 4. **Re-comment** the maintenance component (Step 4 below) only after the restore is `Completed`. cert-manager boots, sees the restored keypairs (dnsNames match) → `Ready=True`, **zero new LE orders**.
>
> If you do not enable it before the rebuild, ArgoCD may deploy cert-manager before you can pause it, re-creating the race described above.

---

## Runbook Steps

### 1. Identify Backup Name
Find the latest backup name from the `ssl-certs` schedule:
```bash
LATEST_SSL=$(kubectl get backups.velero.io -n backup -l velero.io/schedule-name=ssl-certs \
  -o jsonpath='{range .items[*]}{.status.startTimestamp}{"  "}{.metadata.name}{"\n"}{end}' | sort | tail -1 | awk '{print $2}')
echo "$LATEST_SSL"
```
> **Do not sort on `.metadata.creationTimestamp`.** After a cluster rebuild Velero syncs the Backup objects *from object storage*, so their `creationTimestamp` is the sync time (all within minutes) and does not reflect the real backup order. Sort on `.status.startTimestamp`, or read the date embedded in the name (e.g. `ssl-certs-20261010213020` = `2026-10-10T21:30:20Z`).

### 2. Restore

**Option A — CLI (no git change needed):**
```bash
velero restore create --from-backup <backup-name> --existing-resource-policy update
```

**Option B — Declarative (via GitOps):**
Do not edit the template; substitute the backup name on the fly:
```bash
sed "s/BACKUP_NAME/$LATEST_SSL/" \
  kubernetes/clusters/hyperion/velero/components/schedules/ssl-cert/restore.yaml \
  | kubectl apply -f -
```

### 3. Verify Restore Completion
Wait for completion instead of polling:
```bash
kubectl -n backup wait --for=jsonpath='{.status.phase}'=Completed restore/ssl-cert-restore --timeout=30m
kubectl get restore ssl-cert-restore -n backup -o jsonpath='{.status.phase}{"\n"}'
```
**Expected**: `Phase: Completed` with no warnings or errors.

To inspect details if PartiallyFailed or Failed:
```bash
kubectl get restore ssl-cert-restore -n backup -o jsonpath='{.status}' | python3 -m json.tool
```

To see the Errors
```bash
kubectl get restore ssl-cert-restore -n backup -o json | python3 -c "import sys,json; d=json.load(sys.stdin); [print(json.dumps(v,indent=2)) for k,v in d.get('status',{}).items() if 'error' in k.lower() or 'warning' in k.lower()]"
kubectl logs -n backup -l app.kubernetes.io/name=velero --tail=50 | grep -i "ssl-cert-restore"
```

### 3a. (Optional) Verify no certs were issued before/after the restore

Run this **after Step 3 shows `Completed`** and **before Step 4 (Resume)**. It confirms the pause held: zero outgoing Let's Encrypt calls were made while cert-manager was down and during the restore.

```bash
kubectl get orders.acme.cert-manager.io -A --no-headers | wc -l
kubectl get certificaterequests.cert-manager.io -A --no-headers | wc -l
kubectl get challenges.acme.cert-manager.io -A --no-headers | wc -l
```
**Expected**: all three are `0`.

If any count is non-zero, issuance was in flight before the pause (or was re-triggered). Delete the in-flight objects so cert-manager adopts the restored keypairs on resume instead of completing stale orders:
```bash
kubectl delete orders.acme.cert-manager.io -A --all
kubectl delete certificaterequests.cert-manager.io -A --all
kubectl delete challenges.acme.cert-manager.io -A --all
```
Re-run the counts and confirm all `0` before continuing to Step 4.

> This is the **pre-resume** check. It will legitimately become non-zero *after* Step 4 for any cert already past its renewal window — see Step 5.

### 4. Resume cert-manager

**Only after Step 3 shows `Completed`**, remove the maintenance patch so cert-manager comes back up and reconciles the restored Secrets:

1. Re-comment the maintenance component in `kubernetes/clusters/hyperion/cert-manager/kustomization.yaml`:
   ```yaml
   # - ../../../apps/infrastructure/cert-manager/components/maintenance
   ```
2. Commit, push, let ArgoCD sync (or `kubectl apply -k kubernetes/clusters/hyperion/cert-manager/`).
3. Verify it is running again:
   ```bash
   kubectl -n networking get deploy cert-manager cert-manager-cainjector cert-manager-webhook
   ```

### 5. Verify Certificates Are Ready
Confirm all restored certificates are in Ready state:
```bash
kubectl get certificate -A -l backuplabel.certificate=true \
  -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,REASON:.status.conditions[?(@.type=="Ready")].reason,NOT_AFTER:.status.notAfter'
```
**Expected**: All show `READY: True`. Most should carry the **original** `notAfter` (adopted from the restored keypair, not freshly issued).

Confirm no *avoidable* new LE orders were created:
```bash
kubectl get orders.acme.cert-manager.io -A --no-headers | wc -l
```
**Expected**: `0` for certs that were not yet due for renewal. But any cert whose `renewalTime` had already passed while the cluster was down **will** renew on resume — this is correct cert-manager behaviour, not a restore failure. cert-manager renews at `notAfter - renewBefore` (default: 1/3 of the lifetime, i.e. ~day 60 of a 90-day cert), so restoring an old keypair cannot suppress a renewal that is already due. Find the ones that will issue:

```bash
kubectl get certificate -A -l backuplabel.certificate=true \
  -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,RENEWAL:.status.renewalTime,NOT_AFTER:.status.notAfter'
```
Every cert with `RENEWAL` in the past will renew (orders go `pending → valid`, challenges show `DNS-01` propagation). If you instead see orders for certs whose `RENEWAL` is in the **future**, the restored keypair was not adopted (e.g. its Secret was missing) — investigate.

### 6. Verify TLS Is Served
```bash
for h in alertmanager.hyperion.aritrosinha.dpdns.org \
         alloy.hyperion.aritrosinha.dpdns.org \
         loki.hyperion.aritrosinha.dpdns.org \
         longhorn.hyperion.aritrosinha.dpdns.org \
         mimir.hyperion.aritrosinha.dpdns.org \
         seaweedfs.hyperion.aritrosinha.dpdns.org \
         filer.seaweedfs.hyperion.aritrosinha.dpdns.org \
         s3.seaweedfs.hyperion.aritrosinha.dpdns.org \
         admin.seaweedfs.hyperion.aritrosinha.dpdns.org \
         volume.seaweedfs.hyperion.aritrosinha.dpdns.org \
         traefik.hyperion.aritrosinha.dpdns.org \
         grafana.hyperion.aritrosinha.dpdns.org \
         grafana-hyperion.strawslabs.com; do
  printf "%-55s %s\n" "$h" "$(curl -sI --max-time 10 https://$h | awk 'NR==1{print $2}')"
done
```
**Expected**: All hosts return `200`.

### 7. Traefik Boot-Order Race (if needed)
If any host shows `TRAEFIK DEFAULT CERT` instead of the real certificate, Traefik booted before the TLS secrets existed. Fix with a restart:
```bash
kubectl -n networking rollout restart deployment/traefik
```
Then re-run the curl loop from Step 6.

### 8. Cleanup (CLI restore only)
If you used the CLI restore (Option A), clean up the restore object:
```bash
kubectl delete restore ssl-cert-restore -n backup
```
If you used the declarative restore (Option B), reset `BACKUP_NAME` in `restore.yaml` and push to git.
```bash
kubectl apply -f kubernetes/clusters/hyperion/velero/components/schedules/ssl-cert/restore.yaml
```

---

## Known Gotchas

### Manual backup code
```bash
kubectl create -f - <<EOF
apiVersion: velero.io/v1
kind: Backup
metadata:
  name: ssl-certs-manual-$(date +%Y%m%d)
  namespace: backup
spec:
  includedNamespaces:
    - "*"
  includedResources:
    - secrets
    - certificates.cert-manager.io
  excludedResources:
    - certificaterequests.cert-manager.io
    - orders.acme.cert-manager.io
    - challenges.acme.cert-manager.io
  labelSelector:
    matchLabels:
      backuplabel.certificate: "true"
  storageLocation: aws
  ttl: 1440h0m0s
  snapshotVolumes: false
EOF
```

### Traefik Boot-Order Race (SNI Fallback)

Traefik loads TLS secrets at boot time for SNI routing. If Traefik starts **before** the restored TLS secrets exist in the cluster, it serves its built-in fallback certificate (`TRAEFIK DEFAULT CERT`) instead of the real one. This causes `502` errors on hosts behind Cloudflare Tunnel (strict TLS verification fails on the fallback cert).

**Detection:** `echo | openssl s_client -connect <lb-ip>:443 -servername <host> 2>/dev/null | openssl x509 -noout -subject` shows "TRAEFIK DEFAULT CERT" instead of the real domain.

**Fix:** Restart Traefik after the secrets are restored (Step 6 above). Traefik re-reads all TLS secrets on restart.

**Why per-host Ingress files help:** Each Ingress has exactly one host + one TLS secret. If one host's cert is missing/pending, only that host is affected — the other hosts continue serving correctly. This is because Traefik treats an Ingress TLS block atomically.

### Let's Encrypt Rate Limits

If certificates must be re-issued (backup is unavailable or too old), be aware of these LE limits:

| Limit | Value | Window | Impact |
|---|---|---|---|
| Certificates per Registered Domain | 50 | 7 days | Unlikely to hit with ~13 certs |
| **Duplicate Certificates (exact identifier)** | **5** | **168 hours** | **Most likely to hit during iterative testing** |
| Failed Validations | 5 | 1 hour | DNS-01 propagation failures count |

**The 5-per-exact-identifier limit** is the dangerous one during DR testing or migrations. If you delete and recreate a `Certificate` resource for the same `dnsName` more than 5 times within 7 days, LE will reject the 6th request with:

```
429 urn:ietf:params:acme:error:rateLimited: too many certificates (5) already issued
for this exact set of identifiers in the last 168h0m0s
```

**Mitigation:**
- **Never** manually delete a `Certificate` + `Secret` and recreate it for the same dnsName within 7 days
- Pre-seed TLS secrets before creating the `Certificate` resource (cert-manager will adopt them)
- Use the **staging** issuer (`letsencrypt-staging-*`) for DR drills that involve fresh issuance
- If rate-limited: cert-manager auto-retries after the `Retry-After` deadline (visible in the `Order` resource). It's a one-cert, one-time delay — other identifiers are unaffected

**Detection:**
```bash
kubectl get orders.acme.cert-manager.io -A
kubectl get events -n <ns> | grep -i 429
```