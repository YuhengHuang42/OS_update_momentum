#!/bin/bash
# Install Lambda nvidia-driver-570 (570.207) on this Ubuntu 20.04 host.
#
# The running driver is the real 535.171.04 package. In the Lambda focal
# repo, nvidia-driver-535 / nvidia-dkms-535 are now transitional packages
# that depend on nvidia-driver-570. Installing nvidia-driver-570 is the
# supported apt path. It does not install a second 550 kernel module.
#
# 580 is not published for Ubuntu 20.04. This script does not add NVIDIA's
# CUDA repository and does not run the .run installer.
#
# Usage:
#   sudo bash 01-install-driver.sh --yes --with-os-updates --reboot
#
# Without --reboot the driver is installed and the module is built, but
# containers keep running and the new driver is not loaded.
set -euo pipefail

BASE=/home/momentum/gpu-driver-upgrade
# shellcheck source=common.sh
source "$BASE/common.sh"

YES=0
REBOOT=0
OS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    --reboot) REBOOT=1 ;;
    --with-os-updates) OS=1 ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if [[ "$YES" -ne 1 ]]; then
  cat <<EOF
This will:
  1. Save nvidia-smi, package versions, and container state under $STATE
  2. Repack the installed driver debs into $ROLLBACK (535.171.04 is no longer in the Lambda repo)
  3. apt-get install nvidia-driver-570   # Lambda build 570.207, CUDA 12.8
  4. Build that module for kernel $(uname -r) and refresh the initramfs
EOF
  if [[ "$OS" -eq 1 ]]; then
    echo "  5. apt-get upgrade, holding docker.io and the NVIDIA container toolkit"
  fi
  if [[ "$REBOOT" -eq 1 ]]; then
    echo "  6. docker stop every running container, then reboot"
  else
    echo
    echo "Containers are left running unless you also pass --reboot."
  fi
  cat <<EOF

Run:
  sudo bash $BASE/01-install-driver.sh --yes --with-os-updates --reboot

After the host is back:
  sudo bash $BASE/02-post-reboot.sh --yes

If the new module does not load, from the console or IPMI:
  sudo bash $BASE/99-rollback-to-535.sh --yes
EOF
  exit 0
fi

need_root
mkdir -p "$STATE" "$ROLLBACK" "$LOGDIR"
exec > >(tee -a "$LOGDIR/01-install.log") 2>&1

log "Preflight"
[[ -r /etc/os-release ]] && grep -q 'VERSION_ID="20.04"' /etc/os-release \
  || die "this script is for Ubuntu 20.04"
if [[ -x /usr/bin/nvidia-uninstall || -x /usr/bin/nvidia-installer ]]; then
  die "an NVIDIA .run installer is present; refusing to mix it with apt"
fi
driver_ver="$(dpkg-query -W -f='${Version}' nvidia-driver-570 2>/dev/null || true)"
if nvidia-smi >/dev/null 2>&1; then
  compute_apps="$(nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader 2>/dev/null || true)"
  if [[ -n "$compute_apps" ]]; then
    log "$compute_apps"
    die "a GPU compute process is running; stop it before installing the driver"
  fi
else
  smi_err="$(nvidia-smi 2>&1 || true)"
  if [[ "$driver_ver" == 570.207-* ]] && grep -q 'Driver/library version mismatch' <<<"$smi_err"; then
    loaded_mod="$(awk '/NVRM version/{for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+/) {print $i; exit}}' /proc/driver/nvidia/version 2>/dev/null || true)"
    log "nvidia-smi failed: userspace is $driver_ver and the loaded kernel module is ${loaded_mod:-unknown}."
    log "That mismatch is expected until reboot. Not changing the driver packages; continuing."
  else
    log "$smi_err"
    die "nvidia-smi failed; not changing the driver"
  fi
fi
if [[ "$REBOOT" -eq 1 ]]; then
  docker info >/dev/null 2>&1 || die "docker is not usable; refusing to reboot"
fi
log "Secure Boot: $(mokutil --sb-state 2>/dev/null || echo 'unknown')"
log "IPMI device: $(ls /dev/ipmi* 2>/dev/null || echo 'none')"
log "Confirm console or IPMI login works before the reboot. /dev/ipmi0 only means the device node exists."

snapshot_state
log "apt-get update"
apt-get update

driver_ver="$(dpkg-query -W -f='${Version}' nvidia-driver-570 2>/dev/null || true)"
old_535="$(dpkg-query -W -f='${Version}' nvidia-driver-535 2>/dev/null || true)"
if [[ ! -s "$STATE/rollback-manifest.txt" ]]; then
  [[ "$old_535" == 535.171.04-* ]] \
    || die "535.171.04 is already gone and $STATE/rollback-manifest.txt does not exist, so there is no rollback set"
  repack_packages_that_will_change
else
  log "Rollback manifest already exists; not repacking again"
fi
if [[ "$driver_ver" == 570.207-* ]]; then
  log "nvidia-driver-570 $driver_ver is already installed; skipping apt install"
else
  install_driver_570
fi
verify_and_build_module

if [[ "$OS" -eq 1 ]]; then
  os_upgrade
fi

if [[ "$REBOOT" -eq 1 ]]; then
  stop_running_containers
  log "Rebooting so kernel $(uname -r) loads nvidia 570.207"
  sync
  systemctl reboot
else
  loaded="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | awk 'NR==1{print; exit}' || true)"
  log "Driver packages and module are in place. Loaded driver is ${loaded:-unavailable until reboot}. The 570.207 module loads on reboot."
  log "To stop containers and reboot: sudo bash $BASE/01-install-driver.sh --yes --reboot"
  log "After the host is back: sudo bash $BASE/02-post-reboot.sh --yes"
fi
