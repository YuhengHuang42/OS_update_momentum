#!/bin/bash
# After Ubuntu 22.04 is installed: point the Lambda apt source at jammy and
# keep nvidia-driver-570 at 570.207. Does not install nvidia-driver-580.
#
# Usage:
#   sudo bash 12-jammy-post.sh --yes
#   sudo bash 12-jammy-post.sh --yes --start-containers
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"
# shellcheck source=jammy.sh
source "$BASE/jammy.sh"

YES=0
START=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    --start-containers) START=1 ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if [[ "$YES" -ne 1 ]]; then
  cat <<EOF
Points archive.lambdalabs.com at jammy and installs nvidia-driver-570 570.207
if the release upgrade removed it. Does not install nvidia-driver-580.
Does not re-enable the Docker, Chrome, or NVIDIA container-toolkit apt lists.

  sudo bash $BASE/12-jammy-post.sh --yes

Pass --start-containers to docker start names saved by 11-jammy-upgrade.sh.
Missing names, including a removed container, are skipped.
EOF
  exit 0
fi

need_root
mkdir -p "$STATE" "$LOGDIR"
exec > >(tee -a "$LOGDIR/12-jammy-post.log") 2>&1

log "Jammy post-upgrade"
jammy_require_jammy
rm -f /etc/apt/preferences.d/gpu-driver-upgrade-jammy
log "Removed the temporary apt pins from the 20.04 update step"
jammy_point_lambda_at_jammy
apt-get update

driver_pkg="$(dpkg-query -W -f='${Version}' nvidia-driver-570 2>/dev/null || true)"
log "Installed nvidia-driver-570: ${driver_pkg:-not installed}"
if [[ "$driver_pkg" != 570.207-* ]]; then
  log "Installing nvidia-driver-570 570.207 from the Lambda jammy repo"
  apt-get install -y "${APT_OPTS[@]}" nvidia-driver-570
  driver_pkg="$(dpkg-query -W -f='${Version}' nvidia-driver-570)"
  [[ "$driver_pkg" == 570.207-* ]] || die "expected nvidia-driver-570 570.207, got $driver_pkg"
fi

loaded="$(jammy_loaded_driver || true)"
log "Loaded driver: ${loaded:-none}. A reboot is required before a newly installed module is the running driver."
if [[ "$loaded" != 570.* && ! -f /var/run/reboot-required ]]; then
  die "loaded driver is '${loaded:-none}' and no reboot is pending"
fi

log "Third-party lists under /etc/apt/sources.list.d stay disabled if the upgrader commented them out."
log "Chrome stays disabled. Its signing key is missing."
log "nvidia-driver-580 is available from Lambda jammy and is not installed by this script."

if [[ "$START" -eq 1 && -s "$STATE/jammy-stopped-containers.txt" ]]; then
  mapfile -t names < <(awk 'NF {print}' "$STATE/jammy-stopped-containers.txt")
  for name in "${names[@]}"; do
    if docker inspect "$name" >/dev/null 2>&1; then
      log "Starting $name"
      docker start "$name" || log "WARN: docker start $name failed"
    else
      log "Skipping $name; that container is not installed"
    fi
  done
fi

log "Jammy post-upgrade finished."
