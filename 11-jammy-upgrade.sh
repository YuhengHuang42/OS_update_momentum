#!/bin/bash
# Upgrade this host from Ubuntu 20.04 to 22.04.
#
# Does not install nvidia-driver-580. Does not docker rm or recreate containers.
# Third-party apt sources are left disabled for 12-jammy-post.sh.
#
# Usage:
#   sudo bash 11-jammy-upgrade.sh --yes --stop-containers
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"
# shellcheck source=jammy.sh
source "$BASE/jammy.sh"

YES=0
STOP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    --stop-containers) STOP=1 ;;
    -h|--help)
      sed -n '2,10p' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if [[ "$YES" -ne 1 ]]; then
  cat <<EOF
Upgrades Ubuntu 20.04 to 22.04 with do-release-upgrade.
Stops running containers only when --stop-containers is passed.
Does not remove containers. Does not install nvidia-driver-580.

Confirm console or IPMI access first. The upgrader can reboot, and SSH will drop.

  sudo bash $BASE/10-jammy-preflight.sh --yes
  sudo bash $BASE/11-jammy-upgrade.sh --yes --stop-containers

After the host is back on 22.04:
  sudo bash $BASE/12-jammy-post.sh --yes
EOF
  exit 0
fi

need_root
mkdir -p "$STATE" "$LOGDIR"
exec > >(tee -a "$LOGDIR/11-jammy-upgrade.log") 2>&1

log "Jammy upgrade"
jammy_require_focal
jammy_require_driver_570
jammy_refuse_compute_apps
jammy_require_disk
jammy_refuse_driver_hold
[[ -s "$STATE/jammy-preflight.txt" ]] \
  || die "run 10-jammy-preflight.sh --yes first"

if apt-mark showhold | grep -qx 'docker.io'; then
  log "Unholding docker.io so the 22.04 upgrade is not blocked by the 20.04 hold"
  apt-mark unhold docker.io
fi

mapfile -t running < <(docker ps --format '{{.Names}}')
if [[ ${#running[@]} -gt 0 && "$STOP" -ne 1 ]]; then
  log "Running containers: ${running[*]}"
  die "pass --stop-containers to docker stop them before the release upgrade"
fi
if [[ "$STOP" -eq 1 && ${#running[@]} -gt 0 ]]; then
  printf '%s\n' "${running[@]}" > "$STATE/jammy-stopped-containers.txt"
  log "Stopping containers with docker stop (not docker rm): ${running[*]}"
  docker stop "${running[@]}"
elif [[ -s "$STATE/jammy-stopped-containers.txt" ]]; then
  log "No running containers. Keeping the previously stopped list in $STATE/jammy-stopped-containers.txt"
else
  : > "$STATE/jammy-stopped-containers.txt"
  log "No running containers to stop"
fi

log "Installing remaining Ubuntu 20.04 updates. docker.io stays at 20.10; nvidia-driver-580 is not installed."
jammy_install_focal_updates

log "Starting do-release-upgrade. Third-party apt sources will be disabled."
log "The upgrader may reboot. After login, run 12-jammy-post.sh --yes."
do-release-upgrade -f DistUpgradeViewNonInteractive
log "do-release-upgrade returned. If the host is 22.04, run 12-jammy-post.sh --yes."
