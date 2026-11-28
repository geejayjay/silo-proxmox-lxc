#!/usr/bin/env bash
# silo-update.sh - Fetch and install/update the official Silo binary from GHCR
# directly into a native Linux / Proxmox LXC installation (no Docker required).
#
# Usage:
#   silo-update [tag]           # default: latest (or e.g. build-3105)
#   silo-update --check [tag]   # check whether a newer build is available
set -euo pipefail

REPO="silo-server/silo-server"
INSTALL_PATH="/usr/local/bin/silo"
VERSION_FILE="/var/lib/silo/.installed-version"
CHECK_ONLY=false
TAG="latest"

for arg in "$@"; do
  case "$arg" in
    --check|-c) CHECK_ONLY=true ;;
    --help|-h)
      echo "Usage: $0 [--check] [tag]"
      echo "  tag: GHCR tag to install (default: latest, e.g. build-3105)"
      exit 0
      ;;
    *) TAG="$arg" ;;
  esac
done

case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

if [[ "$CHECK_ONLY" != true && "$(id -u)" -ne 0 ]]; then
  echo "Run as root to install or update $INSTALL_PATH" >&2
  exit 1
fi

TMP_BIN="$(mktemp /tmp/silo-bin.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT

python3 - "$REPO" "$TAG" "$ARCH" "$TMP_BIN" "$VERSION_FILE" "$CHECK_ONLY" <<'PYEOF'
import gzip, io, json, os, sys, tarfile, urllib.request

repo, tag, arch, out_path, version_file, check_only_str = sys.argv[1:7]
check_only = check_only_str == "true"

def http_json(url, token=None, accept=None):
    headers = {}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if accept:
        headers["Accept"] = accept
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.loads(resp.read().decode("utf-8"))

tok = http_json(f"https://ghcr.io/token?scope=repository:{repo}:pull")["token"]

accept_idx = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])
idx = http_json(f"https://ghcr.io/v2/{repo}/manifests/{tag}", token=tok, accept=accept_idx)

if "manifests" in idx:
    matches = [
        m for m in idx["manifests"]
        if m.get("platform", {}).get("architecture") == arch
        and m.get("platform", {}).get("os", "linux") == "linux"
    ]
    if not matches:
        sys.exit(f"No linux/{arch} manifest found for {repo}:{tag}")
    manifest_digest = matches[0]["digest"]
    man = http_json(
        f"https://ghcr.io/v2/{repo}/manifests/{manifest_digest}",
        token=tok,
        accept="application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json",
    )
else:
    manifest_digest = ""
    man = idx

cfg = http_json(f"https://ghcr.io/v2/{repo}/blobs/{man['config']['digest']}", token=tok)
labels = cfg.get("config", {}).get("Labels") or {}
remote_version = labels.get("org.opencontainers.image.version", tag)
remote_rev = labels.get("org.opencontainers.image.revision", "unknown")[:12]
remote_created = labels.get("org.opencontainers.image.created", "")
remote_sig = f"{remote_version} ({remote_rev})"

installed_sig = ""
if os.path.exists(version_file):
    with open(version_file, "r", encoding="utf-8") as f:
        installed_sig = f.read().strip()

print(f"Remote {repo}:{tag} ({arch}): {remote_sig} {remote_created}")
if installed_sig:
    print(f"Installed: {installed_sig}")

if check_only:
    sys.exit(0 if installed_sig == remote_sig else 2)

# Find the exact layer that copied /usr/local/bin/silo so we don't download ~1 GB.
layers = man["layers"]
target_layer = None
li = 0
for h in cfg.get("history", []):
    if h.get("empty_layer"):
        continue
    cmd = h.get("created_by", "")
    if "/usr/local/bin/silo" in cmd and "silo-darwin" not in cmd:
        target_layer = layers[li]
        break
    li += 1

candidate_layers = [target_layer] if target_layer else list(reversed(layers))

found = False
for layer in candidate_layers:
    digest = layer["digest"]
    size_mb = layer["size"] / 1024 / 1024
    print(f"Fetching layer {digest[:24]} ({size_mb:.1f} MiB)...")
    req = urllib.request.Request(
        f"https://ghcr.io/v2/{repo}/blobs/{digest}",
        headers={"Authorization": f"Bearer {tok}"},
    )
    with urllib.request.urlopen(req, timeout=300) as resp:
        with tarfile.open(fileobj=resp, mode="r|*") as tf:
            for member in tf:
                name = member.name.lstrip("./")
                if name == "usr/local/bin/silo" and member.isfile():
                    src = tf.extractfile(member)
                    with open(out_path, "wb") as dst:
                        while True:
                            chunk = src.read(1024 * 1024)
                            if not chunk:
                                break
                            dst.write(chunk)
                    found = True
                    break
    if found:
        break

if not found:
    sys.exit("Failed to locate usr/local/bin/silo in OCI image layers")

# Basic ELF magic check
with open(out_path, "rb") as f:
    magic = f.read(4)
if magic != b"\x7fELF":
    sys.exit(f"Extracted file is not a valid ELF binary (magic={magic!r})")

os.chmod(out_path, 0o755)
os.makedirs(os.path.dirname(version_file), exist_ok=True)
with open(version_file + ".new", "w", encoding="utf-8") as f:
    f.write(remote_sig + "\n")
print(f"Extracted {out_path} ({os.path.getsize(out_path)/1024/1024:.1f} MiB)")
PYEOF

if [[ "$CHECK_ONLY" == true ]]; then
  exit 0
fi

# Verify shared libraries resolve before swapping
if command -v ldd >/dev/null 2>&1; then
  if ldd "$TMP_BIN" | grep -q "not found"; then
    echo "Missing shared libraries for silo binary:" >&2
    ldd "$TMP_BIN" | grep "not found" >&2
    exit 1
  fi
fi

WAS_ACTIVE=false
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet silo.service 2>/dev/null; then
  WAS_ACTIVE=true
  echo "Stopping silo.service for binary update..."
  systemctl stop silo.service
fi

install -m 0755 "$TMP_BIN" "$INSTALL_PATH"
if [[ -f "${VERSION_FILE}.new" ]]; then
  mv "${VERSION_FILE}.new" "$VERSION_FILE"
  if id silo >/dev/null 2>&1; then
    chown silo:silo "$VERSION_FILE" || true
  fi
fi

echo "Installed Silo to $INSTALL_PATH ($(cat "$VERSION_FILE" 2>/dev/null || echo 'unknown'))"

if [[ "$WAS_ACTIVE" == true ]]; then
  echo "Starting silo.service..."
  systemctl start silo.service
  systemctl --no-pager status silo.service || true
fi
