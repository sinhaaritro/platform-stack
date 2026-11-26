# Immich — OAuth2 / OIDC

| | |
|---|---|
| **Provider type** | `authentik_providers_oauth2.oauth2provider` (`confidential`) |
| **Provider name** | `Immich` |
| **Application slug** | `immich` |
| **Blueprint** | `../oauth-immich/configs/immich-oauth-provider.yaml` |
| **Secret** | `security/authentik-oauth-immich` |
| **Keys** | `IMMICH_OAUTH_CLIENT_ID`, `IMMICH_OAUTH_CLIENT_SECRET` |

## How the app consumes it

`base/values.yaml` loads the Secret through `envFrom`:

```yaml
envFrom:
  - secretRef:
      name: authentik-oauth-immich
```

The blueprint reads the env vars:

```yaml
client_id: !Env IMMICH_OAUTH_CLIENT_ID
client_secret: !Env IMMICH_OAUTH_CLIENT_SECRET
```

Immich itself reads the same Secret through its `immich-config` ExternalSecret
(`apps/services/immich/components/config/external-config.yaml`) and renders it
into `/etc/immich/immich-config.json`.

## Redirect URIs

Both web origins and the mobile scheme are registered:

```
app.immich:///oauth-callback
https://immich.hyperion.aritrosinha.dpdns.org/auth/login
https://immich.hyperion.aritrosinha.dpdns.org/user-settings
https://immich-hyperion.strawslabs.com/auth/login
https://immich-hyperion.strawslabs.com/user-settings
```

Plus the logout variants of the two `/auth/login` URLs
(`redirect_uri_type: logout`).

When adding a hostname, add **both** the login and user-settings URIs, and the
logout URI, or the OAuth callback or sign-out will be rejected.

## Scopes and claims

| Setting | Value |
|---|---|
| Scopes | `openid`, `email`, `profile` |
| Client type | `confidential` |
| Grant types | `authorization_code`, `refresh_token` |
| `sub_mode` | `hashed_user_id` (stable across Authentik restores) |
| ID token claims | enabled |
| Immich-side claims | `roleClaim: immich_role`, `storageLabelClaim: preferred_username`, `storageQuotaClaim: immich_quota` |

Immich reads `preferred_username` for the storage label and optionally
`immich_role` / `immich_quota`; if those claims are absent, Immich falls back to
its defaults. Do not remove `openid`, `email`, or `profile`.

## Create or rotate the Secret

```sh
kubectl create secret generic authentik-oauth-immich \
  --namespace security \
  --from-literal=IMMICH_OAUTH_CLIENT_ID='<client-id>' \
  --from-literal=IMMICH_OAUTH_CLIENT_SECRET='<client-secret>' \
  --dry-run=client -o yaml \
| kubeseal --format=yaml > sealed-oauth-immich.yaml
```

Place it at:

```
clusters/hyperion/authentik/components/secrets/sealed-oauth-immich.yaml
```

and list it in that component's `kustomization.yaml`.

### Shape

```yaml
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
metadata:
  name: authentik-oauth-immich
  namespace: security
spec:
  encryptedData:
    IMMICH_OAUTH_CLIENT_ID: <sealed-value>
    IMMICH_OAUTH_CLIENT_SECRET: <sealed-value>
  template:
    metadata:
      name: authentik-oauth-immich
      namespace: security
```

## Rotation

Authentik reads `envFrom` **at pod start**:

1. Update the OAuth provider in Authentik (or let the blueprint reconcile it).
2. Re-seal the Secret and update the cluster file.
3. Restart `authentik-server` and `authentik-worker`.
4. Immich's `immich-config` ExternalSecret refreshes hourly; if it has not
   picked up the new value, restart Immich.

Existing sessions may continue until they expire; new logins use the new secret.

## Verify

```sh
kubectl -n security get secret authentik-oauth-immich
kubectl -n security get pods -l app.kubernetes.io/name=authentik
```

Then sign in to Immich through Authentik and confirm the callback succeeds.
