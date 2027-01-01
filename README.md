# Self-Managing Kubernetes Homelab with ArgoCD

A local homelab Kubernetes cluster managed with ArgoCD using the [app-of-apps pattern](https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/).

## Repository Layout

```
argocd/
  app-of-apps.yaml          # root application — discovers everything under argocd/
  applications/
    setup/                  # ArgoCD Application CRs for platform services
    external/               # ArgoCD Application CRs for externally-facing apps
    internal/               # ArgoCD Application CRs for internal services
  projects/                 # ArgoCD AppProject definitions with namespace scoping
configs/
  setup/                    # Helm values and manifests for platform services
  external/                 # Helm values and manifests for external apps
  internal/                 # Helm values and manifests for internal apps
scripts/
  k3d-healthcheck.sh        # Cluster health check; repairs flannel IP drift and corrupted k3d LB proxy upstreams
  pvc-backup.sh             # Back up and restore PVC data (cold backups; pauses the ArgoCD controller)
k3d-bootstrap/
  k3d-config.yaml           # k3d cluster definition (nodes, serverlb port mappings)
  com.homelab.k3d-healthcheck.plist  # LaunchAgent running the health check at login and hourly
```

## ArgoCD Model

`app-of-apps` recursively discovers all manifests under `argocd/` and manages them automatically. ArgoCD `Application` CRs live in the `argocd` namespace; workloads deploy into their own isolated namespaces.

Each project is scoped to its expected namespaces:

| Project | Namespaces |
|---------|------------|
| `setup` | `argocd`, `cert-manager`, `external-secrets`, `kube-system`, `monitoring`, `traefik` |
| `external` | `seerr`, `doplarr` |
| `internal` | `bazarr`, `maintainerr`, `prowlarr`, `radarr`, `recyclarr`, `sonarr`, `unpackerr` |

The `default` project intentionally uses wildcard source/destination/resource permissions — it exists solely to host the `app-of-apps` root Application and requires broad access to bootstrap everything else.

## Applications

### Setup

| App | Description |
|-----|-------------|
| [argocd](https://argoproj.github.io/cd/) | GitOps controller — self-manages from this repo |
| [cert-manager](https://cert-manager.io/) | TLS certificates via mkcert (self-signed CA) |
| [external-secrets](https://external-secrets.io/) | Syncs secrets from Infisical Cloud into Kubernetes |
| external-secrets-store | Deploys the Infisical `ClusterSecretStore` that backs ESO (plain manifests, no chart) |
| [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack) | Observability — Prometheus, Grafana, Alertmanager, node-exporter, kube-state-metrics |
| [loki](https://grafana.com/oss/loki/) | Log aggregation (single-binary, filesystem storage, 14-day retention) |
| [alloy](https://grafana.com/docs/alloy/) | DaemonSet log collector — ships pod logs to Loki (Promtail successor) |
| [traefik](https://traefik.io/) | Ingress controller (DaemonSet), default IngressClass, HTTP→HTTPS redirect |
| [sealed-secrets](https://github.com/bitnami-labs/sealed-secrets) | Encrypts secrets for safe storage in Git |

### External

| App | Description |
|-----|-------------|
| [seerr](https://seerr.dev/) | Media request portal and discovery (Overseerr/Jellyseerr successor) |
| [doplarr](https://github.com/activexray/doplarr_rs) | Discord slash-command bot for requesting movies and TV shows via Seerr |

### Internal

| App | Description |
|-----|-------------|
| [bazarr](https://www.bazarr.media/) | Automatic subtitle management |
| [maintainerr](https://github.com/Maintainerr/Maintainerr) | Rule-based media cleanup and rotation for Plex/Jellyfin libraries |
| [prowlarr](https://prowlarr.com/) | Indexer manager — syncs indexers to Radarr and Sonarr |
| [radarr](https://radarr.video/) | Movie library automation (root: `/homelab-storage/movies`) |
| [recyclarr](https://recyclarr.dev/) | Scheduled CronJob — syncs [Trash Guides](https://trash-guides.info/) quality definitions, custom formats, and profiles into Radarr/Sonarr |
| [sonarr](https://sonarr.tv/) | TV series library automation (root: `/homelab-storage/tv`) |
| [unpackerr](https://github.com/unpackerr/unpackerr) | Unpacks completed downloads and notifies Radarr/Sonarr |

## Bootstrapping

Prerequisite: a running Kubernetes cluster with a CNI.

```bash
# Deploy ArgoCD. Four "ensure CRDs are installed first" errors are expected;
# see k3d-bootstrap/README.md, Step 6
kubectl apply --server-side --force-conflicts -k configs/setup/argocd/

# Deploy the root app-of-apps — ArgoCD will take over from here
kubectl apply -f argocd/app-of-apps.yaml -n argocd
```

All other applications are deployed automatically. Changes pushed to `main` are reconciled on the next ArgoCD sync cycle.

## Updates

Versions are pinned in `argocd/applications/` (charts) and `configs/` (images). [Renovate](https://docs.renovatebot.com/) checks them weekly and opens pull requests; it never merges. Merging deploys, because ArgoCD syncs `main`. Settings: `.github/renovate.json5`.

Two need more than a merge, so they only appear on Renovate's dashboard issue:

- **k3s**: rebuild the cluster with [k3d-bootstrap/README.md](k3d-bootstrap/README.md).
- **ArgoCD**: replace all of `configs/setup/argocd/base/argocd-install.yaml` with the new release's `manifests/ha/install.yaml`, keeping the header comment.

## Accessing Services

All ingress endpoints use HTTPS with mkcert-issued certificates.

| Service | URL |
|---------|-----|
| ArgoCD | `https://argocd.homelab.local` |
| Grafana | `https://grafana.homelab.local` |
| Prometheus | `https://prometheus.homelab.local` |
| Alertmanager | `https://alertmanager.homelab.local` |
| Seerr | `https://seerr.homelab.local` |
| Maintainerr | `https://maintainerr.homelab.local` |
| Sonarr | `https://sonarr.homelab.local` |
| Radarr | `https://radarr.homelab.local` |
| Bazarr | `https://bazarr.homelab.local` |
| Prowlarr | `https://prowlarr.homelab.local` |

Bazarr, Maintainerr, Prometheus and Alertmanager have no login of their own, so Traefik puts a shared basic-auth login in front of them (`configs/setup/traefik/configs/admin-auth.yaml`). The credentials are `traefik_admin_auth` in Infisical, in `user:bcrypt-hash` format (`htpasswd -nB <user>`). To protect another app, add this Ingress annotation:

```yaml
traefik.ingress.kubernetes.io/router.middlewares: traefik-admin-auth@kubernetescrd
```

In-cluster callers use Service URLs and are not affected.

Initial ArgoCD admin password (no longer valid once it has been changed, or after a rebuild that restored the old login):

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
```

## DNS Setup (macOS)

Host traffic reaches the apps through the k3d serverlb (localhost:80/443), then k3s's built-in ServiceLB, then Traefik. Do **not** create an `/etc/resolver/homelab.local` file pointing at node IPs: they drift when Docker reassigns addresses after a reboot.

Add `/etc/hosts` entries pointing each `*.homelab.local` hostname to **`127.0.0.1`**. The k3d serverlb publishes ports 80/443 to localhost (see `k3d-bootstrap/k3d-config.yaml`), and Traefik routes by SNI/Host header — so localhost works for every app and never drifts across reboots or IP reshuffles:

```
127.0.0.1 argocd.homelab.local
127.0.0.1 radarr.homelab.local
# ... one line per app
```

After editing:

```bash
sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder
```

## Secrets

Two systems manage secrets in an intentional two-layer pattern:

- **[Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets)** — bootstrap layer. Encrypts secrets with the cluster's sealing key for safe Git storage. Used to store the Infisical credentials that ESO needs to start.
- **[External Secrets Operator](https://external-secrets.io/)** + **[Infisical Cloud](https://infisical.com/)** — runtime layer. Once ESO is running, it fetches all other secrets from Infisical Cloud and creates Kubernetes `Secret` objects. Secrets refresh every 15 minutes.

> If you fork this repository, you will need to provision your own Infisical secrets and re-seal any Sealed Secret resources with your own cluster key.

## Doplarr

Doplarr is a Discord slash-command bot that forwards requests to Seerr via Discord slash commands (`/request`). It has no web UI — configuration is via environment variables in `configs/external/doplarr/values.yaml` (deployed with the bjw-s `app-template` chart like the other apps); the Discord bot token and Seerr API key come from Infisical via an `ExternalSecret`. Users must have their Discord ID linked in Seerr (Users → Edit → Discord ID) for requests to be attributed correctly.

## Recyclarr

Recyclarr keeps Radarr and Sonarr aligned with [Trash Guides](https://trash-guides.info/) recommendations. It has no web UI — it runs as a monthly Kubernetes `CronJob` (04:00 on the 1st) that executes `recyclarr sync`, pulling quality definitions, custom formats, and quality profiles from the Trash Guides config templates. The Radarr/Sonarr API keys come from Infisical via an `ExternalSecret`; the TRaSH config files (generated with 8.x `config create -t`) are a `ConfigMap` mounted into the job. Since 9.x, Recyclarr is a server plus a CLI; each run starts a temporary server inside the job and stops it when the sync ends.

The current setup applies the **HD-tier** profiles (Radarr: *HD Bluray + WEB*; Sonarr: *WEB-1080p*) — 720p/1080p only, no 4K/Remux. To apply changes immediately instead of waiting for the schedule:

```bash
kubectl -n recyclarr create job --from=cronjob/recyclarr recyclarr-manual
kubectl -n recyclarr logs job/recyclarr-manual
```

## Monitoring

Cluster and workload observability is provided by `kube-prometheus-stack` (metrics) plus `loki` + `alloy` (logs), all in the `monitoring` namespace. Grafana is the single pane of glass — it ships pre-loaded with the kube-prometheus dashboards and is wired to both the bundled Prometheus datasource and Loki for logs.

Grafana's admin login comes from Infisical (`grafana_user`, `grafana_password`) through the `grafana-admin` ExternalSecret. Rotate it in Infisical; to read the current password:

```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath="{.data.admin-password}" | base64 -d
```

Notes specific to this cluster:

- **k3s control plane** — `kubeControllerManager`, `kubeScheduler`, `kubeProxy`, and `kubeEtcd` scrape targets are disabled in `values.yaml`; k3s bundles them into one process and does not expose their metrics, so leaving them on creates permanently-down targets and noisy alerts.
- **Retention** — Prometheus keeps 15 days *or* 18 GB (whichever comes first, via `retentionSize`); Loki keeps 14 days. Storage plateaus once those windows fill (~33 Gi provisioned across the four PVCs, ~23 GB of actual data at steady state).
- **Logs** — Alloy reads pod logs through the Kubernetes API (no host mounts) and pushes to Loki's gateway. Query them in Grafana via **Explore → Loki**, e.g. `{namespace="sonarr"}`.

The `grafana`, `prometheus` and `alertmanager` hostnames need `/etc/hosts` entries like every other app — see [DNS Setup](#dns-setup-macos).

### Alerts

Alerts go to a Discord channel. The webhook URL is `discord_alerts_webhook_url` in Infisical.

- **Alertmanager** sends `warning` and `critical` alerts, plus a message when they resolve. Everything else, including the always-firing `Watchdog`, goes to the `null` receiver. Routing is the `AlertmanagerConfig` in `configs/setup/kube-prometheus-stack/configs/alertmanager-discord-config.yaml`; don't use `webhook_url_file` in the raw Alertmanager config, because prometheus-operator v0.93.1 rejects it.
- **Radarr and Sonarr** report health errors, such as losing qBittorrent or every indexer, and when they clear. This is set in each app (Settings → Connect → "Discord health"), not in Git; PVC backups include it. Each app stores its own copy of the webhook URL, so update both if it changes.
- **ArgoCD notifications** sends a message when any Application fails to sync, cannot be loaded (sync status `Unknown`) or becomes `Degraded` (`argocd-notifications-cm` in `configs/setup/argocd/overlay/argocd-install.yaml`).

### Health probes and limits

The media apps with a web endpoint have startup, liveness and readiness probes, and memory limits sized from 14 days of usage. Seerr probes `/api/v1/settings/public` because `/api/v1/status` calls GitHub. Doplarr has no probe.

## Cluster Recovery

If the k3d cluster is restarted and nodes lose connectivity (flannel IP drift, stale taints, etc.), `scripts/k3d-healthcheck.sh` detects and corrects flannel annotation mismatches, verifies node readiness, and repairs the serverlb proxy config corrupted by the k3d v5.9.0 bug (duplicate upstream entries, and agent nodes listed in the 6443 API upstream). Its last resort is a full cluster restart, which it only does after re-checking for 2 minutes and confirming from inside the node that the API is really down. It runs automatically via a macOS LaunchAgent, at login and hourly. To trigger it manually:

```bash
bash scripts/k3d-healthcheck.sh
```

