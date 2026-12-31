# Rebuild from Scratch (Disaster Recovery)

> **Scope:** rebuild the on-prem platform — Proxmox VMs/LXCs, the host-level NAS, k3s, and the apps — from **Git** (schema + config) plus the **offsite backup** (rclone crypt on S3).
> **Related:** [NFS](../storage/NFS.md) · [OFFSITE_BACKUP](../backup/OFFSITE_BACKUP.md) · [NAS Platform Matrix](../storage/NAS_PLATFORM_MATRIX.md) · [restore-immich](restore-immich.md) · [restore-obsidian](restore-obsidian.md) · [restore-ssl-cert](restore-ssl-cert.md)

---

## What you need beforehand
- The **repo** (schema, roles, k8s manifests) and **`ANSIBLE_VAULT_PASSWORD`**.
  You do **not** retype the rclone crypt password/salt or the AWS key during a normal
  rebuild — they live in the ansible-vault (`schema.secret.tfvars` / the `aws_kyoto`
  secret) and Tofu bridges them into the inventory (`rclone.conf`).
- **Break-glass copies, held OUTSIDE the vault** — because a normal rebuild relies on
  the vault being readable:
  - the **rclone crypt password + salt** (password manager **and** offline copy). This is
    the *only* key that decrypts the offsite backup; if the vault or its password is lost,
    the backups are permanently unreadable (`docs/backup/OFFSITE_BACKUP.md` §11);
  - the **AWS IAM `velero-backup` key** (also present in AWS itself).
- The **`aws_kyoto` Tofu state** (restore/import it — see [Known gaps](#known-gaps)) so the
  AWS keys reach `ansible/inventory.d/aws_kyoto.yml`.
- A Proxmox VE install ISO.

## The golden rule
**Restore the NAS data BEFORE the apps start.** Apps that load their data at startup must find it already in place; running them against an empty share first, then restoring on top, causes conflicts.

---

## Steps

### 0. Bootstrap the host + repo
1. Install Proxmox VE: root password, hostname, static IP.
2. Add the control-plane SSH key (see [proxmox-setup](../guides/proxmox-setup.md)).
3. On the control machine: clone the repo, then `export ANSIBLE_VAULT_PASSWORD="…"`.
4. **Enable the OS-SSD image/template datastore.** Tofu uploads OS images (`import`) and LXC templates (`vztmpl`) to `local` (on the OS SSD), and guest disks live on `local-lvm`. So the NODE phase (step 1) needs **no** data datastore; the GUEST phase (step 3) needs `WD4TB`, which the NODE phase creates:
   ```bash
   pvesm set local --content snippets,rootdir,import,vztmpl,iso
   ```

### 1. NODE phase — inventory + NAS storage (Tofu → Ansible)
```bash
task apply:node STACK_NAME=proxmox_atlas
```
The combined form of two per-tool tasks (run them separately if you prefer):
- **`tofu:apply:node`** — writes `ansible/inventory.d/proxmox_atlas.yml` (the NAS `storage` contract on the provider + `nas_mounts` on clients). Creates **no VM/LXC** — the inventory is built from the schema's static IPs, not from created-guest output — so it runs before any guest exists.
- **`ansible:apply:node`** — creates the ZFS pool + `WD4TB/shared` dataset + share roots + `/etc/exports` + Samba, and registers the `WD4TB` datastore with Proxmox (needed by the GUEST phase).

The share now exists (empty).

### 2. Restore the NAS data (rclone) — runs ON `atlas`; decoupled; hours–days
> **Nothing to restore?** (first-time build, or no offsite data yet) — **skip this step** and
> go straight to the GUEST phase (step 3). The NODE phase already created the (empty) share
> root + `WD4TB` datastore, and the apps create their own `v1/…` dirs on mount.

The `vault:` remote (`rclone.conf`) is written to `atlas` by the role in step 1, and the
target `/WD4TB/shared/…` is `atlas`'s local pool — so run rclone **on the node** (trigger it
from here over SSH; there is no point downloading to the control machine first).

**Pause the backup timers first.** The NODE phase (`task apply:node`) installs **and enables** the rclone backup timers (`nas-server-rclone-immich.timer`, `nas-server-rclone-obsidian.timer`) plus `nas-server-zfs-snapshot.timer`. A restore can take 12–48 h while old `DEEP_ARCHIVE` objects thaw, so a scheduled `rclone sync` could otherwise run against the empty/partial target, delete remote objects (up to `max_delete`), and overwrite the manifest. Disable them before restoring:

```bash
ssh root@192.168.0.2
systemctl disable --now \
  nas-server-rclone-immich.timer \
  nas-server-rclone-obsidian.timer \
  nas-server-zfs-snapshot.timer
```

Use the NAS restore wrapper (`nas-server-rclone-restore.sh`) — it requests thaw on `aws:atlas-homelab` (required for old DEEP_ARCHIVE objects; new GLACIER_IR objects download immediately), waits for the thaw, copies/decrypts via `vault:`, and verifies the SHA-256 manifest.

The fresh node has **no `tmux`**, so run each restore as a transient systemd unit — it stays in the background after SSH closes:

```bash
systemd-run --unit=nas-restore-immich --collect \
  /usr/local/sbin/nas-server-rclone-restore.sh immich /WD4TB/shared/v1/personal/immich

systemd-run --unit=nas-restore-obsidian --collect \
  /usr/local/sbin/nas-server-rclone-restore.sh obsidian /WD4TB/shared/v1/personal/obsidian
```

Monitor from another SSH session:

```bash
systemctl status nas-restore-immich --no-pager
systemctl status nas-restore-obsidian --no-pager

# follow journal output
journalctl -u nas-restore-immich -f

# or tail the wrapper's own log
tail -f $(ls -t /var/log/rclone/immich-restore-*.log | head -1)
```

- The log is **not continuous**: at startup the wrapper prints the thaw request JSON (`"Not GLACIER or DEEP_ARCHIVE..."` is normal for instant-retrieval `GLACIER_IR` objects), then `waiting for thaw`, sleeps 900 s, and then checks status every ~15 min. It logs `still thawing (N/384)` while old objects thaw, or `thaw complete (or nothing needed thawing)` followed by copy, `manifest verification OK`, and `restore complete: ...`. Pressing `Ctrl-C` stops only `tail`, not the restore unit.
- Transient units do **not** survive a host reboot. If that happens, re-run with `SKIP_THAW=1`:
  ```bash
  systemd-run --unit=nas-restore-immich --collect \
    env SKIP_THAW=1 /usr/local/sbin/nas-server-rclone-restore.sh immich /WD4TB/shared/v1/personal/immich
  ```
  This also resumes an interrupted run after thaw has already been requested.
- Interactive alternative: `apt-get update && apt-get install -y tmux`, then `tmux new -s restore` and run the wrapper directly.
- The wrapper exits with a clear permission error if `s3:RestoreObject` is missing; check `/var/log/rclone/<job>-restore-*.log`.
- It verifies the SHA-256 manifest (`vault:manifests/<job>.sha256`) before reporting success.

**After the restores finish and manifests verify**, re-enable the timers (or re-run `task apply:node STACK_NAME=proxmox_atlas`, which is idempotent and re-enables them):

```bash
systemctl enable --now \
  nas-server-rclone-immich.timer \
  nas-server-rclone-obsidian.timer \
  nas-server-zfs-snapshot.timer
```

> **Note:** `task apply:node` installs/enables the backup timers during the NODE phase, *before* step 2 restores any data. Manual pausing is therefore mandatory today; a future improvement could defer timer enablement until after the NAS restore (or have the restore wrapper/role leave them disabled on a fresh node).

This step is not Ansible — take as long as needed before proceeding.

### 3. GUEST phase — VMs/LXCs + k3s/services/apps (Tofu → Ansible)

> **Pre-guest maintenance check — BEFORE `task apply:guest` / ArgoCD syncs apps.**
> **Check every app restore runbook in `docs/runbooks/restore-*.md` (Step 0 / Step 1 maintenance section) before the guest phase.** Today, only **cert-manager must be paused before the cluster boots**: uncomment `kubernetes/clusters/hyperion/cert-manager/kustomization.yaml` → `cert-manager/components/maintenance` (see [restore-ssl-cert](restore-ssl-cert.md) Step 0) and verify `0/0` replicas after sync. If cert-manager starts while TLS Secrets are absent, it creates fresh Let's Encrypt orders.
>
> Currently Authentik/Obsidian/Penpot are paused at their restore step and Immich uses its built-in DB maintenance UI, but future apps may need maintenance mode enabled before boot — always check the other restore runbooks and add their maintenance components before `task apply:guest` if required.

```bash
task apply:guest STACK_NAME=proxmox_atlas
```
The combined form of:
- **`tofu:apply:guest`** — full apply; creates the VMs/LXCs now that `WD4TB`/`local-lvm` exist (incl. the 250G/64G hyperion data disks), and re-renders the inventory (unchanged content).
- **`ansible:apply:guest`** — base/hardening/runtimes/k8s/services + NAS client; k3s + ArgoCD come up and the apps' NFS PVCs mount the **already-restored** dirs (the provisioner's `MkdirAll` tolerates the pre-existing `v1/<ns>/<pvc>` dirs).

### 4. App-level restores

> **Before each restore:** for apps whose runbook requires a maintenance/pause step (Authentik, Obsidian, Penpot), verify the app is actually scaled to `0/0` before restoring, and re-enable it only after the restore verifies cleanly. Immich uses its built-in DB maintenance UI.

1. **Authentik (if present)** — restore **first** from Velero `daily-security` + DB import; Immich OAuth requires the original Authentik user UUIDs. See [restore-authentik](restore-authentik.md).
2. **Immich** — library already restored (step 2); load its **DB** via Immich's own maintenance-UI restore from `/data/backups/immich-db-backup-*.sql.gz` (not `restore-point-*`). See [restore-immich](restore-immich.md).
3. **Obsidian** — files restored; see [restore-obsidian](restore-obsidian.md).
4. **SSL certs** — pause cert-manager before restore (or let cert-manager re-issue); see [restore-ssl-cert](restore-ssl-cert.md).
5. **Penpot** — restore `daily-penpot` Velero backup + assets from `hyperion-app-backups/apps/penpot/assets/`; see [restore-penpot](restore-penpot.md).

---

## Why this order
- **The host must come up before guests** → the NODE phase (step 1) runs before any VM exists. The inventory no longer depends on created guests, so it renders standalone.
- **The share must exist before you download into it** → NODE phase (step 1) before the restore (step 2).
- **Guest disks need `WD4TB`** → the GUEST phase (step 3) runs *after* the NODE phase created the pool/datastore.
- The **apps must not start before the data is in place** → restore (step 2) before the GUEST phase (step 3).
- The **restore is decoupled** from Ansible → you can pause at step 2 indefinitely.

---

## Known gaps
- **AWS OpenTofu state is local** (`*.tfstate` gitignored). On a fresh control machine, `tofu apply aws_kyoto` would try to *create* resources that already exist in AWS → fails without an import. Needs a remote backend or an import runbook (tracked in `planning/BACKLOG.md`).
- **The offsite backup must exist** — the first backup must have run before a DR restore is possible.
- **The crypt password must be recoverable** (vault **and** a password manager).
- **Backup timers are enabled before restore** — `task apply:node` starts the rclone/ZFS timers in step 1, but data is only restored in step 2. Pause them manually during step 2; consider deferring timer enablement in the role until after restore.
