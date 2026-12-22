#!/bin/bash

# PVC Backup and Restore Script
# Usage:
#   ./pvc-backup.sh backup           — backs up all PVCs to ~/homelab-pvc-backup/<date>/
#   ./pvc-backup.sh backup <dir>     — backs up to a specific directory
#   ./pvc-backup.sh restore <dir>    — restores all PVCs from a backup directory
#   ./pvc-backup.sh restore <dir> --yes  — same, skip the confirmation prompt
#   ./pvc-backup.sh list             — lists available backups
#   ./pvc-backup.sh prune <keep>     — keeps only the N most recent backups
#
# How it works: ArgoCD's selfHeal resurrects scaled-down deployments within
# seconds, so for the duration of backup/restore the script pauses the
# argocd-application-controller (scale to 0), scales the apps down to 0, and
# tars each PVC cold. The controller and apps are resumed on completion.
# Phase is tracked in the lock dir; if the script is killed mid-run, recover
# manually:
#   kubectl scale sts argocd-application-controller -n argocd --replicas=1
#   for ns in sonarr radarr bazarr prowlarr seerr maintainerr; do
#     kubectl scale deploy -n "$ns" --all --replicas=1; done
#   rm -rf ~/homelab-pvc-backup/.lock

set -euo pipefail

CLUSTER_NAME="homelab"
KUBE_CONTEXT="k3d-${CLUSTER_NAME}"
DEFAULT_BACKUP_ROOT="$HOME/homelab-pvc-backup"

# namespace:pvc-name pairs to back up
PVCS=(
  "sonarr:sonarr"
  "radarr:radarr"
  "bazarr:bazarr"
  "prowlarr:prowlarr"
  "seerr:seerr"
  "maintainerr:maintainerr"
)

log() {
  echo "[$(date +%H:%M:%S)] $1"
}

die() {
  echo "ERROR: $1" >&2
  exit 1
}

# --- lock: refuse concurrent runs (both would fight over scale down/up and
# the same PVCs). mkdir is atomic; if this script is killed -9 the lock
# survives and must be removed manually.
mkdir -p "$DEFAULT_BACKUP_ROOT"
LOCK_FILE="$DEFAULT_BACKUP_ROOT/.lock"
if ! mkdir "$LOCK_FILE" 2>/dev/null; then
  die "another pvc-backup.sh run is in progress (lock: $LOCK_FILE; remove it if you are sure)"
fi

# --- cleanup: remove any temp pods this run created, on any exit
TRACKED_PODS=()
ARGOCD_PAUSED=false
RESTORING=""   # set while a PVC is being wiped and refilled

cleanup() {
  if [[ -n "$RESTORING" ]]; then
    log "WARNING: interrupted while restoring $RESTORING. Its data is incomplete: run the restore again."
  fi
  for entry in "${TRACKED_PODS[@]:-}"; do
    [[ -n "$entry" ]] || continue
    local ns="${entry%%:*}" name="${entry##*:}"
    kubectl delete pod "$name" -n "$ns" --wait=false &>/dev/null || true
  done
  if [[ "$ARGOCD_PAUSED" == "true" ]]; then
    log "Resuming argocd-application-controller (left paused by this run)"
    kubectl scale sts argocd-application-controller -n argocd --replicas=1 2>/dev/null || true
  fi
  rm -rf "$LOCK_FILE" 2>/dev/null || true
}
trap cleanup EXIT
# Exit on a signal (which runs the EXIT trap). A handler that only cleans up would
# return to the loop and carry on with the next PVC.
trap 'exit 130' INT
trap 'exit 143' TERM

ensure_context() {
  kubectl config use-context "$KUBE_CONTEXT" &>/dev/null || die "Could not switch to context '$KUBE_CONTEXT'"
}

# Pause/resume the ArgoCD application controller.
# selfHeal resurrects scaled-down deployments within ~2s, so apps can only be
# scaled down while the controller is stopped. (The old `argocd app suspend`
# annotation is ignored by the ArgoCD v3.x controller — no suspend check in
# controller/appcontroller.go.)
pause_argocd() {
  log "Pausing argocd-application-controller (selfHeal would resurrect scaled apps)..."
  echo argocd-paused > "$LOCK_FILE/phase"
  ARGOCD_PAUSED=true   # before scaling, so an interruption here still resumes it
  kubectl scale sts argocd-application-controller -n argocd --replicas=0 || die "could not pause argocd-application-controller"
  kubectl wait --for=delete pod -l app.kubernetes.io/name=argocd-application-controller -n argocd --timeout=90s 2>/dev/null || true
}

resume_argocd() {
  [[ "$ARGOCD_PAUSED" == "true" ]] || return 0
  log "Resuming argocd-application-controller..."
  echo argocd-resumed > "$LOCK_FILE/phase"
  kubectl scale sts argocd-application-controller -n argocd --replicas=1 || die "could not resume argocd-application-controller"
  sleep 3
  kubectl wait --for=condition=Ready pod -l app.kubernetes.io/name=argocd-application-controller -n argocd --timeout=120s 2>/dev/null || log "WARNING: argocd-application-controller not Ready yet"
  ARGOCD_PAUSED=false
}

# Scale all app deployments up or down
# Usage: scale_apps up|down
# Returns 1 if pods were still not in the expected state afterwards.
scale_apps() {
  local replicas=0
  [[ "$1" == "up" ]] && replicas=1

  log "$( [[ $replicas -eq 0 ]] && echo 'Scaling down' || echo 'Scaling up' ) all apps..."
  local failed=""
  for ns in sonarr radarr bazarr prowlarr seerr maintainerr; do
    kubectl scale deploy -n "$ns" --all --replicas="$replicas" 2>/dev/null || true
  done

  if [[ $replicas -eq 0 ]]; then
    log "Waiting for pods to terminate..."
    for ns in sonarr radarr bazarr prowlarr seerr maintainerr; do
      # "no pods" is the success case for a scale-down; only wait if pods exist
      if [[ -n "$(kubectl get pod -n "$ns" --no-headers 2>/dev/null | head -1)" ]]; then
        kubectl wait --for=delete pod --all -n "$ns" --timeout=120s 2>/dev/null || failed="$failed $ns"
      fi
    done
  else
    log "Waiting for pods to be ready..."
    for ns in sonarr radarr bazarr prowlarr seerr maintainerr; do
      kubectl wait --for=condition=Ready pod --all -n "$ns" --timeout=120s 2>/dev/null || failed="$failed $ns"
    done
  fi

  if [[ -n "$failed" ]]; then
    log "NOT in expected state:$failed"
    return 1
  fi
  return 0
}

# Spin up a temporary busybox pod mounting a PVC, run a command, then clean up
# Usage: with_pvc_pod <namespace> <pvc> <pod-name> <command...>
# Returns the exit code of the command (NOT of the pod cleanup).
with_pvc_pod() {
  local ns="$1" pvc="$2" pod="$3"
  shift 3

  kubectl apply -f - &>/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $ns
spec:
  restartPolicy: Never
  containers:
  - name: worker
    image: busybox
    command: ["sleep", "3600"]
    volumeMounts:
    - mountPath: /data
      name: pvc-data
  volumes:
  - name: pvc-data
    persistentVolumeClaim:
      claimName: $pvc
EOF
  TRACKED_PODS+=("$ns:$pod")

  if ! kubectl wait pod/"$pod" -n "$ns" --for=condition=Ready --timeout=60s &>/dev/null; then
    # stderr: callers redirect stdout into the archive
    log "  FAILED: pod $pod never became ready (ns $ns, pvc $pvc)" >&2
    kubectl delete pod "$pod" -n "$ns" --wait=false &>/dev/null
    return 1
  fi
  local rc=0
  kubectl exec -n "$ns" "$pod" -- "$@" || rc=$?
  kubectl delete pod "$pod" -n "$ns" --wait=false &>/dev/null
  return $rc
}

cmd_backup() {
  local backup_dir="${1:-$DEFAULT_BACKUP_ROOT/$(date +%Y%m%d_%H%M%S)}"
  mkdir -p "$backup_dir"

  log "Backup directory: $backup_dir"

  ensure_context
  pause_argocd
  if ! scale_apps down; then
    log "Aborting: refusing to tar databases while their apps are still running"
    scale_apps up || log "WARNING: some apps did not scale back up cleanly — check them"
    exit 1
  fi

  local failed=0
  for entry in "${PVCS[@]}"; do
    local ns="${entry%%:*}"
    local pvc="${entry##*:}"
    local outfile="$backup_dir/${ns}-${pvc}.tar.gz"
    log "Backing up $ns/$pvc -> $(basename "$outfile")"

    if with_pvc_pod "$ns" "$pvc" "pvc-backup-$$-${pvc}" \
        tar czf - -C /data . > "$outfile"; then
      # Full read of the archive: catches gzip/tar corruption and truncated writes
      if tar tzf "$outfile" >/dev/null 2>&1; then
        log "  OK ($(du -sh "$outfile" | cut -f1))"
        if command -v sha256sum >/dev/null 2>&1; then
          (cd "$backup_dir" && sha256sum "${ns}-${pvc}.tar.gz" >> SHA256SUMS)
        else
          (cd "$backup_dir" && shasum -a 256 "${ns}-${pvc}.tar.gz" >> SHA256SUMS)
        fi
      else
        log "  FAILED (corrupt archive): $ns/$pvc"
        rm -f "$outfile"
        failed=$((failed + 1))
      fi
    else
      log "  FAILED: $ns/$pvc"
      rm -f "$outfile"
      failed=$((failed + 1))
    fi
  done

  scale_apps up || log "WARNING: some apps did not become ready after backup — check them"
  resume_argocd

  echo ""
  if [[ $failed -eq 0 ]]; then
    log "Backup complete: $backup_dir"
    log "Total size: $(du -sh "$backup_dir" | cut -f1)"
  else
    log "Backup completed with $failed failure(s): $backup_dir"
    exit 1
  fi
}

cmd_restore() {
  local backup_dir="${1:-}"
  local yes_flag="${2:-}"
  [[ -z "$backup_dir" ]] && die "Usage: $0 restore <backup-dir> [--yes]"
  [[ -d "$backup_dir" ]] || die "Backup directory not found: $backup_dir"

  # Restore copies archives via the shared host mount (/homelab-storage) so the
  # pod reads from a file rather than stdin — stdin piping is unreliable for
  # large archives and silently truncates without error.
  local HOST_STORAGE="$HOME/homelab-storage"           # host-side path
  local NODE_STORAGE="/homelab-storage"                # in-cluster view of HOST_STORAGE
  STAGING="$HOST_STORAGE/.pvc-restore-staging"   # global: referenced by the EXIT trap

  ensure_context

  log "Restoring from: $backup_dir"
  log ""
  log "NOTE: PVCs must already exist (ArgoCD must have synced and pods must have"
  log "      been scheduled at least once). The script pauses ArgoCD and scales"
  log "      the apps down itself; --yes skips the prompt for unattended runs."
  echo ""
  if [[ "$yes_flag" != "--yes" ]]; then
    log "This will WIPE the listed PVCs and replace them from the backup."
    local confirm=""
    read -r -p "Continue? [y/N] " confirm || {
      log "Aborted (stdin not interactive; pass --yes to skip the prompt)."
      exit 1
    }
    [[ "$confirm" =~ ^[Yy]$ ]] || { log "Aborted."; exit 1; }
  fi

  # Check every archive before touching anything (older backups have no checksums)
  if [[ -f "$backup_dir/SHA256SUMS" ]]; then
    log "Verifying checksums..."
    (cd "$backup_dir" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1) \
      || die "checksum mismatch or missing archive in $backup_dir — nothing was changed"
  fi

  mkdir -p "$STAGING"
  trap 'rm -rf "${STAGING:-}"; cleanup' EXIT

  pause_argocd
  if ! scale_apps down; then
    log "Aborting: refusing to restore over PVCs while their apps are still running"
    scale_apps up || log "WARNING: some apps did not scale back up cleanly — check them"
    exit 1
  fi

  local failed=0 skipped=""
  for entry in "${PVCS[@]}"; do
    local ns="${entry%%:*}"
    local pvc="${entry##*:}"
    local infile="$backup_dir/${ns}-${pvc}.tar.gz"

    if [[ ! -f "$infile" ]]; then
      log "Skipping $ns/$pvc — no backup file found"
      skipped="$skipped $ns"
      continue
    fi

    if ! kubectl get pvc "$pvc" -n "$ns" &>/dev/null; then
      log "  SKIPPED: PVC $pvc not found in namespace $ns — sync ArgoCD first"
      failed=$((failed + 1))
      continue
    fi

    log "Restoring $ns/$pvc from $(basename "$infile")..."

    local staged="$STAGING/${ns}-${pvc}.tar.gz"
    cp "$infile" "$staged"

    local pod="pvc-restore-$$-${pvc}"
    TRACKED_PODS+=("$ns:$pod")
    kubectl apply -f - &>/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $ns
spec:
  restartPolicy: Never
  containers:
  - name: restore
    image: busybox
    command: ["sleep", "600"]
    volumeMounts:
    - mountPath: /data
      name: pvc-data
    - mountPath: /staging
      name: host-staging
  volumes:
  - name: pvc-data
    persistentVolumeClaim:
      claimName: $pvc
  - name: host-staging
    hostPath:
      path: $NODE_STORAGE/.pvc-restore-staging
      type: Directory
EOF

    if kubectl wait pod/"$pod" -n "$ns" --for=condition=Ready --timeout=60s &>/dev/null; then
      RESTORING="$ns/$pvc"
      # Keep any *.db-wal: if the app was killed rather than stopped cleanly, it
      # holds committed changes that are not in the .db file yet. SQLite rebuilds
      # the *.db-shm index from it on first open.
      if kubectl exec -n "$ns" "$pod" -- sh -c "
        tar tzf /staging/${ns}-${pvc}.tar.gz >/dev/null &&
        rm -rf /data/* /data/.[^.]* 2>/dev/null &&
        tar xzf /staging/${ns}-${pvc}.tar.gz -C /data &&
        rm -f /data/*.db-shm /data/*.pid
      "; then
        log "  OK"
      else
        log "  FAILED: $ns/$pvc (archive verified before wiping the PVC)"
        failed=$((failed + 1))
      fi
      RESTORING=""
    else
      log "  FAILED: restore pod never became ready for $ns/$pvc"
      failed=$((failed + 1))
    fi

    kubectl delete pod "$pod" -n "$ns" --wait=false &>/dev/null
    rm -f "$staged"
  done

  scale_apps up || log "WARNING: some apps did not come back up cleanly — check them"
  resume_argocd

  echo ""
  [[ -z "$skipped" ]] || log "NOT restored (no archive in this backup):$skipped"
  if [[ $failed -eq 0 ]]; then
    log "Restore complete."
  else
    log "Restore completed with $failed failure(s)."
    exit 1
  fi
}

cmd_list() {
  if [[ ! -d "$DEFAULT_BACKUP_ROOT" ]]; then
    echo "No backups found at $DEFAULT_BACKUP_ROOT"
    exit 0
  fi
  echo "Available backups in $DEFAULT_BACKUP_ROOT:"
  for d in "$DEFAULT_BACKUP_ROOT"/*/; do
    [[ -d "$d" ]] || continue
    local size
    size=$(du -sh "$d" 2>/dev/null | cut -f1)
    echo "  $(basename "$d")  ($size)"
  done
}

cmd_prune() {
  local keep="${1:-7}"
  [[ "$keep" =~ ^[0-9]+$ ]] || die "keep must be a non-negative integer"
  [[ -d "$DEFAULT_BACKUP_ROOT" ]] || { log "Nothing to prune."; return 0; }
  local dirs=()
  while IFS= read -r d; do
    [[ -n "$d" ]] && dirs+=("$d")
  done < <(ls -1d "$DEFAULT_BACKUP_ROOT"/*/ 2>/dev/null | sort)
  local n=${#dirs[@]}
  if (( n <= keep )); then
    log "Nothing to prune ($n backup(s), keep $keep)."
    return 0
  fi
  for d in "${dirs[@]:0:n-keep}"; do
    log "Removing old backup: $d"
    rm -rf "$d"
  done
}

case "${1:-}" in
  backup)  cmd_backup "${2:-}" ;;
  restore) cmd_restore "${2:-}" "${3:-}" ;;
  list)    cmd_list ;;
  prune)   cmd_prune "${2:-7}" ;;
  *) echo "Usage: $0 backup [dir] | restore <dir> | list | prune <keep>"; exit 1 ;;
esac
