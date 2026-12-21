# Configuration Pattern — Key/Value and Files

This document is the single source of truth for how application configuration moves from the app template to a running cluster.

It complements:

- [02 — Base, Patches & Overlays](./02-base-patches-overlays.md) — where files live
- [03 — Application Lifecycle](./03-application-lifecycle.md) — how components are composed
- [Secrets Management Policy](../secrets/01-secrets-management-policy.md) — what counts as a secret
- [Advanced Secrets Pattern](../secrets/04-advanced-secrets-pattern.md) — cross-namespace secret bridging

> **The rule**
>
> **`apps/` contains no cluster values.** Every host, URL, email, credential, and secret key lives in `clusters/<cluster>/<app>/`. The app layer owns the *contract*; the cluster layer owns the *values*.

---

## 1. Layer responsibilities

| Layer | Owns | Must not contain |
|---|---|---|
| `apps/.../base` | Chart, image, generic defaults (`env: {}`) | Hosts, URLs, emails, passwords, secret keys |
| `apps/.../components` | Reusable behavior: probes, resources, init jobs, metrics, maintenance | Cluster values |
| `apps/.../overlays` | Environment profiles (dev/prod) | Cluster values, Helm value overrides |
| `clusters/<cluster>/<app>/components/config` | **Non-sensitive key/value config** | Passwords, tokens, keys |
| `clusters/<cluster>/<app>/components/secrets` | **Sensitive values** (SealedSecret / ExternalSecret) | Plaintext |
| `clusters/<cluster>/<app>/kustomization.yaml` | Composition + local patches | — |

SealedSecrets are encrypted for **one cluster's** controller key. They belong at cluster level, never in `apps/`.

---

## 2. The single mechanism for key/value configuration

For any application that consumes environment variables, use **one cluster-level patch with explicit `env` entries**.

```
clusters/<cluster>/<app>/components/config/
├── kustomization.yaml
└── patch-config.yaml
```

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: <workload>
spec:
  template:
    spec:
      containers:
        - name: <container>
          env:
            # non-sensitive → literal value
            - name: DB_HOST
              value: postgresql-19.storage.svc.cluster.local
            - name: DB_NAME
              value: authentik
            - name: SMTP_HOST
              value: smtp.example.com

            # sensitive → reference a cluster Secret
            - name: DB_USER
              valueFrom:
                secretKeyRef:
                  name: <app>-db-credentials
                  key: DB_USERNAME
            - name: DB_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: <app>-db-credentials
                  key: DB_PASSWORD
            - name: SECRET_KEY
              valueFrom:
                secretKeyRef:
                  name: <app>-secrets
                  key: SECRET_KEY
```

**Why explicit `env` and not `envFrom`:**

- `env` is a key/value map → the documented **Strategic Merge Patch** case.
- Explicit `env` always wins over `envFrom`, so precedence is deterministic.
- It works with charts that generate their own Secret; the patch overrides only the keys it sets.
- It does not depend on the order of `envFrom` sources.
- Sensitive and non-sensitive keys live in the same file; only the source differs.

The `kustomization.yaml`:

```yaml
apiVersion: kustomize.config.k8s.io/v1alpha1
kind: Component

patches:
  - path: patch-config.yaml
    target:
      kind: Deployment
      name: <workload>
```

The app base keeps `env: {}` (or only generic defaults) and no cluster values.

### Allowed exception: large env sets

If a workload needs dozens of non-sensitive keys, a `ConfigMap` + `envFrom` is allowed:

```yaml
configMapGenerator:
  - name: <app>-config
    files: []            # or literals
    literals:
      - FEATURE_X=true
```

then append it to `envFrom` with a JSON patch (ordered list):

```yaml
- op: add
  path: /spec/template/spec/containers/0/envFrom/-
  value:
    configMapRef:
      name: <app>-config
```

Production secrets always use `envFrom.secretRef` or `valueFrom.secretKeyRef`, never literals.

### Render placeholders are allowed

Some charts only render a resource (Ingress, ServiceMonitor, etc.) when a field is non-empty. Leaving it blank forces you to hand-write the rendered object, which then drifts from the upstream chart and must be maintained manually.

Therefore:

- Use a clearly marked placeholder to make the chart render the object:

  ```yaml
  # RENDER-PLACEHOLDER: replaced by the cluster config patch
  host: placeholder.invalid
  ```

- Always override it in `clusters/<cluster>/<app>/components/config/`.
- A placeholder is **not** a config value; never leave it in effect at runtime.

This is different from putting a **real** cluster value (real host, email, or secret) in the app base, which is still forbidden.

> **Testing exception:** a temporary `secretGenerator` is allowed only with a
> `# TODO: replace with a SealedSecret before merging` comment. Real deployments
> use SealedSecrets or an ExternalSecret bridge.

---

## 3. Sensitive vs non-sensitive

Follow [the secrets policy](../secrets/01-secrets-management-policy.md). If unsure, treat it as a secret.

| Non-sensitive → `value` | Sensitive → `valueFrom` |
|---|---|
| Service DNS names (`postgresql-19.storage.svc.cluster.local`) | Passwords, passwords in connection strings |
| Ports, database names | API keys, tokens, client secrets |
| Feature flags, log levels, timeouts | Private keys, certificates |
| Public URLs, non-personal addresses | `secret_key`, signing keys |
| Usernames (default; see rule below) | Internal IP addresses, personal email addresses |
| Generic sender addresses (`noreply@…`) | Anything that grants access if leaked |

> **Service DNS vs private domains.** Kubernetes service DNS
> (`.svc.cluster.local`) is non-sensitive. External or private domain names and
> internal IP addresses are secrets per
> [the policy](../secrets/01-secrets-management-policy.md).

Feature flags, hostnames, ports, and other non-sensitive settings are normal
`value` entries; they do not need a Secret.

Rules:

- A key appears in **exactly one** place. Never duplicate a key in both a ConfigMap and a Secret.
- Usernames are non-sensitive by default. If `docs/secrets/01` or the data owner treats a username as a credential, move it to the Secret and remove the literal. This table is a default, not an override of the policy.
- A value that moves from non-sensitive to sensitive is **moved**, not copied.

### Example: generic defaults in the app, real values in the cluster

The app template may keep harmless defaults (the chart's own defaults or generic
placeholders). The cluster patch supplies the real value:

```yaml
# apps/.../base/values.yaml — generic and safe to commit
DB_HOST: postgresql
DB_PORT: "5432"
DB_NAME: app
```

```yaml
# clusters/<cluster>/<app>/components/config/patch-config.yaml
env:
  - name: DB_HOST
    value: postgresql-19.storage.svc.cluster.local
  - name: DB_PORT
    value: "5432"
  - name: DB_NAME
    value: app
```

---

## 4. Naming and layout

| Object | Name | Location |
|---|---|---|
| Config component | `components/config/` | `clusters/<cluster>/<app>/` |
| Secret component | `components/secrets/` | `clusters/<cluster>/<app>/` |
| Config patch | `patch-config.yaml` | cluster config component |
| SealedSecret file | `sealed-<app>-<purpose>.yaml` | cluster secrets component |
| ExternalSecret | `external-<purpose>.yaml` | app `components/secrets/` (bridge) |
| Secret name | `<app>-secrets`, `<app>-db-credentials` | — |
| ConfigMap name | `<app>-config` | — |

Env keys use `UPPER_SNAKE_CASE` and match the application's documented variable names.

---

## 5. Precedence and conflicts

1. Explicit `env` > `envFrom`.
2. Among multiple `envFrom` sources, the **last** one wins.
3. Never rely on (2) to "override" a placeholder; put the value in the cluster patch instead.
4. Do not leave a cluster value in app base "because the cluster overrides it". Remove it from base.

---

## 6. File-based configuration (non-env)

Some apps take a config file (JSON/YAML/TOML). Use this pattern:

1. **App** — template file with placeholders, plus a generator:
   - `apps/.../components/config/<file>.json` with `{{ .PLACEHOLDER }}` values
   - `configMapGenerator` named `<app>-config-tpl`
2. **Secrets inside the file** — an `ExternalSecret` in the app's `components/secrets/` that reads from a cluster Secret and renders the template (`templateFrom`).
3. **Cluster values** — `clusters/<cluster>/<app>/components/config/<file>.json` with `behavior: replace` to replace the template ConfigMap.

Immich is the reference implementation:

- `apps/services/immich/components/config/immich-config.json` — OAuth placeholders
- `apps/services/immich/components/config/external-config.yaml` — `ExternalSecret` renders the OAuth client ID/secret
- `clusters/hyperion/immich/components/config/immich-config.json` — real issuer/end-session URLs, `behavior: replace`
- `clusters/hyperion/immich/components/config/patch-hostaliases.yaml` — cluster-specific DNS

The same rule applies: the app file is the contract; the cluster file is the value.

---

## 7. Chart-specific exceptions

Some charts build their own Secret from `values.yaml` and do not support `valueFrom` per key. Two supported escapes:

1. **Explicit env patch (preferred).** Keep the chart's generated Secret, but override the keys in the cluster `patch-config.yaml`. The chart's placeholder remains in its Secret but is never used. This is the Authentik pattern.
2. **`existingSecret`.** Set the chart to consume a cluster-provided Secret and never generate one. Use when the chart supports it and the cluster can own the full key set.

If a chart insists on a **file path** instead of an env value (Authentik's `file:///postgres-creds/...`), mount the cluster Secret and use the app's `file://` mechanism. Document it in the app's `components/secrets` as an exception; do not make it the general pattern.

---

## 8. Reference examples

### Authentik (chart-generated Secret)

- App base: probes/resources only; no host, email, or `secret_key`.
- Cluster config patch: `AUTHENTIK_POSTGRESQL__HOST`, `__NAME`, `AUTHENTIK_REDIS__HOST`, `AUTHENTIK_EMAIL__*` as `value`.
- Cluster secrets: `authentik-db-credentials`, `authentik-secrets`; referenced with `valueFrom` (or `file://` if kept).
- App base must not contain the `postgres-creds` volume referencing a cluster secret; move it to the cluster config patch.

### Immich (env + config file)

- App base: `env: {}`.
- Cluster config patch: `DB_HOSTNAME`, `REDIS_HOSTNAME`, `REDIS_DB`, `IMMICH_SERVER_EXTERNAL_DOMAIN`.
- Cluster secrets: `immich-db-credentials`, `immich-oauth-immich`.
- Config file: app template + ExternalSecret + cluster `behavior: replace` (see §6).
- Current gap: these values still live in `apps/services/immich/components/secrets/patch-env.yaml`; they are migration targets for this pattern.

### Generic app

```yaml
# clusters/hyperion/<app>/components/config/patch-config.yaml
env:
  - name: APP_HOST
    value: app.hyperion.example.com
  - name: APP_PASSWORD
    valueFrom:
      secretKeyRef:
        name: app-secrets
        key: PASSWORD
```

### Same SealedSecret, different consumers

The storage rule is identical; only the consumer differs.

| | cert-manager (ClusterIssuer) | Authentik |
|---|---|---|
| Consumer | cert-manager controller | authentik-server / authentik-worker pods |
| Reference style | `apiTokenSecretRef: {name, key}` | `envFrom: secretRef` (all keys become env vars) |
| Secret | `networking/cloudflare-dns-*` | `security/authentik-oauth-immich` |
| Keys | `api-token` | `IMMICH_OAUTH_CLIENT_ID`, `IMMICH_OAUTH_CLIENT_SECRET` |
| Used by | DNS-01 ACME challenge | blueprint `!Env` references |
| When read | at issuance/renewal | at pod start (env is fixed for the pod lifetime) |
| Rotation | reseal; controller reads it on the next challenge; no pod restart | reseal; restart the Authentik pods to refresh env |
| Failure mode | certificate issuance/renewal fails; existing certs stay valid until expiry | OAuth login fails; existing sessions may continue |
| App-level contract | `ClusterIssuer.spec.acme.solvers[].dns01.cloudflare.apiTokenSecretRef` | `base/values.yaml` `envFrom` + blueprint `!Env` |
| Cluster-level file | `clusters/<cluster>/cert-manager/components/secrets/` | `clusters/<cluster>/authentik/components/secrets/` |

> cert-manager runs in the `networking` namespace, so a `ClusterIssuer` resolves
> `apiTokenSecretRef` there. Authentik runs in `security`, so its `envFrom`
> references a Secret in `security`.

The important distinction: cert-manager reads the Secret **on demand** by name and key; Authentik injects the Secret as environment variables **when the pod starts**. That is why rotating the Cloudflare token needs no restart, while rotating the OAuth client secret requires restarting Authentik.

---

## 9. Validation

Before committing:

```bash
kustomize build kubernetes/clusters/<cluster>/<app> --enable-helm >/dev/null
```

Check:

- `apps/.../base/values.yaml` contains no host, URL, email, or secret.
- `apps/.../components` contains no cluster values or SealedSecrets.
- Every sensitive key uses `valueFrom` or an `ExternalSecret`; no `value: <password>`.
- No key is defined twice across ConfigMap/Secret/env sources.

Optional CI guard (recommended):

```bash
# fail if cluster-specific literals leak into the app catalog
grep -RnE 'postgresql-[0-9]+\.storage|redis-valkey\.storage|\.dpdns\.org|\.strawslabs\.com|192\.168\.' \
  kubernetes/apps --include='*.yaml' --include='*.json'
```

---

## 10. Migration checklist

1. List the cluster values currently in the app base/components.
2. Classify each key: non-sensitive (`value`) or sensitive (`valueFrom`).
3. Remove them from the app base/components.
4. Add `clusters/<cluster>/<app>/components/config/patch-config.yaml`.
5. Move sensitive values into the cluster `components/secrets`; seal with `kubeseal`.
6. Reference the cluster config component from the cluster `kustomization.yaml`.
7. Render and diff: effective env must match the previous values.
8. Argo sync, rollout, verify the app.
9. Repeat per cluster; the app layer never changes.

---

## 11. Anti-patterns

| Anti-pattern | Why it is wrong |
|---|---|
| Real host/email/secret in `apps/.../base/values.yaml` | Violates "pure installation"; render placeholders are allowed (see §2), real values are not |
| Literal password in a patch (`value: hunter2`) | Secret in Git; violates the policy |
| Same key in ConfigMap and Secret | Ambiguous precedence |
| Relying on `envFrom` order to override | Silent breakage when a chart changes source order |
| SealedSecret in `apps/` | Encrypted for one cluster; breaks reuse |
| A render placeholder that is never overridden at the cluster | The fake value reaches production |
