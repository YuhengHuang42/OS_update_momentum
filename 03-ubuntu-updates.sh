#!/bin/bash
# Ubuntu 20.04 package upgrade after nvidia-driver-570 is installed.
#
# Uses apt-get upgrade, not full-upgrade, so lambda-stack-cuda and the host
# CUDA toolkit / PyTorch / TensorFlow packages stay kept back.
# Packages the Lambda pin would downgrade are held for this run as well.
# google-chrome-stable is held: its apt key is missing, so the index still
# points at a Chrome deb Google has removed.
# docker.io is held for this run so Docker is not jumped from 20.10 to 26.
# The NVIDIA container toolkit is held here; 02-post-reboot.sh upgrades it.
#
# Usage:
#   sudo bash 03-ubuntu-updates.sh --yes
#   sudo bash 03-ubuntu-updates.sh --yes --reboot
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"

YES=0
REBOOT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    --reboot) REBOOT=1 ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if [[ "$YES" -ne 1 ]]; then
  cat <<EOF
Applies apt-get upgrade after nvidia-driver-570 is installed.
Does not full-upgrade Lambda Stack. Does not upgrade docker.io in this run.

  sudo bash $BASE/03-ubuntu-updates.sh --yes

01-install-driver.sh --with-os-updates already does this before its reboot.
EOF
  exit 0
fi

need_root
mkdir -p "$STATE" "$LOGDIR"
exec > >(tee -a "$LOGDIR/03-ubuntu-updates.log") 2>&1

os_upgrade
if [[ "$REBOOT" -eq 1 && -f /var/run/reboot-required ]]; then
  log "Reboot required by package upgrades. Rebooting."
  sync
  systemctl reboot
elif [[ -f /var/run/reboot-required ]]; then
  log "A reboot is required. Contents of /var/run/reboot-required:"
  cat /var/run/reboot-required || true
  [[ -f /var/run/reboot-required.pkgs ]] && cat /var/run/reboot-required.pkgs || true
else
  log "Ubuntu package upgrade finished. No /var/run/reboot-required flag."
fi
