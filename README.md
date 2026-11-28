# Silo Media Server on Proxmox VE (Native LXC)

Deploy [Silo](https://github.com/Silo-Server/silo-server) natively inside an **unprivileged Debian 13 (Trixie) Proxmox LXC** — **without Docker-in-LXC**.

Upstream Silo publishes only Docker container images (`ghcr.io/silo-server/silo-server`, based on `debian:trixie-slim`). Because Proxmox VE runs Debian 13 (`trixie`) LXC containers directly on the host kernel, this repo provisions the exact same runtime stack natively under `systemd` and extracts only the official `/usr/local/bin/silo` binary from GHCR using a zero-dependency OCI layer fetcher.

## Why Native LXC Instead of Docker-in-LXC?

- **No nested container / storage-driver issues:** Avoids `overlay2` vs `vfs`/`fuse-overlayfs` overhead on ZFS-backed Proxmox `subvol` root disks.
- **Direct `/dev/dri` GPU passthrough:** Intel Quick Sync / VA-API + OpenCL HDR tone mapping works natively via Proxmox `dev0`/`dev1` with `gid=` mapping.
- **Native `systemd` services:** `postgresql` 18 (`pgvector` + `pg_stat_statements`), `redis-server` (AOF), and `silo.service` managed cleanly with `journalctl`.
- **Fast, clean upgrades:** `silo-update` downloads only the single OCI layer containing `/usr/local/bin/silo` (~189 MB instead of the full ~943 MB omnibus image), verifies ELF/shared libraries, and restarts `silo.service`.

## What Gets Installed

- **Base OS:** Debian 13 (`trixie`) unprivileged LXC
- **Database:** PostgreSQL 18 + `pgvector` + `pg_stat_statements` (from `apt.postgresql.org` `trixie-pgdg`, verified GPG key SHA-256), peer auth over Unix socket
- **Cache / Watch Party:** Redis (`127.0.0.1:6379`, `appendonly yes`)
- **Media / Transcoding:** `jellyfin-ffmpeg8` (from `repo.jellyfin.org`), `libvips42`, Noto & CJK fonts, Intel Compute Runtime / OpenCL ICDs (for QSV/VA-API HDR tone mapping)
- **Silo Binary:** `/usr/local/bin/silo` from `ghcr.io/silo-server/silo-server:latest` (or a pinned `build-N` tag)
- **Updater:** `/usr/local/sbin/silo-update`

## Quick Start (on Proxmox VE Host)

```bash
git clone https://github.com/geejayjay/silo-proxmox-lxc.git
cd silo-proxmox-lxc

CTID=104 \
STORAGE=vm-pool \
IP=192.168.2.104/24 \
GW=192.168.2.1 \
MEDIA_HOST_PATH=/mnt/hdd-pool/Media \
TIMEZONE=Asia/Manila \
./create-silo-lxc.sh
```

### Optional: Dual-NIC / Fast-Lane Bridge (e.g. Thunderbolt)

```bash
FASTLANE_BRIDGE=vmbr2 \
FASTLANE_IP=10.99.0.104/24 \
FASTLANE_MTU=65330 \
./create-silo-lxc.sh
```

### Configuration Variables (`create-silo-lxc.sh`)

| Variable | Default | Description |
| --- | --- | --- |
| `CTID` | `104` | Proxmox container ID |
| `HOSTNAME` | `silo` | Container hostname |
| `STORAGE` | `local-lvm` | Proxmox storage for rootfs (e.g. `vm-pool`) |
| `DISK_SIZE` | `16` | Root disk size in GiB |
| `CORES` / `MEMORY` / `SWAP` | `6` / `4096` / `1024` | vCPUs, RAM (MiB), swap (MiB) |
| `BRIDGE` / `IP` / `GW` | `vmbr0` / `dhcp` / `""` | Primary network bridge and IPv4 |
| `FASTLANE_BRIDGE` / `FASTLANE_IP` / `FASTLANE_MTU` | `""` / `""` / `65330` | Optional second NIC (e.g. direct Thunderbolt bridge) |
| `MEDIA_HOST_PATH` / `MEDIA_CT_PATH` / `MEDIA_RO` | `""` / `/mnt/media` / `0` | Bind-mounted media library (`MEDIA_RO=1` for read-only) |
| `GPU_PASSTHROUGH` | `auto` | Pass `/dev/dri/renderD128` (`gid=993`) and `card0` (`gid=44`) |
| `SILO_GID` | `110` | GID for `silo` user inside CT (maps to host `100110` in unprivileged LXC) |
| `SILO_TAG` | `latest` | GHCR tag to install (`latest` or `build-N`) |
| `ENABLE_REDIS` | `true` | Enable local Redis (required for Watch Party) |

## Updating Silo

Check for updates or upgrade to the latest build (or a pinned `build-N` tag):

```bash
# Check if a newer build exists on GHCR
pct exec 104 -- /usr/local/sbin/silo-update --check

# Update to latest
pct exec 104 -- /usr/local/sbin/silo-update

# Pin a specific build
pct exec 104 -- /usr/local/sbin/silo-update build-3105
```

## Important Notes

- **Back up `/etc/silo/silo.env` (`SECRET_KEY`) separately from your database dumps!** Silo encrypts integration API keys and secrets with `SECRET_KEY` and cannot recover them without it.
- **Unprivileged LXC GPU permissions:** Proxmox unprivileged CTs map `/dev/dri/*` to group `0` unless `gid=` is specified on `dev0`/`dev1`. `create-silo-lxc.sh` sets `gid=993` (`render`) and `gid=44` (`video`) automatically, and `install-silo-native.sh` adds the `silo` user to both groups.
- **Ports:**
  - `8080`: Silo Web UI & API
  - `8096`: Jellyfin/Emby-compatible API
  - `13378`: Audiobookshelf-compatible API (Beta)
- **Logs:** `pct exec 104 -- journalctl -u silo -f`

## License

Deployment scripts in this repository are licensed under the MIT License. [Silo](https://github.com/Silo-Server/silo-server) itself is licensed under AGPL-3.0-or-later.
