# Obsidian — Forward Proxy

| | |
|---|---|
| **Provider type** | `authentik_providers_proxy.proxyprovider` (`forward_single`) |
| **Providers** | `Obsidian (Private)`, `Obsidian (Public)` |
| **Applications** | `obsidian-private`, `obsidian-public` |
| **Blueprint** | `../proxy-obsidian/configs/obsidian-proxy-blueprint.yaml` |
| **Secret** | none — proxy providers do not use a client secret |

## What it does

The blueprint creates two forward-proxy providers and two applications:

| App | External host | Internal host |
|---|---|---|
| `obsidian-private` | `https://obsidian.hyperion.aritrosinha.dpdns.org` | `http://obsidian.personal.svc.cluster.local:3000` |
| `obsidian-public` | `https://obsidian-hyperion.strawslabs.com` | `http://obsidian.personal.svc.cluster.local:3000` |

Both are attached to the **Authentik Embedded Outpost** and protected by the
`obsidian-access` group through policy bindings.

## Why there is no Secret here

A proxy provider authenticates the **request** at the outpost; it does not issue
OAuth client credentials. There is therefore no `SealedSecret` for this
integration.

The separate `obsidian-credentials` Secret in
`clusters/<cluster>/obsidian/components/secrets/` is owned by the Obsidian app
(CouchDB / LiveSync credentials), not by Authentik.

## Adding another hostname or domain

1. Duplicate a provider entry in the blueprint:
   - new `id` and `name`
   - new `external_host`
   - same `internal_host`
2. Duplicate the application entry:
   - new `slug` and `name`
   - `provider: !KeyOf <new-provider>`
   - `meta_launch_url` matching the new host
3. Add the new provider to the outpost's `providers` list.
4. Add the policy binding for the `obsidian-access` group.
5. Add the new hostname to the app's Certificate and Ingress in the cluster layer
   (see the cert-manager `adding-a-domain.md`).

No Secret needs to be sealed for the new hostname.

## Verify

```sh
kubectl -n security get configmap authentik-obsidian-blueprint -o yaml | head
kubectl -n security logs deploy/authentik-server | grep -i obsidian
```

Then open the new external host and confirm the Authentik login prompt appears.
