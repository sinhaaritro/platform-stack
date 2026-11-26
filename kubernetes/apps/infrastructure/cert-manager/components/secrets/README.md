# Cloudflare DNS Secrets (App Contract)

These secrets are **cluster-bound**. The app layer declares only the references;
each cluster supplies its own encrypted copy.

> This `components/secrets` folder is **documentation-only** (`resources: []`).
> It is not included in any cluster kustomization. The real component is
> `clusters/<cluster>/cert-manager/components/secrets/`.

| Secret | Namespace | Key | Used by |
|---|---|---|---|
| `cloudflare-dns-aritrosinha` | `networking` | `api-token` | `letsencrypt-prod-aritrosinha`, `letsencrypt-staging-aritrosinha` |
| `cloudflare-dns-strawslabs` | `networking` | `api-token` | `letsencrypt-prod-strawslabs` |

## Where the real files live

```
clusters/<cluster>/cert-manager/components/secrets/
├── kustomization.yaml
├── sealed-cloudflare-dns-aritrosinha.yaml
└── sealed-cloudflare-dns-strawslabs.yaml
```

The cluster `kustomization.yaml` references that component:

```yaml
components:
  - ../../../apps/infrastructure/cert-manager/components/ssl
  - ./components/secrets
```

## Why it works this way

A `SealedSecret` is encrypted with one cluster's Sealed Secrets controller key.
It cannot be shared between clusters. The app keeps the **consumer reference**
(`ClusterIssuer` → `apiTokenSecretRef`) and the cluster keeps the ciphertext.

cert-manager reads the Secret **on demand** when it needs to solve a DNS-01
challenge. Moving or rotating the Secret does **not** reissue existing
certificates; it only affects the next issuance or renewal.

If the Secret is missing, existing certificates stay valid until expiry, but the
next renewal fails.

## Per-secret instructions

- [cloudflare-dns-aritrosinha](./cloudflare-dns-aritrosinha.md)
- [cloudflare-dns-strawslabs](./cloudflare-dns-strawslabs.md)

## Adding another domain

See [adding-a-domain.md](./adding-a-domain.md) for the complete procedure:
finding existing domains, creating the scoped Cloudflare token, sealing it per
cluster, copying the ClusterIssuer, and issuing the per-app Certificate.

See also:

- [07 — Configuration Pattern](../../../../../../docs/app_pattern/07-configuration-pattern.md)
- [Advanced Secrets Pattern](../../../../../../docs/secrets/04-advanced-secrets-pattern.md)
