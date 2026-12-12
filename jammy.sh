#!/bin/bash
# Shared checks for the Ubuntu 20.04 to 22.04 release upgrade.
# The driver target stays nvidia-driver-570 570.207. Do not install 580 here.

jammy_require_focal() {
  [[ -r /etc/os-release ]] && grep -q 'VERSION_ID="20.04"' /etc/os-release \
    || die "this step is for Ubuntu 20.04"
}

jammy_require_jammy() {
  [[ -r /etc/os-release ]] && grep -q 'VERSION_ID="22.04"' /etc/os-release \
    || die "this step is for Ubuntu 22.04; run 11-jammy-upgrade.sh first"
}

jammy_loaded_driver() {
  nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null \
    | awk 'NR==1 {print; exit}'
}

jammy_require_driver_570() {
  local driver
  driver="$(jammy_loaded_driver || true)"
  log "Loaded driver: ${driver:-none}"
  [[ "$driver" == 570.* ]] \
    || die "expected the loaded driver to be 570.x before changing the release, got '${driver:-none}'"
}

jammy_refuse_compute_apps() {
  local apps
  apps="$(nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader 2>/dev/null || true)"
  if [[ -n "$apps" ]]; then
    log "$apps"
    die "a GPU compute process is running; stop it before the release upgrade"
  fi
}

jammy_require_disk() {
  local avail_kb
  avail_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
  log "Free space on /: $((avail_kb / 1024 / 1024)) GiB"
  [[ "$avail_kb" -ge $((20 * 1024 * 1024)) ]] \
    || die "need at least 20 GiB free on / before the release upgrade"
}

jammy_refuse_driver_hold() {
  if apt-mark showhold | grep -qx 'nvidia-driver-570'; then
    die "nvidia-driver-570 is held; unhold it before the release upgrade"
  fi
}

jammy_record_state() {
  mkdir -p "$STATE" "$LOGDIR"
  {
    echo "=== date ==="
    date -Is
    echo "=== uname ==="
    uname -a
    echo "=== os ==="
    cat /etc/os-release
    echo "=== nvidia-smi ==="
    nvidia-smi || true
    echo "=== sources.list ==="
    cat /etc/apt/sources.list
    echo "=== sources.list.d ==="
    for f in /etc/apt/sources.list.d/*; do
      [[ -f "$f" ]] || continue
      echo "-- $f"
      cat "$f"
    done
    echo "=== holds ==="
    apt-mark showhold || true
    echo "=== docker ==="
    docker ps -a || true
  } > "$STATE/jammy-preflight.txt"
  log "Preflight recorded in $STATE/jammy-preflight.txt"
}

jammy_disable_chrome_source() {
  local src=/etc/apt/sources.list.d/google-chrome.list
  local dst=/etc/apt/sources.list.d/google-chrome.list.disabled-by-jammy
  if [[ -f "$src" ]]; then
    mv "$src" "$dst"
    log "Disabled $src because its signing key is missing. Kept the file at $dst"
  fi
}

# do-release-upgrade refuses to start while any non-phased package is upgradable.
# Install the remaining Ubuntu archive updates. Pin every other candidate version
# to -1 so Lambda CUDA, Chrome, VS Code, and docker.io 26 are not installed.
# The pin matches that exact version string, so a later jammy version can still replace it.
jammy_install_focal_updates() {
  local pin=/etc/apt/preferences.d/gpu-driver-upgrade-jammy
  local list install_file
  # Drop a previous pin file before apt reads it. An Explanation-only record
  # makes apt reject the file with "no Package header".
  rm -f "$pin"
  jammy_disable_chrome_source
  apt-get update
  list="$(mktemp)"
  install_file="$(mktemp)"
  python3 - "$list" "$install_file" <<'PY'
import sys
import apt
import apt_pkg

pin_path, install_path = sys.argv[1], sys.argv[2]
apt_pkg.init()
cache = apt.Cache()
cache.open()
# Lambda's own preferences pin archive.lambdalabs.com at 1001, so an origin
# pin of -1 does not hide those packages. Pin each newer version instead.
# Other third-party origins, including packages.microsoft.com, publish every
# older build. One origin pin covers that whole set. Pinning only the current
# candidate lets apt select the next build.
forced_sites = {"archive.lambdalabs.com", "archive.ubuntu.com", "security.ubuntu.com"}
origin_sites = set()
version_pins = []
install = []
for pkg in cache:
    if not pkg.is_upgradable or pkg.candidate is None or pkg.installed is None:
        continue
    if "Phased-Update-Percentage" in pkg.candidate.record:
        continue
    origins = {origin.origin for origin in pkg.candidate.origins}
    sites = {origin.site for origin in pkg.candidate.origins if origin.site}
    if pkg.name != "docker.io" and origins == {"Ubuntu"}:
        install.append(pkg.name)
        continue
    if sites and sites.isdisjoint(forced_sites):
        origin_sites.update(sites)
        continue
    for version in pkg.versions:
        if apt_pkg.version_compare(version.version, pkg.installed.version) > 0:
            version_pins.append((pkg.name, version.version))
with open(pin_path, "w", encoding="utf-8") as handle:
    for site in sorted(origin_sites):
        handle.write(f"origin\t{site}\n")
    for name, version in sorted(version_pins):
        handle.write(f"version\t{name}\t{version}\n")
with open(install_path, "w", encoding="utf-8") as handle:
    for name in sorted(install):
        handle.write(name + "\n")
PY
  if [[ -s "$list" ]]; then
    {
      while IFS=$'\t' read -r kind name version; do
        if [[ "$kind" == origin && -n "$name" ]]; then
          printf 'Package: *\nPin: origin %s\nPin-Priority: -1\n\n' "$name"
        elif [[ "$kind" == version && -n "$name" && -n "$version" ]]; then
          printf 'Package: %s\nPin: version %s\nPin-Priority: -1\n\n' "$name" "$version"
        fi
      done < "$list"
    } > "$pin"
    if ! grep -q '^Package: ' "$pin"; then
      rm -f "$pin"
      die "refusing to leave an apt preferences file with no Package header"
    fi
    log "Pinned third-party origins and newer package versions so they stay uninstalled: $(tr '\n' ' ' < "$list")"
  else
    rm -f "$pin"
    log "No third-party or docker.io candidate versions to pin"
  fi
  if [[ -s "$install_file" ]]; then
    mapfile -t install < "$install_file"
    log "Installing remaining Ubuntu 20.04 updates: ${install[*]}"
    apt-get install -y "${APT_OPTS[@]}" --no-install-recommends "${install[@]}"
  else
    log "No remaining Ubuntu archive updates to install"
  fi
  rm -f "$list" "$install_file"
  if ! python3 - <<'PY'
import sys
import apt

cache = apt.Cache()
cache.open()
blocking = []
for pkg in cache:
    if not pkg.is_upgradable or pkg.candidate is None:
        continue
    if "Phased-Update-Percentage" in pkg.candidate.record:
        continue
    blocking.append(f"{pkg.name} {pkg.installed.version} -> {pkg.candidate.version}")
if blocking:
    sys.stderr.write("\n".join(blocking) + "\n")
    sys.exit(1)
PY
  then
    die "packages are still upgradable; not starting do-release-upgrade"
  fi
  log "No non-phased packages are waiting to be installed"
  if [[ -f /var/run/reboot-required.pkgs ]] && grep -qE '^(libc6|linux-base)$|^linux-image-' /var/run/reboot-required.pkgs; then
    die "a kernel or libc update needs a reboot before do-release-upgrade. Reboot, then run 11-jammy-upgrade.sh --yes --stop-containers again"
  fi
}

jammy_point_lambda_at_jammy() {
  local file=/etc/apt/sources.list
  local tmp changed=0
  tmp="$(mktemp)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == *archive.lambdalabs.com/ubuntu* ]]; then
      local newline="$line"
      newline="${newline#"${newline%%[![:space:]]*}"}"
      newline="${newline#\#}"
      newline="${newline#"${newline%%[![:space:]]*}"}"
      newline="${newline// focal / jammy }"
      [[ "$newline" == "$line" ]] || changed=1
      printf '%s\n' "$newline"
    else
      printf '%s\n' "$line"
    fi
  done < "$file" > "$tmp"
  if [[ "$changed" -eq 1 ]]; then
    cp -a "$file" "$STATE/sources.list.before-jammy-lambda"
    cat "$tmp" > "$file"
    log "Lambda apt source now points at jammy"
  else
    log "Lambda apt source already points at jammy"
  fi
  rm -f "$tmp"
}
