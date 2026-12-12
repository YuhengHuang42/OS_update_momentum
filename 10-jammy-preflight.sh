#!/bin/bash
# Check whether this Ubuntu 20.04 host can move to 22.04.
# Records state. Does not change packages, sources, or containers.
#
# Usage:
#   sudo bash 10-jammy-preflight.sh --yes
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"
# shellcheck source=jammy.sh
source "$BASE/jammy.sh"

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
Checks that Ubuntu 20.04 can upgrade to 22.04 and records the result.
Does not install packages or reboot.

The release upgrade keeps nvidia-driver-570 at 570.207. Lambda jammy also
publishes nvidia-driver-580; these scripts do not install it.
do-release-upgrade will disable third-party apt sources, including the
Lambda focal line, Docker, Chrome, and the NVIDIA container toolkit list.
12-jammy-post.sh points only the Lambda line at jammy.

  sudo bash $BASE/10-jammy-preflight.sh --yes
EOF
  exit 0
fi

need_root
mkdir -p "$STATE" "$LOGDIR"
exec > >(tee -a "$LOGDIR/10-jammy-preflight.log") 2>&1

log "Jammy preflight"
jammy_require_focal
grep -q '^Prompt=lts' /etc/update-manager/release-upgrades \
  || die "/etc/update-manager/release-upgrades must set Prompt=lts"
jammy_require_driver_570
jammy_refuse_compute_apps
jammy_require_disk
jammy_refuse_driver_hold
jammy_record_state

log "Asking do-release-upgrade if 22.04 is offered"
if do-release-upgrade -c; then
  log "22.04 is available"
else
  die "do-release-upgrade did not offer 22.04"
fi

log "Preflight passed. Next: sudo bash $BASE/11-jammy-upgrade.sh --yes --stop-containers"
log "That stops running containers and starts the release upgrade. It can reboot."
