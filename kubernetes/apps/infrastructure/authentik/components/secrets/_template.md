# New App Integration — Template

Copy this file to `<app>.md` in this directory and fill it in. Each application
gets its own document because redirect URIs, scopes, claims, and secret keys are
app-specific.

## Identity

| | |
|---|---|
| **App** | `<app>` |
| **Authentik application slug** | `<slug>` |
| **Provider type** | OAuth2/OIDC **or** forward proxy |
| **Blueprint** | `../<component>/configs/<blueprint>.yaml` |
| **Secret** | `<namespace>/<secret>` or `none` |
| **Keys** | `<KEY_1>`, `<KEY_2>` or `none` |

## How the app consumes it

- OAuth2/OIDC: `envFrom` on which workloads? which blueprint `!Env` names?
- Proxy: which outpost, which external host, which group/policy?

## Redirect URIs / external hosts

List every URI exactly as registered. Include login, account-linking, logout,
and mobile-scheme URIs where applicable.

## Scopes and claims

| Setting | Value |
|---|---|
| Scopes | |
| Client type | |
| Grant types | |
| Claim mappings | |

## Create or rotate the Secret

```sh
kubectl create secret generic <secret> \
  --namespace <namespace> \
  --from-literal=<KEY_1>='<value>' \
  --from-literal=<KEY_2>='<value>' \
  --dry-run=client -o yaml \
| kubeseal --format=yaml > sealed-<name>.yaml
```

Place it at `clusters/<cluster>/authentik/components/secrets/` and list it in
that component's `kustomization.yaml`.

### Shape

```yaml
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: <secret>
  namespace: <namespace>
spec:
  encryptedData:
    <KEY_1>: <sealed-value>
    <KEY_2>: <sealed-value>
  template:
    metadata:
      name: <secret>
      namespace: <namespace>
```

## Rotation

- OAuth2/OIDC: update the provider, re-seal, restart the Authentik pods
  (`envFrom` is read at pod start), and refresh the consumer if it caches config.
- Proxy: no secret; update the blueprint/provider and let Authentik reconcile.

## Verify

```sh
kubectl -n <namespace> get secret <secret>
kubectl -n security get pods -l app.kubernetes.io/name=authentik
```

Then complete a login (or open the proxied host) and confirm the callback or
redirect succeeds.
