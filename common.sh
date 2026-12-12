#!/bin/bash
# Shared helpers for the Lambda host driver upgrade on Ubuntu 20.04.
# Target driver: nvidia-driver-570 570.207 from archive.lambdalabs.com.
# Do not add NVIDIA's CUDA apt repo and do not use the .run installer.

BASE=/home/momentum/gpu-driver-upgrade
STATE="$BASE/state"
ROLLBACK="$BASE/rollback"
LOGDIR="$BASE/logs"

log() {
  printf '%s %s\n' "$(date -Is)" "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

need_root() {
  [[ "$(id -u)" -eq 0 ]] || die "run this with sudo"
}

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none
export NEEDRESTART_MODE=a
APT_OPTS=(
  -o Dpkg::Options::=--force-confdef
  -o Dpkg::Options::=--force-confold
)

snapshot_state() {
  mkdir -p "$STATE" "$ROLLBACK" "$LOGDIR"
  {
    echo "=== date ==="
    date -Is
    echo "=== uname ==="
    uname -a
    echo "=== os ==="
    lsb_release -a
    echo "=== nvidia-smi ==="
    nvidia-smi || true
    echo "=== dkms ==="
    dkms status || true
    echo "=== secure boot ==="
    mokutil --sb-state || true
  } > "$STATE/preflight.txt"
  dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' \
    > "$STATE/packages-before.txt"
  if docker info >/dev/null 2>&1; then
    docker ps -a > "$STATE/docker-ps-before.txt"
    local ids=()
    mapfile -t ids < <(docker ps -aq)
    if [[ ${#ids[@]} -gt 0 ]]; then
      docker inspect -f '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}} image={{.Config.Image}}' \
        "${ids[@]}" > "$STATE/container-policies.txt"
    fi
  fi
}

repack_packages_that_will_change() {
  local sim="$STATE/apt-install-570-simulation.txt"
  local list="$STATE/packages-to-repack.txt"
  apt-get -s install nvidia-driver-570 > "$sim"
  awk '
    /^Inst / {
      name = $2
      if (match($0, /\[[^]]+\]/)) {
        old = substr($0, RSTART + 1, RLENGTH - 2)
        if (old != "") print name
      }
    }
  ' "$sim" > "$list"
  if [[ ! -s "$list" ]]; then
    die "simulation did not list any packages to repack; refusing to continue"
  fi
  log "Repacking currently installed packages that this upgrade will replace:"
  cat "$list"
  mkdir -p "$ROLLBACK"
  local pkg
  while read -r pkg; do
    [[ -n "$pkg" ]] || continue
    log "dpkg-repack $pkg"
    (cd "$ROLLBACK" && dpkg-repack "$pkg")
  done < "$list"
  if ! compgen -G "$ROLLBACK/*.deb" > /dev/null; then
    die "no rollback debs were written to $ROLLBACK"
  fi
  (cd "$ROLLBACK" && printf '%s\n' "$ROLLBACK"/*.deb) > "$STATE/rollback-manifest.txt"
  log "Rollback debs recorded in $STATE/rollback-manifest.txt"
}

install_driver_570() {
  log "Installing nvidia-driver-570 from the existing Lambda apt repo"
  apt-cache policy nvidia-driver-570 | tee "$STATE/policy-nvidia-driver-570.txt"
  apt-get install -y "${APT_OPTS[@]}" nvidia-driver-570
  local ver
  ver="$(dpkg-query -W -f='${Version}' nvidia-driver-570)"
  log "Installed nvidia-driver-570 version $ver"
  [[ "$ver" == 570.207-* ]] || die "expected 570.207 from Lambda, got $ver"
}

verify_and_build_module() {
  local kver ko ver found=0 img k
  kver="$(uname -r)"
  dkms status | tee "$STATE/dkms-after-install.txt"
  if dkms status | grep -q "nvidia, 535.171.04, ${kver},"; then
    log "Removing DKMS module 535.171.04 from $kver so 570.207 is the module on disk"
    dkms uninstall -m nvidia -v 535.171.04 -k "$kver" || true
  fi
  if ! dkms status | grep -q "nvidia, 570.207, ${kver}, .*: installed"; then
    log "Building nvidia 570.207 for $kver"
    dkms install -m nvidia -v 570.207 -k "$kver"
  fi
  shopt -s nullglob
  local kos=()
  local candidate
  for candidate in \
    "/lib/modules/$kver/updates/dkms/nvidia.ko" \
    "/lib/modules/$kver/updates/dkms/nvidia.ko.zst" \
    "/lib/modules/$kver/updates/dkms/nvidia.ko.xz"
  do
    [[ -f "$candidate" ]] && kos+=("$candidate")
  done
  [[ ${#kos[@]} -gt 0 ]] || die "no nvidia.ko in /lib/modules/$kver/updates/dkms"
  for ko in "${kos[@]}"; do
    ver="$(modinfo "$ko" | awk '/^version:/{print $2; exit}')"
    log "On-disk module $ko version ${ver:-unknown}"
    [[ "$ver" == "570.207" ]] && found=1
  done
  [[ "$found" -eq 1 ]] || die "on-disk nvidia.ko for $kver is not 570.207; not rebooting"
  update-initramfs -u -k "$kver"
  for img in /boot/vmlinuz-*; do
    k="${img#/boot/vmlinuz-}"
    [[ "$k" == "$kver" ]] && continue
    if [[ -d "/usr/src/linux-headers-$k" ]]; then
      log "Building nvidia 570.207 for fallback kernel $k"
      if dkms status | grep -q "nvidia, 570.207, ${k}, .*: installed"; then
        log "570.207 already installed for $k"
      elif dkms install -m nvidia -v 570.207 -k "$k"; then
        update-initramfs -u -k "$k" || log "WARN: initramfs update failed for $k"
      else
        log "WARN: DKMS build failed for fallback kernel $k"
      fi
    fi
  done
}

stop_running_containers() {
  local names=()
  docker info >/dev/null 2>&1 || die "docker is not usable"
  mapfile -t names < <(docker ps --format '{{.Names}}')
  if [[ ${#names[@]} -eq 0 ]]; then
    : > "$STATE/stopped-containers.txt"
    log "No running containers to stop"
    return
  fi
  printf '%s\n' "${names[@]}" > "$STATE/stopped-containers.txt"
  log "Stopping containers with docker stop (not docker rm): ${names[*]}"
  docker stop "${names[@]}"
}

OS_UPGRADE_HOLDS=()

release_os_upgrade_holds() {
  if [[ ${#OS_UPGRADE_HOLDS[@]} -eq 0 ]]; then
    return 0
  fi
  log "Removing temporary holds: ${OS_UPGRADE_HOLDS[*]}"
  apt-mark unhold "${OS_UPGRADE_HOLDS[@]}" || true
  OS_UPGRADE_HOLDS=()
}

os_upgrade() {
  local holds=(
    docker.io
    nvidia-container-toolkit
    nvidia-container-toolkit-base
    libnvidia-container1
    libnvidia-container-tools
    nvidia-docker2
    lambda-stack-cuda
    caffe-cuda
    caffe-tools-cuda
    libcaffe-cuda1
    python3-caffe-cuda
    python3-torch-cuda
    python3-torchvision-cuda
    python3-tensorflow-cuda
    python3-tensorflow-estimator
    python3-keras
    python3-tensorboard
    tensorboard
    nvidia-cuda-toolkit
    nvidia-cuda-dev
    nvidia-cuda-gdb
    nvidia-cuda-doc
    nvidia-profiler
    libnccl2
    libnccl-dev
    cudnn-license
    google-chrome-stable
  )
  dpkg-query -W -f='${Status}' nvidia-driver-570 2>/dev/null | grep -q 'install ok installed' \
    || die "nvidia-driver-570 is not installed; run 01-install-driver.sh first"
  local installed_holds=()
  local pkg downgrades=()
  for pkg in "${holds[@]}"; do
    # A package left on hold from an earlier run is "hold ok installed", not "install ok installed".
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -qE '(install|hold) ok installed'; then
      installed_holds+=("$pkg")
    fi
  done
  log "Ubuntu package upgrade."
  log "Holding for this run: ${installed_holds[*]}"
  if [[ ${#installed_holds[@]} -gt 0 ]]; then
    apt-mark hold "${installed_holds[@]}"
    OS_UPGRADE_HOLDS=("${installed_holds[@]}")
  fi
  # set -e exits the shell without returning from this function, so a RETURN trap never ran
  # and the previous failure left these holds in place.
  trap release_os_upgrade_holds EXIT
  apt-get update
  local sim
  sim="$(apt-get -s upgrade)"
  mapfile -t downgrades < <(printf '%s\n' "$sim" | awk '
    /The following packages will be DOWNGRADED:/ {p=1; next}
    /^[0-9]+ upgraded,/ {p=0}
    /The following packages/ {p=0}
    p {for (i=1; i<=NF; i++) print $i}
  ')
  if [[ ${#downgrades[@]} -gt 0 ]]; then
    log "Holding packages the Lambda pin would downgrade: ${downgrades[*]}"
    apt-mark hold "${downgrades[@]}"
    OS_UPGRADE_HOLDS+=("${downgrades[@]}")
  fi
  apt-get -s upgrade | tee "$STATE/apt-upgrade-simulation.txt"
  if grep -q 'The following packages will be DOWNGRADED:' "$STATE/apt-upgrade-simulation.txt"; then
    die "apt still wants to downgrade packages after holds; not upgrading"
  fi
  apt-get upgrade -y "${APT_OPTS[@]}"
  release_os_upgrade_holds
  trap - EXIT
}
