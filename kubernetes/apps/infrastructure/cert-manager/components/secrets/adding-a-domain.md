# Adding a DNS Domain (Cloudflare DNS-01)

This is the repeatable procedure for adding another domain to cert-manager.

## Current domains

| Zone | Cloudflare Secret (`networking`) | ClusterIssuers |
|---|---|---|
| `aritrosinha.dpdns.org` | `cloudflare-dns-aritrosinha` | `letsencrypt-prod-aritrosinha`, `letsencrypt-staging-aritrosinha` |
| `strawslabs.com` | `cloudflare-dns-strawslabs` | `letsencrypt-prod-strawslabs` |

The live certificates are per-app `Certificate` resources such as
`clusters/hyperion/immich/components/ingress/cert-aritrosinha.yaml`. The wildcard
manifests under `ssl/certificates/` are **not** currently referenced by
`ssl/kustomization.yaml`; treat the per-app Certificates as the source of truth.

## Find the domains in use

```sh
# Ingress hosts
kubectl get ingress -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.spec.rules[*].host}{"\n"}{end}'

# Certificate dnsNames
kubectl get certificate -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.spec.dnsNames}{"\n"}{end}'

# Which secret each issuer uses
kubectl get clusterissuer -o yaml | grep -E "name:|apiTokenSecretRef|cloudflare-dns"

# Tokens present in the cluster
kubectl -n networking get secret | grep cloudflare-dns

# Repo-side view
grep -R "dnsNames" -A4 kubernetes/clusters/*/*/components/ingress
grep -R "issuerRef" -A3 kubernetes/clusters/*/*/components/ingress
```

The **zone** is the suffix after the hostname prefix. For example:

```
immich.hyperion.aritrosinha.dpdns.org  →  zone aritrosinha.dpdns.org
grafana-hyperion.strawslabs.com        →  zone strawslabs.com
```

## Duplicate for a new domain

Example: `example.com`, short name `example-com`.

### 1. Create a scoped Cloudflare token

In Cloudflare, create an API token with **Zone → DNS → Edit** for `example.com`
only. Do not reuse another zone's token.

### 2. Seal the token per cluster

```sh
kubectl create secret generic cloudflare-dns-example-com \
  --namespace networking \
  --from-literal=api-token='<token>' \
  --dry-run=client -o yaml \
| kubeseal --format=yaml > sealed-cloudflare-dns-example-com.yaml
```

Place it in **each** cluster:

```
clusters/<cluster>/cert-manager/components/secrets/sealed-cloudflare-dns-example-com.yaml
```

Add it to that component's `kustomization.yaml`. Re-seal with each cluster's
public key; ciphertext is not portable.

### 3. Copy the ClusterIssuer

```sh
cp kubernetes/apps/infrastructure/cert-manager/components/ssl/issuers/letsencrypt-prod-aritrosinha/cluster-issuer.yaml \
   kubernetes/apps/infrastructure/cert-manager/components/ssl/issuers/letsencrypt-prod-example-com/cluster-issuer.yaml
```

Change:

- `metadata.name` → `letsencrypt-prod-example-com`
- `spec.acme.privateKeySecretRef.name` → `letsencrypt-prod-example-com`
- `spec.acme.solvers[].dns01.cloudflare.apiTokenSecretRef.name` → `cloudflare-dns-example-com`
- `spec.acme.email` if the contact differs
- leave the ACME server URL unchanged

Add the issuer to the prod bundle:

```yaml
# bundles/personal-prod/kustomization.yaml
resources:
  - ../../issuers/letsencrypt-prod-aritrosinha
  - ../../issuers/letsencrypt-prod-example-com   # new
  - ../../issuers/letsencrypt-prod-strawslabs
```

If you need staging, duplicate the staging issuer the same way and point it at
the same `cloudflare-dns-example-com` Secret.

### 4. Issue certificates for the apps on that domain

Each app on the domain needs a `Certificate` and an Ingress that uses it. Follow
the existing cluster pattern, e.g.
`clusters/hyperion/immich/components/ingress/cert-aritrosinha.yaml`:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: example-app-tls
  namespace: <namespace>
spec:
  secretName: example-app-tls
  issuerRef:
    name: letsencrypt-prod-example-com
    kind: ClusterIssuer
  dnsNames:
    - "example-app.example.com"
```

and point the Ingress TLS block at the same `secretName`:

```yaml
spec:
  tls:
    - hosts:
        - "example-app.example.com"
      secretName: example-app-tls
```

The app-level Ingress annotation (`cert-manager.io/cluster-issuer`) is a
placeholder in this repo; the cluster-level `Certificate` is what actually
issues the certificate.

### 5. Verify

```sh
kubectl -n networking get sealedsecret cloudflare-dns-example-com
kubectl -n networking get secret cloudflare-dns-example-com
kubectl get clusterissuer letsencrypt-prod-example-com
kubectl get certificate -A
kubectl describe certificate -n <namespace> example-app-tls
```

Existing certificates are not reissued by adding a new issuer or token.
Cert-manager renews on schedule or when the Certificate spec changes.
