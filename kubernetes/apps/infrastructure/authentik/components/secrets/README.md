# Authentik Secrets (App Contract)

All secrets are **cluster-bound**. The app declares the references; the cluster
owns the encrypted files.

| Secret | Namespace | Keys | Consumer |
|---|---|---|---|
| `authentik-db-credentials` | `security` | `DB_USERNAME`, `DB_PASSWORD`, `DB_DATABASE_NAME` | mounted at `/postgres-creds/*`, referenced as `file:///postgres-creds/...` |
| `authentik-secrets` | `security` | `AUTHENTIK_SECRET_KEY`, `AUTHENTIK_REDIS__PASSWORD`, `AUTHENTIK_BOOTSTRAP_*`, `AUTHENTIK_EMAIL__PASSWORD` | `envFrom` on server and worker |
| `authentik-oauth-immich` | `security` | `IMMICH_OAUTH_CLIENT_ID`, `IMMICH_OAUTH_CLIENT_SECRET` | `envFrom` + Immich OAuth blueprint `!Env` |

The app-level `components/secrets` contains only the cross-namespace bridge
(`ClusterSecretStore`, `ExternalSecret`). The `SealedSecret` files live in:

```
clusters/hyperion/authentik/components/secrets/
├── sealed-authentik-db-credentials.yaml
├── sealed-authentik-secrets.yaml
└── sealed-oauth-immich.yaml
```

## Per-app integrations

Each app has its own document because provider type, redirect URIs, scopes,
claims, and secrets differ.

| App | Provider | Secret | Document |
|---|---|---|---|
| Immich | OAuth2 / OIDC | `authentik-oauth-immich` | [oauth-immich.md](./oauth-immich.md) |
| Obsidian | Forward proxy (`forward_single`) | none | [proxy-obsidian.md](./proxy-obsidian.md) |
| New app | — | — | [_template.md](./_template.md) |

## How consumption works

- **`envFrom`** (OAuth client ID/secret, `authentik-secrets`): values are read
  when the pod starts. Rotate the Secret, then restart `authentik-server` and
  `authentik-worker`.
- **File mounts** (`authentik-db-credentials`): the app values use
  `file:///postgres-creds/...`; Authentik resolves the files at runtime. The
  chart’s own Secret only contains the path, not the credential.

## Database credentials

`authentik-db-credentials` is mounted as files, not injected as env values:

```
/postgres-creds/username
/postgres-creds/password
```

The app values reference them as:

```yaml
user: "file:///postgres-creds/username"
password: "file:///postgres-creds/password"
```

The plaintext credentials exist only in the cluster-level `SealedSecret`.

See also:

- [07 — Configuration Pattern](../../../../../../docs/app_pattern/07-configuration-pattern.md)
- [Advanced Secrets Pattern](../../../../../../docs/secrets/04-advanced-secrets-pattern.md)
