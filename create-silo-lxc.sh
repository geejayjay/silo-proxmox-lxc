#!/usr/bin/env bash
# create-silo-lxc.sh - Create and provision a native Debian 13 (Trixie) Proxmox LXC for Silo.
# Run on a Proxmox VE host as root.
#
# Example:
#   CTID=104 IP=192.168.2.104/24 GW=192.168.2.1 MEDIA_HOST_PATH=/mnt/hdd-pool/Media ./create-silo-lxc.sh
set -euo pipefail

CTID="${CTID:-104}"
HOSTNAME="${HOSTNAME:-silo}"
STORAGE="${STORAGE:-local-lvm}"
TEMPLATE="${TEMPLATE:-}"
DISK_SIZE="${DISK_SIZE:-16}"
CORES="${CORES:-6}"
MEMORY="${MEMORY:-4096}"
SWAP="${SWAP:-1024}"
BRIDGE="${BRIDGE:-vmbr0}"
IP="${IP:-dhcp}"
GW="${GW:-}"
FASTLANE_BRIDGE="${FASTLANE_BRIDGE:-}"
FASTLANE_IP="${FASTLANE_IP:-}"
FASTLANE_MTU="${FASTLANE_MTU:-65330}"
MEDIA_HOST_PATH="${MEDIA_HOST_PATH:-}"
MEDIA_CT_PATH="${MEDIA_CT_PATH:-/mnt/media}"
MEDIA_RO="${MEDIA_RO:-0}"
GPU_PASSTHROUGH="${GPU_PASSTHROUGH:-auto}"
RENDER_GID="${RENDER_GID:-993}"
VIDEO_GID="${VIDEO_GID:-44}"
TIMEZONE="${TIMEZONE:-UTC}"
ONBOOT="${ONBOOT:-1}"
SILO_GID="${SILO_GID:-110}"
SILO_TAG="${SILO_TAG:-latest}"
ENABLE_REDIS="${ENABLE_REDIS:-true}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v pct >/dev/null 2>&1; then
  echo "This script must be run on a Proxmox VE host (pct not found)." >&2
  exit 1
fi

if pct status "$CTID" >/dev/null 2>&1; then
  echo "CT $CTID already exists! Choose another CTID or destroy/back up CT $CTID first." >&2
  exit 1
fi

if [[ -z "$TEMPLATE" ]]; then
  TEMPLATE="$(pveam list local | awk '/debian-13-standard/{print $1; exit}')"
  if [[ -z "$TEMPLATE" ]]; then
    echo "Downloading Debian 13 (Trixie) LXC template to 'local'..."
    pveam update
    tpl_name="$(pveam available -section system | awk '/debian-13-standard/{print $2; exit}')"
    pveam download local "$tpl_name"
    TEMPLATE="local:vztmpl/${tpl_name}"
  fi
fi

NET0="name=eth0,bridge=${BRIDGE},ip=${IP},type=veth"
if [[ "$IP" != "dhcp" && -n "$GW" ]]; then
  NET0="${NET0},gw=${GW}"
fi

ARGS=(
  "$CTID" "$TEMPLATE"
  --hostname "$HOSTNAME"
  --ostype debian
  --arch amd64
  --unprivileged 1
  --features "nesting=1,keyctl=1"
  --cores "$CORES"
  --memory "$MEMORY"
  --swap "$SWAP"
  --rootfs "${STORAGE}:${DISK_SIZE}"
  --net0 "$NET0"
  --onboot "$ONBOOT"
  --timezone "$TIMEZONE"
  --tags "media;silo"
)

if [[ -n "$FASTLANE_BRIDGE" && -n "$FASTLANE_IP" ]]; then
  ARGS+=(--net1 "name=eth1,bridge=${FASTLANE_BRIDGE},ip=${FASTLANE_IP},mtu=${FASTLANE_MTU},type=veth")
fi

if [[ -n "$MEDIA_HOST_PATH" ]]; then
  mp_spec="${MEDIA_HOST_PATH},mp=${MEDIA_CT_PATH}"
  [[ "$MEDIA_RO" == "1" ]] && mp_spec="${mp_spec},ro=1"
  ARGS+=(--mp0 "$mp_spec")
fi

if [[ "$GPU_PASSTHROUGH" == "true" ]] || [[ "$GPU_PASSTHROUGH" == "auto" && -e /dev/dri/renderD128 ]]; then
  ARGS+=(--dev0 "/dev/dri/renderD128,gid=${RENDER_GID}")
  [[ -e /dev/dri/card0 ]] && ARGS+=(--dev1 "/dev/dri/card0,gid=${VIDEO_GID}")
fi

echo "==> Creating Proxmox LXC $CTID ($HOSTNAME)..."
pct create "${ARGS[@]}"
pct start "$CTID"
sleep 3

echo "==> Pushing installer scripts into CT $CTID..."
pct push "$CTID" "${SCRIPT_DIR}/install-silo-native.sh" /root/install-silo-native.sh --perms 0755
pct push "$CTID" "${SCRIPT_DIR}/silo-update.sh" /root/silo-update.sh --perms 0755

echo "==> Running native Silo provisioning inside CT $CTID..."
pct exec "$CTID" -- env \
  SILO_TAG="$SILO_TAG" \
  SILO_GID="$SILO_GID" \
  SILO_MEDIA_DIR="$MEDIA_CT_PATH" \
  ENABLE_REDIS="$ENABLE_REDIS" \
  /root/install-silo-native.sh

echo ""
echo "==> Silo LXC $CTID is ready!"
echo "    Web UI:   http://${IP%%/*}:8080"
echo "    Jellyfin: http://${IP%%/*}:8096"
echo "    Update:   pct exec $CTID -- /usr/local/sbin/silo-update"
