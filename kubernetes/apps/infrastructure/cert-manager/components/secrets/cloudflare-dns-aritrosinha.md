# cloudflare-dns-aritrosinha

| | |
|---|---|
| **Secret name** | `cloudflare-dns-aritrosinha` |
| **Namespace** | `networking` |
| **Key** | `api-token` |
| **Consumers** | `ClusterIssuer/letsencrypt-prod-aritrosinha`, `ClusterIssuer/letsencrypt-staging-aritrosinha` |

## Create or rotate

```sh
kubectl create secret generic cloudflare-dns-aritrosinha \
  --namespace networking \
  --from-literal=api-token='<cloudflare-api-token>' \
  --dry-run=client -o yaml \
| kubeseal --format=yaml > sealed-cloudflare-dns-aritrosinha.yaml
```

Move the result to:

```
clusters/<cluster>/cert-manager/components/secrets/sealed-cloudflare-dns-aritrosinha.yaml
```

and make sure it is listed in that cluster's `components/secrets/kustomization.yaml`.

> Each cluster needs its own sealed copy. Use that cluster's `kubeseal` public
> certificate; the Hyperion ciphertext is not portable to another cluster.

## Shape

```yaml
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: cloudflare-dns-aritrosinha
  namespace: networking
spec:
  encryptedData:
    api-token: <sealed-value>
  template:
    metadata:
      name: cloudflare-dns-aritrosinha
      namespace: networking
```

The plaintext token must have **Zone.DNS Edit** permission for the
`aritrosinha` domain.
