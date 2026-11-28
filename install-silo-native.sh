#!/usr/bin/env bash
# install-silo-native.sh - Provision Silo media server natively on Debian 13 (Trixie)
# (inside a Proxmox unprivileged LXC or bare-metal Debian 13 host) without Docker.
#
# Installs:
#   - PostgreSQL 18 + pgvector + pg_stat_statements (PGDG trixie-pgdg)
#   - Redis server (loopback, AOF enabled)
#   - jellyfin-ffmpeg8 (repo.jellyfin.org trixie)
#   - libvips42, Noto fonts, VA-API & Intel Compute Runtime OpenCL (for QSV/VAAPI tone mapping)
#   - Official /usr/local/bin/silo binary extracted from ghcr.io/silo-server/silo-server
#   - Hardened systemd unit (silo.service) + /usr/local/sbin/silo-update
set -euo pipefail

SILO_TAG="${SILO_TAG:-latest}"
SILO_UID="${SILO_UID:-}"
SILO_GID="${SILO_GID:-110}"
SILO_PORT="${SILO_PORT:-8080}"
SILO_JF_PORT="${SILO_JF_PORT:-8096}"
SILO_ABS_PORT="${SILO_ABS_PORT:-13378}"
SILO_MEDIA_DIR="${SILO_MEDIA_DIR:-/mnt/media}"
ENABLE_REDIS="${ENABLE_REDIS:-true}"
INSTALL_INTEL_OPENCL="${INSTALL_INTEL_OPENCL:-auto}"
PG_MAJOR=18

# Pinned Intel OpenCL runtime versions matching Silo's official Dockerfile
INTEL_GMMLIB_VERSION="22.10.0"
INTEL_IGC_VERSION="2.34.4"
INTEL_IGC_BUILD="21428"
INTEL_NEO_VERSION="26.18.38308.1"
INTEL_IGC_LEGACY_VERSION="1.0.17537.24"
INTEL_NEO_LEGACY_VERSION="24.35.30872.36"
PGDG_KEY_SHA256="0144068502a1eddd2a0280ede10ef607d1ec592ce819940991203941564e8e76"

log() { printf '\n==> %s\n' "$*"; }

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run this script as root." >&2
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
if [[ "$ARCH" != "amd64" && "$ARCH" != "arm64" ]]; then
  echo "Unsupported architecture: $ARCH" >&2
  exit 1
fi

# 1. Base packages & en_US.UTF-8 locale (required for PostgreSQL 18 cluster)
log "Installing base dependencies and configuring en_US.UTF-8 locale"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get upgrade -y
apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg git locales openssl python3 jq xz-utils \
  libvips42 fonts-noto-core fonts-noto-cjk vainfo

sed -i 's/^# *\(en_US.UTF-8 UTF-8\)/\1/' /etc/locale.gen
locale-gen en_US.UTF-8

# 2. Jellyfin FFmpeg 8 & PGDG PostgreSQL 18 repositories
log "Configuring Jellyfin and PostgreSQL 18 (PGDG) apt repositories"
install -d -m 0755 /usr/share/keyrings /etc/apt/keyrings

curl -fsSL https://repo.jellyfin.org/jellyfin_team.gpg.key \
  | gpg --dearmor --yes -o /usr/share/keyrings/jellyfin.gpg
echo "deb [signed-by=/usr/share/keyrings/jellyfin.gpg arch=${ARCH}] https://repo.jellyfin.org/debian trixie main" \
  > /etc/apt/sources.list.d/jellyfin.list

curl -fsSL --retry 5 --retry-all-errors -o /etc/apt/keyrings/pgdg.asc \
  https://apt.postgresql.org/pub/repos/apt/ACCC4CF8.asc
echo "${PGDG_KEY_SHA256}  /etc/apt/keyrings/pgdg.asc" | sha256sum -c -
echo "deb [signed-by=/etc/apt/keyrings/pgdg.asc arch=${ARCH}] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" \
  > /etc/apt/sources.list.d/pgdg.list

apt-get update
apt-get install -y --no-install-recommends \
  jellyfin-ffmpeg8 \
  "postgresql-${PG_MAJOR}" \
  "postgresql-${PG_MAJOR}-pgvector" \
  "postgresql-client-${PG_MAJOR}" \
  redis-server

# 3. Intel VA-API / OpenCL runtime (for QSV/VA-API hardware transcoding & HDR tone mapping)
do_intel_opencl=false
if [[ "$ARCH" == "amd64" ]]; then
  if [[ "$INSTALL_INTEL_OPENCL" == "true" ]]; then
    do_intel_opencl=true
  elif [[ "$INSTALL_INTEL_OPENCL" == "auto" && -e /dev/dri/renderD128 ]]; then
    do_intel_opencl=true
  fi
fi

if [[ "$do_intel_opencl" == true ]]; then
  log "Installing Intel Compute Runtime / OpenCL ICDs for hardware tone mapping"
  runtime_dir="$(mktemp -d)"
  (
    cd "$runtime_dir"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/compute-runtime/releases/download/${INTEL_NEO_VERSION}/libigdgmm12_${INTEL_GMMLIB_VERSION}_amd64.deb"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/intel-graphics-compiler/releases/download/v${INTEL_IGC_VERSION}/intel-igc-core-2_${INTEL_IGC_VERSION}+${INTEL_IGC_BUILD}_amd64.deb"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/intel-graphics-compiler/releases/download/v${INTEL_IGC_VERSION}/intel-igc-opencl-2_${INTEL_IGC_VERSION}+${INTEL_IGC_BUILD}_amd64.deb"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/compute-runtime/releases/download/${INTEL_NEO_VERSION}/intel-opencl-icd_${INTEL_NEO_VERSION}-0_amd64.deb"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/intel-graphics-compiler/releases/download/igc-${INTEL_IGC_LEGACY_VERSION}/intel-igc-core_${INTEL_IGC_LEGACY_VERSION}_amd64.deb"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/intel-graphics-compiler/releases/download/igc-${INTEL_IGC_LEGACY_VERSION}/intel-igc-opencl_${INTEL_IGC_LEGACY_VERSION}_amd64.deb"
    curl -fsSLO --retry 5 --retry-all-errors "https://github.com/intel/compute-runtime/releases/download/${INTEL_NEO_LEGACY_VERSION}/intel-opencl-icd-legacy1_${INTEL_NEO_LEGACY_VERSION}_amd64.deb"
    apt-get install -y --no-install-recommends ./*.deb
  )
  rm -rf "$runtime_dir"
  # Also ensure VA-API drivers are installed for vainfo/libva
  apt-get install -y --no-install-recommends intel-media-va-driver mesa-va-drivers || true
fi

# 4. Create silo user/group & attach GPU groups
log "Creating silo service account and configuring GPU groups"
if ! getent group silo >/dev/null; then
  if getent group "$SILO_GID" >/dev/null; then
    # Reuse or allow non-unique if another group has SILO_GID; create silo group with default GID and add supplementary group
    groupadd -r silo
  else
    groupadd -r -g "$SILO_GID" silo
  fi
fi

if ! id silo >/dev/null 2>&1; then
  if [[ -n "$SILO_UID" ]]; then
    useradd -r -u "$SILO_UID" -g silo -d /var/lib/silo -s /usr/sbin/nologin -M silo
  else
    useradd -r -g silo -d /var/lib/silo -s /usr/sbin/nologin -M silo
  fi
fi

# Ensure silo belongs to SILO_GID if it wasn't its primary group
if [[ "$(id -g silo)" != "$SILO_GID" ]]; then
  media_grp="$(getent group "$SILO_GID" | cut -d: -f1 || true)"
  if [[ -n "$media_grp" ]]; then
    usermod -aG "$media_grp" silo
  fi
fi

for g in video render; do
  if getent group "$g" >/dev/null; then
    usermod -aG "$g" silo
  fi
done

for dev in /dev/dri/* /dev/nvidia*; do
  [[ -c "$dev" ]] || continue
  gid="$(stat -c %g "$dev")"
  [[ "$gid" == "0" ]] && continue
  grp="$(getent group "$gid" | cut -d: -f1 || true)"
  if [[ -z "$grp" ]]; then
    grp="dev${gid}"
    groupadd -g "$gid" "$grp"
  fi
  usermod -aG "$grp" silo
done

# 5. Directories & tmpfiles.d
log "Creating Silo data, transcode, and config directories"
install -d -o root -g root -m 0755 /etc/silo
install -d -o silo -g silo -m 0750 /var/lib/silo
install -d -o silo -g silo -m 0750 /var/lib/silo/artwork /var/lib/silo/compat /var/lib/silo/plugins
install -d -o silo -g silo -m 0750 /tmp/silo-transcode /tmp/silo-download-artifacts
install -d -o silo -g silo -m 0700 /tmp/silo-ebook-epub

cat >/etc/tmpfiles.d/silo.conf <<'EOF'
d /tmp/silo-transcode 0750 silo silo -
d /tmp/silo-download-artifacts 0750 silo silo -
d /tmp/silo-ebook-epub 0700 silo silo -
EOF

# 6. Configure PostgreSQL 18 (pg_stat_statements, local peer auth, silo superuser + db)
log "Configuring PostgreSQL ${PG_MAJOR} for Silo"
PG_CONF_DIR="/etc/postgresql/${PG_MAJOR}/main/conf.d"
install -d -o postgres -g postgres -m 0755 "$PG_CONF_DIR"
cat >"${PG_CONF_DIR}/00-silo.conf" <<'EOF'
# Managed by silo-proxmox-lxc
listen_addresses = 'localhost'
shared_preload_libraries = 'pg_stat_statements'
EOF
chown postgres:postgres "${PG_CONF_DIR}/00-silo.conf"

systemctl enable --now postgresql
systemctl restart postgresql

# Create silo superuser role & silo database (idempotent)
if ! su - postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='silo'\"" | grep -q 1; then
  su - postgres -c "psql -v ON_ERROR_STOP=1 -c \"CREATE ROLE silo WITH SUPERUSER LOGIN;\""
fi
if ! su - postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='silo'\"" | grep -q 1; then
  su - postgres -c "psql -v ON_ERROR_STOP=1 -c \"CREATE DATABASE silo OWNER silo ENCODING 'UTF8' LC_COLLATE 'en_US.UTF-8' LC_CTYPE 'en_US.UTF-8' TEMPLATE template0;\""
fi

# 7. Configure Redis (loopback + AOF)
if [[ "$ENABLE_REDIS" == "true" ]]; then
  log "Configuring Redis (127.0.0.1:6379, appendonly yes)"
  REDIS_CONF="/etc/redis/redis.conf"
  if [[ -f "$REDIS_CONF" ]]; then
    sed -i -E 's/^#?appendonly .*/appendonly yes/' "$REDIS_CONF"
    sed -i -E 's/^#?appendfsync .*/appendfsync everysec/' "$REDIS_CONF"
  fi
  systemctl enable --now redis-server
  systemctl restart redis-server
else
  systemctl disable --now redis-server 2>/dev/null || true
fi

# 8. Install silo-update and fetch official Silo binary from GHCR
log "Installing /usr/local/sbin/silo-update and fetching Silo (${SILO_TAG})"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/silo-update.sh" ]]; then
  install -m 0755 "${SCRIPT_DIR}/silo-update.sh" /usr/local/sbin/silo-update
elif [[ ! -x /usr/local/sbin/silo-update ]]; then
  echo "Warning: silo-update.sh not found beside install-silo-native.sh" >&2
  exit 1
fi
/usr/local/sbin/silo-update "$SILO_TAG"

# 9. Write /etc/silo/silo.env (preserving existing SECRET_KEY on re-runs)
log "Configuring /etc/silo/silo.env"
ENV_FILE="/etc/silo/silo.env"
if [[ ! -f "$ENV_FILE" ]]; then
  SECRET_KEY="$(openssl rand -base64 48 | tr -d '\n')"
  {
    echo "# Silo native LXC environment configuration"
    echo "# Back up SECRET_KEY separately from database dumps!"
    echo "SECRET_KEY=${SECRET_KEY}"
    echo "DATABASE_URL=postgres://silo@/silo?host=/var/run/postgresql&sslmode=disable"
    if [[ "$ENABLE_REDIS" == "true" ]]; then
      echo "REDIS_URL=redis://127.0.0.1:6379"
    fi
    echo "PORT=${SILO_PORT}"
    echo "JF_PORT=${SILO_JF_PORT}"
    echo "ABS_PORT=${SILO_ABS_PORT}"
    echo "SILO_PLUGIN_CACHE_DIR=/var/lib/silo/plugins"
    echo "POSTGRES_TUNE=auto"
    echo "POSTGRES_TUNE_MEMORY_BUDGET_PERCENT=50"
    echo "# Optional overrides (uncommenting makes these read-only in Admin UI):"
    echo "# SILO_FFMPEG_PATH=/usr/lib/jellyfin-ffmpeg/ffmpeg"
    echo "# SILO_HW_ACCEL=vaapi"
    echo "# SILO_HW_DEVICE=/dev/dri/renderD128"
  } >"$ENV_FILE"
  chown root:silo "$ENV_FILE"
  chmod 0640 "$ENV_FILE"
else
  echo "Keeping existing $ENV_FILE"
fi

# 10. Install and start systemd unit
log "Installing and starting silo.service"
cat >/etc/systemd/system/silo.service <<'EOF'
[Unit]
Description=Silo Media Server
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target redis-server.service
Requires=postgresql.service

[Service]
Type=simple
User=silo
Group=silo
WorkingDirectory=/var/lib/silo
Environment=HOME=/var/lib/silo
Environment=PATH=/usr/lib/postgresql/18/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=/etc/silo/silo.env
ExecStart=/usr/local/bin/silo
Restart=on-failure
RestartSec=5
TimeoutStopSec=120
AmbientCapabilities=CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_ADMIN

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now silo.service

# 11. Media readability check
if [[ -d "$SILO_MEDIA_DIR" ]]; then
  if su -s /bin/sh silo -c "test -r '$SILO_MEDIA_DIR' && test -x '$SILO_MEDIA_DIR'"; then
    log "Verified silo user ($(id silo)) can access $SILO_MEDIA_DIR"
  else
    echo "WARNING: silo user ($(id silo)) cannot read $SILO_MEDIA_DIR. Adjust ACLs or SILO_GID." >&2
  fi
fi

log "Waiting for Silo health endpoint on http://127.0.0.1:${SILO_PORT}/api/v1/health ..."
for i in $(seq 1 45); do
  if curl -fsS "http://127.0.0.1:${SILO_PORT}/api/v1/health" >/dev/null 2>&1; then
    echo "Silo is healthy!"
    curl -sS "http://127.0.0.1:${SILO_PORT}/api/v1/health"
    echo
    # Apply PostgreSQL auto-tuned startup settings (shared_buffers, etc.) written on first boot
    systemctl restart postgresql
    systemctl restart silo.service
    sleep 3
    break
  fi
  sleep 2
done

systemctl --no-pager status silo.service || true
