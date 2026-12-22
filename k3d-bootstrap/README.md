# k3d Bootstrap & Upgrade Guide

This folder contains the cluster configuration for the `homelab` k3d cluster.

**k3d has no rolling upgrade.** Upgrading k3s requires deleting and recreating the cluster. Because PVC data lives inside Docker containers (not on the host), it must be backed up first.

---

## Cluster topology

| Role | Count | Image |
|------|-------|-------|
| Server | 1 | `rancher/k3s:v1.37.4-k3s1` (see `k3d-config.yaml`) |
| Agent | 0 | add later with `k3d node create` if needed |

Host mounts:
- `/Users/daneko/homelab-storage` → `/homelab-storage` on all nodes (media, downloads)

PVC data (app configs, databases) lives at `/var/lib/rancher/k3s/storage/` **inside** the node container. If you add nodes, each volume lives on whichever node its pod was first scheduled to. It is all lost on `k3d cluster delete`.

---

## Pre-delete checklist

Run through this before deleting the cluster. Each item covers something that lives only in the cluster and is not recoverable from Git or Infisical.

```
[ ] 1. Back up PVC data          (Step 1)
[ ] 2. Back up Sealed Secrets keys  (Step 1)
[ ] 3. Confirm mkcert CA is on Mac  (Step 1)
[ ] 4. Pause the healthcheck agent  (Step 3)
[ ] 5. Save the ArgoCD login        (Step 1, or the password resets)
```

---

## Step 1 — Back up cluster state

### PVC data

```bash
cd /Users/daneko/devops/homelabx/homelab
./scripts/pvc-backup.sh backup
```

This scales down all apps cleanly, backs up the app PVCs to `~/homelab-pvc-backup/<timestamp>/`, then scales apps back up. Monitoring data (Prometheus, Loki, Grafana, Alertmanager) is not included. These PVCs are:

| PVC | Namespace | Contents |
|-----|-----------|----------|
| `sonarr` | sonarr | Sonarr DB + config |
| `radarr` | radarr | Radarr DB + config |
| `bazarr` | bazarr | Bazarr DB + config |
| `prowlarr` | prowlarr | Prowlarr DB + config |
| `seerr` | seerr | Seerr DB + config |
| `maintainerr` | maintainerr | Maintainerr DB + config |

To see existing backups: `./scripts/pvc-backup.sh list`

Expect about a minute of downtime for these apps. Rehearsed 2026-12-22 in a throwaway cluster: a backup and restore of all six returned identical files and databases.

**Not backed up by the script:** Prometheus metrics, Loki logs, Grafana's database and Alertmanager silences. They start empty after a rebuild; dashboards, data sources and alert routing come back from Git. To keep them, pause ArgoCD, stop the monitoring apps, and `tar` their folders out of the node container (`/var/lib/rancher/k3s/storage/<pv>_*`). Reverse that once the new cluster has synced. This worked on 2026-12-22: 17 GB, about 2 minutes to copy and verify, 25 seconds to restore.

**ArgoCD login:** the admin password lives only in the cluster, so a rebuild resets it. Save it first:

```bash
(umask 077; kubectl get secret argocd-secret -n argocd -o json \
  | jq '{data: (.data | {"admin.password", "admin.passwordMtime", "server.secretkey"})}' \
  > ~/homelab-pvc-backup/argocd-login.json)
```

### Sealed Secrets keys

The sealed-secrets controller uses a private key to decrypt SealedSecrets. A new cluster generates a new key, making all existing SealedSecrets unreadable — including `external-secrets/infisical-auth`, which bootstraps the entire secrets chain.

```bash
kubectl get secret -n kube-system \
  -l sealedsecrets.bitnami.com/sealed-secrets-key \
  -o yaml > ~/homelab-pvc-backup/sealed-secrets-keys.yaml
chmod 600 ~/homelab-pvc-backup/sealed-secrets-keys.yaml
```

> Do not commit this file — it contains private key material.
>
> Re-export it every time: the controller adds a new key every 30 days, and an old copy cannot open anything sealed since.

### mkcert CA

The `mkcert-ca-secret` in cert-manager is the CA that signs all `*.homelab.local` TLS certs. It is stored in the repo as a SealedSecret (sealed with the Mac's mkcert CA), so it is restored automatically by the app-of-apps sync once the sealed-secrets keys are in place (Step 5).

The CA key also lives on your Mac — confirm it is present before deleting the cluster (useful if the SealedSecret path ever fails):

```bash
ls "$(mkcert -CAROOT)"
# Expected: rootCA-key.pem  rootCA.pem
```

> Do **not** pre-create the secret manually (`kubectl create secret tls mkcert-ca-secret ...`): a pre-existing plain Secret blocks the sealed-secrets controller from taking ownership, and the SealedSecret stays `failed`. If you did (e.g. following older docs), delete the plain secret and restart the controller so the SealedSecret recreates it:
>
> ```bash
> kubectl delete secret mkcert-ca-secret -n cert-manager
> kubectl rollout restart deploy/sealed-secrets-controller -n kube-system
> ```

### ArgoCD admin password (optional)

A fresh install generates a new `argocd-initial-admin-secret`. Note the current password if needed:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d && echo
```

---

## Step 2 — Update the k3s image tag

Edit `k3d-config.yaml` and bump the `image` field:

```yaml
image: rancher/k3s:v1.37.4-k3s1   # ← new version
```

Find available tags at: https://github.com/k3s-io/k3s/releases

---

## Step 3 — Delete the cluster

Pause the healthcheck agent first. It runs hourly, and if it fires while the new cluster's nodes are still starting it will try to "repair" them by restarting containers.

```bash
launchctl bootout gui/$(id -u)/com.homelab.k3d-healthcheck
k3d cluster delete homelab
```

This removes all k3d containers and their volumes. Your `/Users/daneko/homelab-storage` host mount and the backups from Step 1 are unaffected.

---

## Step 4 — Recreate the cluster

```bash
cd /Users/daneko/devops/homelabx/homelab
k3d cluster create --config k3d-bootstrap/k3d-config.yaml
```

k3d updates your kubeconfig automatically. **Known k3d 5.9 bug:** despite the config pinning 6443 to host port `60070`, the kubeconfig gets `https://0.0.0.0:<random-port>`, which is a dead endpoint. After every recreate, run:

```bash
kubectl config set-cluster k3d-homelab --server=https://127.0.0.1:60070
```

---

## Step 5 — Restore secrets (before ArgoCD)

These must be in place before ArgoCD syncs, otherwise cert-manager and sealed-secrets will initialise with fresh state and the restore becomes harder.

### Sealed Secrets keys

```bash
kubectl apply -f ~/homelab-pvc-backup/sealed-secrets-keys.yaml
```

The mkcert CA needs no manual step — the repo's `mkcert-ca-secret` SealedSecret (ns `cert-manager`) restores it during the Step 6 sync. See the warning in Step 1 if you ever pre-create it manually.

---

## Step 6 — Bootstrap ArgoCD

```bash
# Install ArgoCD. --server-side is required: the ApplicationSet CRD is too big
# for a normal apply ("metadata.annotations: Too long").
kubectl apply --server-side --force-conflicts -k configs/setup/argocd

# ^ Exits 1 with four expected errors ("ensure CRDs are installed first" or
#   "could not find the requested resource"): one Certificate, one ExternalSecret, two IngressRouteTCP.
#   Their CRDs arrive with cert-manager, ESO and Traefik, and ArgoCD then
#   creates all four itself. Any other error is a real problem.

# Wait for ArgoCD to come up
kubectl rollout status deploy/argocd-server -n argocd --timeout=5m

# Keep the old admin password (saved in Step 1); skip to get a new one
kubectl patch secret argocd-secret -n argocd --type merge --patch-file ~/homelab-pvc-backup/argocd-login.json
kubectl rollout restart deploy/argocd-server -n argocd

# Apply the app-of-apps — ArgoCD syncs everything else automatically
kubectl apply -n argocd -f argocd/app-of-apps.yaml
```

The sealed-secrets controller needs no restart: the keys were applied in Step 5, so it picks them up on first start when ArgoCD deploys it.

ArgoCD will pick up all applications and begin syncing. All apps have automated sync with prune and self-heal enabled, so everything converges without intervention.

Allow about 5 minutes. Doplarr crash-loops with `403 Forbidden` until Step 7, because the blank Sonarr and Radarr don't know its API keys yet.

---

## Step 7 — Restore PVC data

Wait for ArgoCD to sync and pods to reach `Running` or `Pending` state (PVCs must exist before restoring), then:

```bash
cd /Users/daneko/devops/homelabx/homelab
./scripts/pvc-backup.sh restore ~/homelab-pvc-backup/<timestamp>
```

The script scales apps down, restores each PVC from the backup, then scales back up. It skips any PVC that doesn't exist yet and prints a warning — re-run after ArgoCD finishes syncing if needed.

> Backups from 2026-12-12 or earlier hold the old qBittorrent address. After restoring one, set the download client host in Radarr and Sonarr to `host.docker.internal`.

---

## Step 8 — Verify

```bash
# All nodes ready
kubectl get nodes

# All apps healthy in ArgoCD
kubectl get applications -n argocd

# Run the healthcheck script
bash scripts/k3d-healthcheck.sh

# Turn the hourly healthcheck agent back on (paused in Step 3)
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.homelab.k3d-healthcheck.plist
```

---

## macOS system setup (after new machine or Docker reset)

These are not in git and must be recreated manually:

**DNS** (`/etc/hosts`):

Point each `*.homelab.local` hostname at `127.0.0.1` — the k3d serverlb publishes
80/443 to localhost and Traefik routes by hostname, so entries never drift when
Docker reassigns container IPs. See the top-level README's [DNS Setup](../README.md#dns-setup-macos).

```bash
sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder   # after editing /etc/hosts
```

> Do **not** create `/etc/resolver/homelab.local` pointing at node IPs — they
> drift across reboots. If such a file exists, remove it:
> `sudo rm /etc/resolver/homelab.local`

**Auto-heal LaunchAgent** (`com.homelab.k3d-healthcheck`):

After a machine reboot, Docker restarts the k3d node containers in parallel with no
ordering, which can leave an agent's kubelet wedged (`NotReady` / "Kubelet stopped
posting node status"). Every app with a pod on that node then sits `Progressing` in
ArgoCD. `scripts/k3d-healthcheck.sh` detects and repairs this; the LaunchAgent runs it
at login and hourly.

```bash
# Install / update from the tracked copy
cp k3d-bootstrap/com.homelab.k3d-healthcheck.plist ~/Library/LaunchAgents/
launchctl bootout gui/$(id -u)/com.homelab.k3d-healthcheck 2>/dev/null || true
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.homelab.k3d-healthcheck.plist
launchctl kickstart -k gui/$(id -u)/com.homelab.k3d-healthcheck   # run once now

# Verify it ran (runs > 0, last exit code = 0)
launchctl print gui/$(id -u)/com.homelab.k3d-healthcheck | grep -E 'runs|last exit'
tail ~/Library/Logs/k3d-healthcheck.log
```

> The plist hard-codes the absolute path to `k3d-healthcheck.sh`. **If you move this
> repo, re-run the install block above** — a stale path fails silently and self-healing
> stops (check `~/Library/Logs/k3d-healthcheck.launchd.log` for "No such file").

---

## First-time cluster creation (no existing cluster)

If you are setting up from scratch with no backup to restore, skip Steps 1, 5, and 7:

```bash
k3d cluster create --config k3d-bootstrap/k3d-config.yaml
# Fix the kubeconfig URL (k3d 5.9 bug, see Step 4)
kubectl config set-cluster k3d-homelab --server=https://127.0.0.1:60070
# Four "ensure CRDs are installed first" errors are expected, see Step 6
kubectl apply --server-side --force-conflicts -k configs/setup/argocd
kubectl rollout status deploy/argocd-server -n argocd --timeout=5m
kubectl apply -n argocd -f argocd/app-of-apps.yaml
```

ArgoCD will deploy everything. Apps will initialize fresh on their first run.
