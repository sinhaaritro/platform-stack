# cloudflare-dns-strawslabs

| | |
|---|---|
| **Secret name** | `cloudflare-dns-strawslabs` |
| **Namespace** | `networking` |
| **Key** | `api-token` |
| **Consumer** | `ClusterIssuer/letsencrypt-prod-strawslabs` |

## Create or rotate

```sh
kubectl create secret generic cloudflare-dns-strawslabs \
  --namespace networking \
  --from-literal=api-token='<cloudflare-api-token>' \
  --dry-run=client -o yaml \
| kubeseal --format=yaml > sealed-cloudflare-dns-strawslabs.yaml
```

Move the result to:

```
clusters/<cluster>/cert-manager/components/secrets/sealed-cloudflare-dns-strawslabs.yaml
```

and make sure it is listed in that cluster's `components/secrets/kustomization.yaml`.

> Each cluster needs its own sealed copy. Use that cluster's `kubeseal` public
> certificate; the Hyperion ciphertext is not portable to another cluster.

## Shape

```yaml
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: cloudflare-dns-strawslabs
  namespace: networking
spec:
  encryptedData:
    api-token: <sealed-value>
  template:
    metadata:
      name: cloudflare-dns-strawslabs
      namespace: networking
```

The plaintext token must have **Zone.DNS Edit** permission for the
`strawslabs` domain.
