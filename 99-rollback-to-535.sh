#!/bin/bash
# Put back the repacked 535.171.04 driver debs. Use this from the console
# or IPMI if 570.207 does not load after reboot.
#
# Uses dpkg, not apt. The Lambda repo no longer contains 535.171.04, and
# apt would select 570 again because that origin is pinned at priority 1001.
#
# Usage:
#   sudo bash 99-rollback-to-535.sh --yes
# Then reboot.
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"

YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if [[ "$YES" -ne 1 ]]; then
  cat <<EOF
Reinstalls the debs in $ROLLBACK with dpkg --force-downgrade and refreshes
the initramfs. Does not reboot by itself.

  sudo bash $BASE/99-rollback-to-535.sh --yes
  sudo systemctl reboot
EOF
  exit 0
fi

need_root
mkdir -p "$LOGDIR"
exec > >(tee -a "$LOGDIR/99-rollback.log") 2>&1

debs=()
if [[ -s "$STATE/rollback-manifest.txt" ]]; then
  mapfile -t debs < "$STATE/rollback-manifest.txt"
else
  shopt -s nullglob
  debs=("$ROLLBACK"/*.deb)
fi
[[ ${#debs[@]} -gt 0 ]] || die "no rollback debs recorded; nothing to roll back to"

log "Installing ${#debs[@]} repacked debs with dpkg (not apt)"
dpkg -i --force-downgrade --force-conflicts --force-overwrite "${debs[@]}" \
  || dpkg -i --force-downgrade --force-conflicts --force-overwrite "${debs[@]}"

log "Holding nvidia-driver-535 so a later apt run does not turn it into the transitional 570 package"
apt-mark hold nvidia-driver-535 nvidia-dkms-535 || true

kver="$(uname -r)"
if dkms status | grep -q "nvidia, 535.171.04,"; then
  dkms install -m nvidia -v 535.171.04 -k "$kver" || log "WARN: dkms install of 535.171.04 returned an error"
fi
update-initramfs -u -k "$kver"
log "Rollback packages are installed. Reboot to load 535.171.04: sudo systemctl reboot"
log "Do not run apt-get -f install before that reboot; it would pull 570 back in."
