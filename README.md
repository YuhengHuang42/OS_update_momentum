# GPU driver upgrade

Scripts for this Ubuntu 20.04 Lambda host (`lambda-quad`). They install NVIDIA driver **570.207** from the existing Lambda apt repo (`archive.lambdalabs.com`), then refresh Docker's GPU support.

Driver **580 is not packaged for Ubuntu 20.04**. 570.207 is the newest driver this repo actually ships, and it is what current vLLM needs (570 or newer, CUDA 12.8). Containers use the host driver; they do not have their own.

The scripts stay on one install method. They do not add NVIDIA's CUDA apt repository and they do not use the `.run` installer from NVIDIA's website. In the Lambda focal repo, `nvidia-driver-535` and `nvidia-dkms-535` are transitional packages that depend on `nvidia-driver-570`. Installing `nvidia-driver-570` is the supported path. It does not leave a second 550 kernel module behind.

Nothing here runs unless you pass `--yes`. Run them as root.

## Order

```bash
sudo bash /home/momentum/gpu-driver-upgrade/01-install-driver.sh --yes --with-os-updates --reboot
```

That command needs a sudo password, builds the kernel module, stops containers, and reboots. SSH drops when the machine reboots. Confirm console or IPMI access first. `/dev/ipmi0` only means the device node exists.

After you can log in again:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/02-post-reboot.sh --yes
```

`nvidia-smi` on the host and inside the containers should show driver **570.207** and CUDA **12.8**. vLLM is upgraded in the container after that, not by these scripts.

If the new module does not load, from the console or IPMI:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/99-rollback-to-535.sh --yes
sudo systemctl reboot
```

## OS update

Package upgrade on the current Ubuntu release, after `nvidia-driver-570` is installed. `01-install-driver.sh --with-os-updates` already runs this before its reboot. Run it on its own when the driver is already in place:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/03-ubuntu-updates.sh --yes
```

`--reboot` reboots only when apt has written `/var/run/reboot-required`:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/03-ubuntu-updates.sh --yes --reboot
```

Release upgrade from Ubuntu 20.04 to 22.04. These keep `nvidia-driver-570` at 570.207. Confirm console or IPMI access first. `11` stops running containers and can reboot, and SSH drops when the machine reboots.

```bash
sudo bash /home/momentum/gpu-driver-upgrade/10-jammy-preflight.sh --yes
sudo bash /home/momentum/gpu-driver-upgrade/11-jammy-upgrade.sh --yes --stop-containers
```

After the host is back on 22.04:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/12-jammy-post.sh --yes --start-containers
```

`--start-containers` starts the containers `11` stopped. Omit it to leave them stopped.

## Scripts

### `01-install-driver.sh`

Installs the driver and, with `--reboot`, reboots into it.

- Records `nvidia-smi`, package versions, DKMS status, and the container list under `state/`.
- Repacks the installed 535.171.04 debs into `rollback/`. That build is no longer in the Lambda repo, so this copy is the only rollback. A later run does not repack again, so it will not overwrite those debs.
- Runs `apt-get install nvidia-driver-570` (Lambda build 570.207).
- Builds the 570.207 DKMS module for the running kernel (`5.15.0-139-generic`) and for other installed kernels that still have headers. Refuses to reboot if the on-disk module is not 570.207.
- Stops every running container with `docker stop`. It does not `docker rm` or recreate containers. Recreating a container would wipe its filesystem, including `~/llm-test`.
- Reboots only when `--reboot` is passed.

| Flag | Effect |
|---|---|
| `--yes` | Required. Without it, the script prints this plan and exits. |
| `--with-os-updates` | Also runs the Ubuntu package upgrade from `03-ubuntu-updates.sh` before the reboot. |
| `--reboot` | Stop containers and reboot. Without it, the module is built but the loaded driver stays 535 until you reboot. |

A second `--yes --reboot` after a successful install skips the apt install and uses the rollback debs already saved.

### `02-post-reboot.sh`

Run this once after the host is back.

- Requires `nvidia-smi` to report a 570 driver. If it does not, the script stops and points at the rollback script.
- Upgrades only the NVIDIA container packages from the Lambda repo: `nvidia-container-toolkit`, `nvidia-container-toolkit-base`, `libnvidia-container1`, `libnvidia-container-tools`, and `nvidia-docker2` (toolkit 1.18.1).
- Restarts Docker, then `docker start`s the containers that `01` stopped.
- Runs `nvidia-smi` in each running container that has the binary.

### `03-ubuntu-updates.sh`

Ubuntu package upgrade. `01 --with-os-updates` already calls this before reboot. Run it directly when the driver is already installed and you want the OS package upgrade as its own step:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/03-ubuntu-updates.sh --yes
sudo bash /home/momentum/gpu-driver-upgrade/03-ubuntu-updates.sh --yes --reboot
```

- Uses `apt-get upgrade`, not `full-upgrade`.
- Holds `docker.io` for the run so Docker is not jumped from 20.10 to 26.
- Holds the NVIDIA container toolkit so that upgrade stays in `02-post-reboot.sh`.
- Holds the host Lambda ML packages (`lambda-stack-cuda`, CUDA toolkit, PyTorch, TensorFlow, and related libraries). Those are for the host stack. The containers do not need them, and upgrading them can break host environments.
- Holds are removed at the end of the run.
- `--reboot` reboots only if apt sets `/var/run/reboot-required`.

### `99-rollback-to-535.sh`

Puts back the repacked 535.171.04 debs if 570.207 fails to load. Uses `dpkg`, not apt. The Lambda origin is pinned at priority 1001, so apt would select 570 again.

After it finishes, reboot. Do not run `apt-get -f install` before that reboot.

### `common.sh`

Shared helpers sourced by the other scripts. Not run on its own. Holds paths, logging, the driver install, the module check, container stop, and the Ubuntu upgrade.

## Files written at runtime

| Path | Contents |
|---|---|
| `state/` | Preflight output, package lists, apt simulations, container names stopped before reboot |
| `rollback/` | Repacked 535.171.04 debs |
| `logs/` | Transcripts of each script (`01-install.log`, `02-post-reboot.log`, `03-ubuntu-updates.log`, `99-rollback.log`) |

## Ubuntu 22.04

`10-jammy-preflight.sh`, `11-jammy-upgrade.sh`, and `12-jammy-post.sh` upgrade this host from 20.04 to 22.04. They keep `nvidia-driver-570` at 570.207. Lambda's jammy repo also publishes driver 580; these scripts do not install it. `11` installs the remaining Ubuntu archive updates first, and pins the Lambda CUDA stack, Chrome, VS Code, and `docker.io` 26 so those exact versions are not installed.

```bash
sudo bash /home/momentum/gpu-driver-upgrade/10-jammy-preflight.sh --yes
sudo bash /home/momentum/gpu-driver-upgrade/11-jammy-upgrade.sh --yes --stop-containers
```

The second command stops running containers and can reboot. After the host is back:

```bash
sudo bash /home/momentum/gpu-driver-upgrade/12-jammy-post.sh --yes --start-containers
```

`--start-containers` starts the containers saved by `11`. Omit the flag to leave them stopped.

## What this does not do

- It does not upgrade Ubuntu to 24.04.
- It does not upgrade Docker to 26.
- It does not upgrade vLLM. Do that inside the container after `02` shows the new driver.
- It does not remove or recreate containers.
