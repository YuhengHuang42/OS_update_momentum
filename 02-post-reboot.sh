#!/bin/bash
# After the 570.207 reboot: upgrade the NVIDIA container toolkit from the
# Lambda repo, restart Docker, and start the containers 01 stopped.
# A container that bind-mounts a missing /mnt/data/public is cloned without
# that bind. The original container is renamed and kept.
#
# Usage:
#   sudo bash 02-post-reboot.sh --yes
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"

YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if [[ "$YES" -ne 1 ]]; then
  cat <<EOF
Checks nvidia-smi for driver 570, upgrades nvidia-container-toolkit to the
Lambda 1.18.1 packages, restarts docker, and starts containers listed in
$STATE/stopped-containers.txt.

  sudo bash $BASE/02-post-reboot.sh --yes
EOF
  exit 0
fi

need_root
mkdir -p "$LOGDIR"
exec > >(tee -a "$LOGDIR/02-post-reboot.log") 2>&1

log "Checking the loaded driver"
nvidia-smi | tee "$STATE/post-reboot-nvidia-smi.txt" || true
driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | awk 'NR==1{print; exit}' || true)"
log "Loaded driver: ${driver:-none}"
if [[ "$driver" != 570.* ]]; then
  die "expected driver 570.x after reboot, got '${driver:-none}'. From the console run: sudo bash $BASE/99-rollback-to-535.sh --yes"
fi
gpu_count="$(nvidia-smi -L | wc -l)"
log "GPU count: $gpu_count"
[[ "$gpu_count" -eq 4 ]] || log "WARN: expected 4 GPUs"

log "Upgrading NVIDIA container toolkit packages only"
apt-get update
apt-get install -y --only-upgrade "${APT_OPTS[@]}" \
  nvidia-container-toolkit \
  nvidia-container-toolkit-base \
  libnvidia-container1 \
  libnvidia-container-tools \
  nvidia-docker2
dpkg-query -W -f='${Package} ${Version}\n' \
  nvidia-container-toolkit libnvidia-container1 nvidia-docker2 \
  | tee "$STATE/toolkit-after.txt"

log "Restarting docker"
systemctl restart docker

list="$STATE/stopped-containers.txt"
failed=()
if [[ -s "$list" ]]; then
  mapfile -t names < <(awk 'NF {print}' "$list")
  if [[ ${#names[@]} -eq 0 ]]; then
    log "Container list is empty. Nothing was started by this script."
  else
    log "Starting containers stopped before reboot: ${names[*]}"
    for name in "${names[@]}"; do
      if docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null | grep -qx true; then
        log "$name is already running"
        continue
      fi
      err="$(docker start "$name" 2>&1)" && { log "Started $name"; continue; }
      log "docker start $name failed: $err"
      if grep -q '/mnt/data/public' <<<"$err"; then
        log "Cloning $name without /mnt/data/public. The CIFS share //192.168.0.224/data is not mounted, so that bind has no source. The original container is kept."
        if python3 "$BASE/recreate-without-bind.py" "$name" /mnt/data/public; then
          log "Started $name without /mnt/data/public"
        else
          failed+=("$name")
        fi
      else
        failed+=("$name")
      fi
    done
  fi
else
  log "No container list in $list. Nothing was started by this script."
fi

log "nvidia-smi inside running containers"
mapfile -t running < <(docker ps --format '{{.Names}}')
for name in "${running[@]}"; do
  if docker exec "$name" sh -c 'command -v nvidia-smi >/dev/null 2>&1'; then
    log "---- $name ----"
    docker exec "$name" nvidia-smi || log "WARN: nvidia-smi failed in $name"
  else
    log "$name has no nvidia-smi binary"
  fi
done

log "Host driver is $driver. Container toolkit upgrade and docker restart are done."
log "vLLM can be upgraded inside the container from here."
if [[ ${#failed[@]} -gt 0 ]]; then
  die "could not start: ${failed[*]}"
fi
