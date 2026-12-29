#!/bin/bash
set -euo pipefail
INSTALLER_VERSION="1.2.14"
DEFAULT_PASSWORD="${DEFAULT_PASSWORD:-default_PASSWORD_8675309}"

STACK_VERSION="${STACK_VERSION:-9.5.6}"
STACK_DIR="${STACK_DIR:-}"
RPM_DIR="${RPM_DIR:-/opt/elastic-installer/rpms}"
IMAGE_DIR="${IMAGE_DIR:-/opt/elastic-installer/container-images}"
TMPDIR_BASE="${TMPDIR_BASE:-}"   # podman load temp dir (needs space for large tars); override with --tmpdir

# Secondary-disk storage (recommended: /var is often too small for container images/layers)
# Defaults are hard-coded for this deployment; override with --data-disk/--data-mount/--skip-disk-setup.
DATA_DISK="${DATA_DISK:-}"                  # auto-resolved from DATA_MOUNT or non-OS disk (never assume /dev/sdb)
DATA_MOUNT="${DATA_MOUNT:-/mnt/elastic}"
SETUP_DISK=false
SKIP_DISK_SETUP=false
FORCE_DISK_SETUP=false

# Canonical image names match Iron Bank provenance.
ES_IMAGE="registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${STACK_VERSION}"
KIBANA_IMAGE="registry1.dso.mil/ironbank/elastic/kibana/kibana:${STACK_VERSION}"
AGENT_IMAGE="registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${STACK_VERSION}"
# Legacy names (old tarballs / old installs) accepted for compatibility.
ES_IMAGE_LEGACY="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"
KIBANA_IMAGE_LEGACY="docker.elastic.co/kibana/kibana:${STACK_VERSION}"
AGENT_IMAGE_LEGACY="docker.elastic.co/elastic-agent/elastic-agent:${STACK_VERSION}"
AGENT_IMAGE_LEGACY2="docker.elastic.co/beats/elastic-agent:${STACK_VERSION}"

# Elasticsearch FIPS mode (requires Platinum/Enterprise/Trial license; auto-bootstrapped when license staged)
ES_FIPS="${ES_FIPS:-true}"

# Airgap / Elastic Defend support (auto-enabled when EPR tarball/image is present)
# Default to FIPS-enabled EPR image; airgap on by default for this installer.
AIRGAP="true"
EPR_IMAGE="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"
EPR_IMAGE_FIPS="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"
NGINX_IMAGE="registry1.dso.mil/ironbank/opensource/nginx/nginx:1.31.11"
ARTIFACTS_PORT="${ARTIFACTS_PORT:-9080}"
ARTIFACTS_DIR=""          # host dir containing mirrored artifacts (defaults to $STACK_DIR/artifacts)

# CDN fallback registries (tried when tar.gz missing and primary registry unreachable)
# Elastic public mirror (works for community images without Iron Bank auth).
ES_CDN_IMAGE="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"
KIBANA_CDN_IMAGE="docker.elastic.co/kibana/kibana:${STACK_VERSION}"
AGENT_CDN_IMAGE="docker.elastic.co/elastic-beats/elastic-agent:${STACK_VERSION}"
NGINX_CDN_IMAGE="docker.io/library/nginx:${NGINX_IMAGE##*:}"
# Public Docker Hub mirrors for when Elastic registry is also unreachable.
ES_DOCKERHUB="elasticsearch:${STACK_VERSION}"
KIBANA_DOCKERHUB="kibana:${STACK_VERSION}"
AGENT_DOCKERHUB="elastic/elastic-agent:${STACK_VERSION}"
NGINX_DOCKERHUB="nginx:${NGINX_IMAGE##*:}"

# Optional NPM (NOT Iron Bank / NOT FIPS) -- off by default
WITH_NPM=false
NPM_IMAGE="docker.io/jc21/nginx-proxy-manager:2.12.3"

# Passwords default to DEFAULT_PASSWORD for all password-related calls (override with --password or env).
USER_PASSWORD="${USER_PASSWORD:-${DEFAULT_PASSWORD}}"
ELASTIC_PASSWORD="${ELASTIC_PASSWORD:-}"
KIBANA_SYSTEM_PASSWORD="${KIBANA_SYSTEM_PASSWORD:-}"
# License (plaintext JSON, or an openssl-encrypted bundle for safe repo storage)
LICENSE_FILE=""
LICENSE_ENC=""
LICENSE_PASS="${LICENSE_PASS:-${DEFAULT_PASSWORD}}"

CERTS_DIR=""
EXTERNAL_CA=""
EXTERNAL_ES_CERT=""    EXTERNAL_ES_KEY=""
EXTERNAL_KIBANA_CERT="" EXTERNAL_KIBANA_KEY=""
EXTERNAL_FLEET_CERT="" EXTERNAL_FLEET_KEY=""

log() { printf '\n[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run as root (sudo)."

MODE="install"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --up) MODE="up"; shift ;;
    --down) MODE="down"; shift ;;
    --status) MODE="status"; shift ;;
    --apply-license) MODE="apply-license"; LICENSE_FILE="${2:-}"; shift 2 ;;
    --apply-license-enc) MODE="apply-license"; LICENSE_ENC="${2:-}"; shift 2 ;;
    --license) LICENSE_FILE="$2"; shift 2 ;;
    --license-enc) LICENSE_ENC="$2"; shift 2 ;;
    --license-pass) LICENSE_PASS="$2"; shift 2 ;;
    --password) USER_PASSWORD="$2"; ELASTIC_PASSWORD="$2"; KIBANA_SYSTEM_PASSWORD="$2"; shift 2 ;;
    --airgap) AIRGAP=true; shift ;;
    --no-airgap) AIRGAP=false; shift ;;
    --fips) ES_FIPS=true; shift ;;
    --no-fips) ES_FIPS=false; shift ;;
    --epr-image) EPR_IMAGE="$2"; shift 2 ;;
    --nginx-image) NGINX_IMAGE="$2"; shift 2 ;;
    --artifacts-port) ARTIFACTS_PORT="$2"; shift 2 ;;
    --artifacts-dir) ARTIFACTS_DIR="$2"; shift 2 ;;
    --with-npm) WITH_NPM=true; shift ;;
    --npm-image) NPM_IMAGE="$2"; shift 2 ;;
    --data-disk) DATA_DISK="$2"; SETUP_DISK=true; FORCE_DISK_SETUP=true; shift 2 ;;
    --data-mount) DATA_MOUNT="$2"; shift 2 ;;
    --setup-disk) SETUP_DISK=true; FORCE_DISK_SETUP=true; shift ;;
    --skip-disk-setup) SKIP_DISK_SETUP=true; shift ;;
    --stack-dir) STACK_DIR="$2"; shift 2 ;;
    --version) STACK_VERSION="$2"; ES_IMAGE="registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${STACK_VERSION}"; KIBANA_IMAGE="registry1.dso.mil/ironbank/elastic/kibana/kibana:${STACK_VERSION}"; AGENT_IMAGE="registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${STACK_VERSION}"; ES_IMAGE_LEGACY="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"; KIBANA_IMAGE_LEGACY="docker.elastic.co/kibana/kibana:${STACK_VERSION}"; AGENT_IMAGE_LEGACY="docker.elastic.co/elastic-agent/elastic-agent:${STACK_VERSION}"; AGENT_IMAGE_LEGACY2="docker.elastic.co/beats/elastic-agent:${STACK_VERSION}"; EPR_IMAGE="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"; EPR_IMAGE_FIPS="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"; shift 2 ;;
    --image-dir) IMAGE_DIR="$2"; shift 2 ;;
    --tmpdir) TMPDIR_BASE="$2"; shift 2 ;;
    --rpm-dir) RPM_DIR="$2"; shift 2 ;;
    --certs-dir) CERTS_DIR="$2"; shift 2 ;;
    --ca-cert) EXTERNAL_CA="$2"; shift 2 ;;
    --es-cert) EXTERNAL_ES_CERT="$2"; shift 2 ;;
    --es-key) EXTERNAL_ES_KEY="$2"; shift 2 ;;
    --kibana-cert) EXTERNAL_KIBANA_CERT="$2"; shift 2 ;;
    --kibana-key) EXTERNAL_KIBANA_KEY="$2"; shift 2 ;;
    --fleet-cert) EXTERNAL_FLEET_CERT="$2"; shift 2 ;;
    --fleet-key) EXTERNAL_FLEET_KEY="$2"; shift 2 ;;
    -h|--help) sed -n '1,80p' "$0"; exit 0 ;;
    up|down|status) shift ;;
    *) die "Unknown arg: $1" ;;
  esac
done

# Physical disk ancestors of /, /boot, /boot/efi (through LVM/device-mapper).
is_os_disk() {
  local disk="$1" m src d base abase
  [[ -n "$disk" && -b "$disk" ]] || return 1
  base="${disk##*/}"
  for m in / /boot /boot/efi; do
    src=$(findmnt -no SOURCE "$m" 2>/dev/null | head -1 | sed 's/\[.*\]//' || true)
    [[ -n "$src" ]] || continue
    for d in $(lsblk -s -n -r -o NAME "$src" 2>/dev/null || true); do
      abase="${d##*/}"
      if [[ "$base" == "$abase" ]]; then return 0; fi
      case "$abase" in
        "${base}"[0-9]*|"${base}"p[0-9]*) return 0 ;;
      esac
    done
  done
  return 1
}

# Resolve secondary disk safely. Linux device letters (sda/sdb) can re-enumerate across
# reboots (e.g. after RAM/vCPU changes), so NEVER blindly assume /dev/sdb is non-OS.
if mountpoint -q "$DATA_MOUNT" 2>/dev/null; then
  msrc=$(findmnt -no SOURCE "$DATA_MOUNT" 2>/dev/null | head -1 | sed 's/\[.*\]//' || true)
  if [[ -n "$msrc" && -b "$msrc" ]]; then
    pdisk=$(lsblk -s -n -r -o NAME,TYPE "$msrc" 2>/dev/null | awk '$2=="disk" {print $1}' | head -1 || true)
    if [[ -n "$pdisk" ]]; then
      resolved_disk="/dev/${pdisk##*/}"
      if [[ -z "$DATA_DISK" ]]; then DATA_DISK="$resolved_disk"; fi
    fi
  fi
  # Already mounted: skip partition/format so re-runs never touch the data disk layout.
  if [[ "$FORCE_DISK_SETUP" != "true" ]]; then
    SKIP_DISK_SETUP=true
  fi
  SETUP_DISK=true
  log "Data mount $DATA_MOUNT already mounted from ${msrc:-unknown} (backing disk ${DATA_DISK:-unknown}); skipping partition/format."
elif [[ -z "$DATA_DISK" ]]; then
  for cand in /dev/sdb /dev/sdc /dev/sdd /dev/vdb /dev/vdc; do
    [[ -b "$cand" ]] || continue
    if ! is_os_disk "$cand"; then DATA_DISK="$cand"; break; fi
  done
  if [[ -n "$DATA_DISK" && -b "$DATA_DISK" && "$SKIP_DISK_SETUP" != "true" ]]; then
    SETUP_DISK=true
  fi
fi
if [[ -n "$DATA_DISK" ]] && is_os_disk "$DATA_DISK"; then
  die "Refusing to use OS/root disk ($DATA_DISK) for DATA_MOUNT=$DATA_MOUNT"
fi

# Resolve STACK_DIR default. Prefer /mnt/elastic when mounted (or being set up) to keep
# large container/stack data off the OS /var partition.
if [[ -z "$STACK_DIR" ]]; then
  if mountpoint -q "$DATA_MOUNT" 2>/dev/null || [[ "$SETUP_DISK" == "true" ]]; then
    STACK_DIR="${DATA_MOUNT}/elastic-stack"
  elif [[ -d /opt/elastic-stack && ! -L /opt/elastic-stack ]]; then
    STACK_DIR="/opt/elastic-stack"   # preserve existing install
  else
    STACK_DIR="/opt/elastic-stack"
  fi
fi
[[ -n "$TMPDIR_BASE" ]] || TMPDIR_BASE="${STACK_DIR}/tmp"

# Auto-enable airgap when the EPR tarball or image is present (allows zero-arg airgap installs).
if [[ -z "$AIRGAP" ]]; then
  if [[ -f "$IMAGE_DIR/package-registry-${STACK_VERSION}-fips.tar.gz" ]] || [[ -f "$IMAGE_DIR/package-registry-${STACK_VERSION}.tar.gz" ]] ||      (command -v podman >/dev/null 2>&1 && podman image exists "$EPR_IMAGE" 2>/dev/null); then
    AIRGAP=true
  else
    AIRGAP=false
  fi
fi
log "Airgap mode=${AIRGAP} (override with --airgap / --no-airgap)"


# ---------- secondary disk / storage setup ----------
# Moves podman container storage and the Elastic stack onto a dedicated disk mounted at DATA_MOUNT.
# This avoids filling the OS /var partition with large images (EPR, etc.).

setup_data_disk() {
  local disk="$DATA_DISK" mount="$DATA_MOUNT"
  [[ -n "$disk" ]] || die "--data-disk is required (e.g. --data-disk /dev/sdb)"
  [[ -b "$disk" ]] || die "Data disk not found or not a block device: $disk"
  command -v parted >/dev/null 2>&1 || die "parted is required (dnf install -y parted)"
  command -v mkfs.xfs >/dev/null 2>&1 || die "mkfs.xfs is required (xfsprogs)"

  # Safety: refuse to touch the OS disk.
  local root_src root_disk
  root_src=$(findmnt -no SOURCE / | sed 's/\[.*\]//')
  root_disk=$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -1 || true)
  root_disk="${root_disk:+/dev/${root_disk}}"
  if [[ "$disk" == "$root_disk" || "$disk" == "$root_src" ]]; then
    die "Refusing to use OS/root disk ($disk)"
  fi

  # Safety: refuse if any partition on the disk is mounted somewhere unexpected.
  local mounted_pts
  mounted_pts=$(lsblk -no MOUNTPOINT "$disk" 2>/dev/null | grep -v '^$' || true)
  if [[ -n "$mounted_pts" ]]; then
    if echo "$mounted_pts" | grep -qx "$mount"; then
      log "Data disk $disk already mounted at $mount; ensuring storage config..."
    else
      die "Disk $disk has mounted partitions ($mounted_pts); unmount them or choose a different disk"
    fi
  fi

  log "Setting up data disk $disk mounted at $mount"
  local part="${disk}1"
  if [[ ! -b "$part" ]]; then
    log "Partitioning $disk (GPT, single partition)..."
    parted -s "$disk" mklabel gpt
    parted -s "$disk" mkpart primary xfs 1MiB 100%
    parted -s "$disk" set 1 lvm off 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 2
    part="${disk}1"
    [[ -b "$part" ]] || part="${disk}p1"
    [[ -b "$part" ]] || die "Expected partition not found after partitioning ($disk)"
  else
    log "Using existing partition $part"
  fi

  if ! blkid "$part" 2>/dev/null | grep -q 'TYPE='; then
    log "Formatting $part as xfs (label=elastic-data)..."
    mkfs.xfs -L elastic-data "$part"
  else
    log "Partition $part already has a filesystem; not reformatting."
  fi

  mkdir -p "$mount"
  local uuid
  uuid=$(blkid -s UUID -o value "$part")
  [[ -n "$uuid" ]] || die "Could not read UUID for $part"
  if ! grep -q "$uuid" /etc/fstab; then
    echo "UUID=${uuid}  ${mount}  xfs  defaults,nofail  0 2" >> /etc/fstab
    log "Added $mount to /etc/fstab (UUID=$uuid)"
  fi
  if ! mountpoint -q "$mount"; then
    mount "$mount"
  fi
  mountpoint -q "$mount" || die "$mount is not mounted"

  # Prepare directories.
  mkdir -p "$mount/containers/storage" "$mount/containers/runroot" "$mount/elastic-stack" "$mount/tmp"
  chmod 700 "$mount/elastic-stack" "$mount/tmp"
  # Podman runroot is normally /run/containers/storage (tmpfs) — keep it there unless overridden.
  # We store graphroot on the data disk.
  mkdir -p /etc/containers/storage.conf.d
  cat > /etc/containers/storage.conf.d/99-elastic-storage.conf <<CONF
[storage]
driver = "overlay"
graphroot = "${mount}/containers/storage"
runroot = "/run/containers/storage"
CONF
  # Also set graphroot in main storage.conf (RHEL9/podman may not honor drop-in for this key).
  if [[ -f /etc/containers/storage.conf ]]; then
    if grep -q '^graphroot = ' /etc/containers/storage.conf; then
      sed -i "s|^graphroot = .*|graphroot = \"${mount}/containers/storage\"|" /etc/containers/storage.conf
    elif grep -q '^#graphroot = ' /etc/containers/storage.conf; then
      sed -i "s|^#graphroot = .*|graphroot = \"${mount}/containers/storage\"|" /etc/containers/storage.conf
    fi
  fi
  log "Configured podman graphroot -> ${mount}/containers/storage"

  # Apply new storage config only if graphroot is not already on the data disk
  # (idempotent re-runs must not stop healthy containers or run podman system migrate).
  local current_graphroot
  current_graphroot=$(podman info --format '{{.Store.GraphRoot}}' 2>/dev/null || echo "")
  if [[ "$current_graphroot" != "${mount}/containers/storage" ]]; then
    if command -v podman >/dev/null 2>&1; then
      if [[ -n "$(podman ps -q 2>/dev/null)" ]]; then
        log "Stopping running containers before podman system migrate..."
        podman stop -a >/dev/null 2>&1 || true
      fi
      podman system migrate >/dev/null 2>&1 || true
    fi
  else
    log "Podman graphroot already ${mount}/containers/storage; skipping storage migration."
  fi

  # Migrate existing podman data if present and target is empty.
  local old="/var/lib/containers/storage"
  if [[ -d "$old" ]] && [[ "$(ls -A "$old" 2>/dev/null)" ]] && [[ ! "$(ls -A "${mount}/containers/storage" 2>/dev/null)" ]]; then
    # Stop running containers to avoid inconsistent copy.
    if command -v podman >/dev/null 2>&1 && [[ -n "$(podman ps -q 2>/dev/null)" ]]; then
      log "Stopping running containers before storage migration..."
      podman stop -a >/dev/null 2>&1 || true
    fi
    log "Migrating existing podman storage from $old to ${mount}/containers/storage (this may take a while)..."
    if command -v rsync >/dev/null 2>&1; then
      rsync -aHAX --numeric-ids "$old"/ "${mount}/containers/storage"/
    else
      cp -a "$old"/. "${mount}/containers/storage"/
    fi
    # Remove db state that embeds the old graphroot path; podman will rebuild it.
    rm -f "${mount}/containers/storage/db.sql" "${mount}/containers/storage/libpod/bolt_state.db"
    log "Migration complete. Old data left at $old (remove manually after verifying)."
  fi

  # SELinux contexts for the new locations.
  if command -v semanage >/dev/null; then
    semanage fcontext -a -e /var/lib/containers "${mount}/containers" 2>/dev/null || \
      semanage fcontext -m -e /var/lib/containers "${mount}/containers" 2>/dev/null || true
    # Mountpoint root itself must be mnt_t (NOT unlabeled_t and NOT container_file_t).
    semanage fcontext -a -t mnt_t "$mount" 2>/dev/null || semanage fcontext -m -t mnt_t "$mount" 2>/dev/null || true
    restorecon -F "$mount" >/dev/null 2>&1 || true
    semanage fcontext -a -t container_file_t "${mount}/elastic-stack/certs(/.*)?" 2>/dev/null || true
  fi

  # fapolicyd: allow execution/reads under the new container storage.
  if [ -d /etc/fapolicyd/rules.d ]; then
    local fap=/etc/fapolicyd/rules.d/15-podman-containers.rules
    if [[ -f "$fap" ]] && ! grep -q "$mount/containers" "$fap"; then
      printf 'allow perm=any all : dir=%s/containers/\n' "$mount" >> "$fap"
      fagenrules --load || true
      systemctl restart fapolicyd || true
    fi
  fi

  # Migrate existing Elastic stack dir to the data disk (keeps a compat symlink).
  for old_stack in /opt/elastic-stack /opt/elastic; do
    if [[ -d "$old_stack" && ! -L "$old_stack" && "$old_stack" != "${mount}/elastic-stack" ]]; then
      if [[ -z "$(ls -A "${mount}/elastic-stack" 2>/dev/null)" ]]; then
        log "Migrating $old_stack -> ${mount}/elastic-stack ..."
        if command -v rsync >/dev/null 2>&1; then
          rsync -aHAX "$old_stack"/ "${mount}/elastic-stack"/
        else
          cp -a "$old_stack"/. "${mount}/elastic-stack"/
        fi
      fi
      mv "$old_stack" "${old_stack}.pre-migrate"
      ln -s "${mount}/elastic-stack" "$old_stack"
      log "Symlinked $old_stack -> ${mount}/elastic-stack (old dir at ${old_stack}.pre-migrate)"
    fi
  done

  log "Data disk ready: mount=$mount graphroot=${mount}/containers/storage stack=${mount}/elastic-stack"
}

# ---------- license helpers ----------
# Decrypts an openssl-encrypted license bundle to stdout.
# Bundle format: openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -in license.json -out license.enc
decrypt_license() {
  local enc="$1" pass="$2"
  [[ -f "$enc" ]] || die "Encrypted license not found: $enc"
  command -v openssl >/dev/null 2>&1 || die "openssl is required to decrypt the license"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in "$enc" -pass "pass:${pass}"
}

# Resolve license JSON to a temp file (prints path). Caller removes it.
resolve_license_file() {
  local out="$1"
  local script_dir
  script_dir="$(cd "$(dirname "$0")" && pwd)"
  if [[ -n "$LICENSE_FILE" ]]; then
    [[ -f "$LICENSE_FILE" ]] || die "License file not found: $LICENSE_FILE"
    cp -f "$LICENSE_FILE" "$out"
    return 0
  fi
  local enc="$LICENSE_ENC"
  local auto_enc=false
  if [[ -z "$enc" ]]; then
    # Prefer an unencrypted license file already present on disk (no passphrase needed).
    local plain=""
    for cand in "$script_dir"/peo-iews-*.json "$script_dir"/license/license.json "$script_dir"/license.json; do
      if [[ -f "$cand" ]]; then plain="$cand"; break; fi
    done
    if [[ -n "$plain" ]]; then
      cp -f "$plain" "$out"
      return 0
    fi
    if [[ -f "$script_dir/license/license.enc" ]]; then
      enc="$script_dir/license/license.enc"
      auto_enc=true
    fi
  fi
  if [[ -n "$enc" ]]; then
    [[ -f "$enc" ]] || { [[ "$auto_enc" == "true" ]] && return 1; die "Encrypted license not found: $enc"; }
    if [[ -z "$LICENSE_PASS" && -t 0 ]]; then
      read -r -s -p "License decryption password: " LICENSE_PASS || true; echo
    fi
    if [[ -z "$LICENSE_PASS" ]]; then
      if [[ "$auto_enc" == "true" ]]; then
        log "Skipping encrypted license ($enc): no passphrase supplied (set LICENSE_PASS or --license-pass, or place plaintext license on host)."
        return 1
      fi
      die "License decryption password required (--license-pass or LICENSE_PASS)"
    fi
    if ! decrypt_license "$enc" "$LICENSE_PASS" > "$out" 2>/dev/null; then
      rm -f "$out"
      if [[ "$auto_enc" == "true" ]]; then
        log "WARNING: could not decrypt auto-detected license ($enc); continuing without staged license."
        return 1
      fi
      die "Failed to decrypt license (wrong password or corrupt file)"
    fi
    return 0
  fi
  return 1
}

apply_license() {
  local licfile="$1"
  [[ -f "$licfile" ]] || die "License file not found: $licfile"
  command -v jq >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1 || die "jq or python3 required to apply license"
  # Basic sanity check (do not print license contents)
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "import json; d=json.load(open('$licfile')); assert 'license' in d or 'licenses' in d" 2>/dev/null \
      || die "License file does not look like an Elastic license JSON"
  fi
  local ca="$STACK_DIR/certs/ca/ca.crt"
  [[ -f "$ca" ]] || die "CA not found at $ca (is the stack installed?)"
  ELASTIC_PASSWORD="$(sed -n 's/^ELASTIC_PASSWORD=//p' "$STACK_DIR/.env" | tail -n 1)"
  [[ -n "$ELASTIC_PASSWORD" ]] || die "ELASTIC_PASSWORD missing from $STACK_DIR/.env"
  log "Applying Elastic license..."
  local resp http
  resp=$(mktemp)
  http=$(curl -sS --cacert "$ca" -o "$resp" -w '%{http_code}' -u "elastic:${ELASTIC_PASSWORD}" \
    -X PUT "https://localhost:9200/_license?acknowledge=true" \
    -H 'Content-Type: application/json' --data-binary @"$licfile" 2>/dev/null || echo 000)
  if [[ "$http" != "200" ]]; then
    echo "License apply failed (HTTP $http):" >&2; cat "$resp" >&2; rm -f "$resp"; return 1
  fi
  log "License applied. Current license:"
  curl -sS --cacert "$ca" -u "elastic:${ELASTIC_PASSWORD}" "https://localhost:9200/_license" 2>/dev/null \
    | python3 -c "import sys,json; d=json.load(sys.stdin)['license']; print('  type={} status={} issued_to={} expiry={}'.format(d.get('type'),d.get('status'),d.get('issued_to'),d.get('expiry_date_in_millis')))" 2>/dev/null || true
  rm -f "$resp"
}

if [[ "$MODE" == "down" ]]; then cd "$STACK_DIR" && podman-compose -f compose.yaml down; exit 0; fi
if [[ "$MODE" == "status" ]]; then cd "$STACK_DIR" && podman-compose -f compose.yaml ps; exit 0; fi
if [[ "$MODE" == "up" ]]; then exec "$STACK_DIR/start-stack.sh" up; fi
if [[ "$MODE" == "apply-license" ]]; then
  tmplic=$(mktemp /tmp/elastic-license.XXXXXX.json)
  trap 'rm -f "$tmplic"' EXIT
  resolve_license_file "$tmplic" || die "Provide --license or --license-enc (or place license/license.enc next to installer)"
  apply_license "$tmplic"
  rm -f "$tmplic"; trap - EXIT
  exit 0
fi

DEFAULT_IP=$(hostname -I | awk '{print $1}')
DEFAULT_HOSTNAME=$(hostname -f)
# On non-interactive re-runs keep existing HOST_IP/HOST_NAME so already-issued cert SANs stay valid.
if [[ -f "$STACK_DIR/.env" ]]; then
  ENV_HOST_IP=$(sed -n 's/^HOST_IP=//p' "$STACK_DIR/.env" | tail -n 1)
  ENV_HOST_NAME=$(sed -n 's/^HOST_NAME=//p' "$STACK_DIR/.env" | tail -n 1)
  [[ -n "$ENV_HOST_IP" ]] && DEFAULT_IP="$ENV_HOST_IP"
  [[ -n "$ENV_HOST_NAME" ]] && DEFAULT_HOSTNAME="$ENV_HOST_NAME"
fi
USER_IP=""
USER_HOSTNAME=""
USER_ELASTIC_PASSWORD=""
if [[ -t 0 ]]; then
  read -r -p "Elastic IP address [${DEFAULT_IP}]: " USER_IP || true
  read -r -p "Elastic hostname/FQDN [${DEFAULT_HOSTNAME}]: " USER_HOSTNAME || true
  read -r -s -p "Elastic 'elastic' user password [${USER_PASSWORD}]: " USER_ELASTIC_PASSWORD || true
  echo
  if [[ -n "$USER_ELASTIC_PASSWORD" ]]; then
    USER_ELASTIC_PASSWORD2=""
    read -r -s -p "Confirm elastic password: " USER_ELASTIC_PASSWORD2 || true
    echo
    [[ "$USER_ELASTIC_PASSWORD" == "${USER_ELASTIC_PASSWORD2:-}" ]] || die "Passwords do not match."
  fi
else
  log "Non-interactive stdin: IP=${DEFAULT_IP} HOST=${DEFAULT_HOSTNAME} password=[default]"
fi
HOST_IP=${USER_IP:-$DEFAULT_IP}
HOST_NAME=${USER_HOSTNAME:-$DEFAULT_HOSTNAME}
[[ -n "$HOST_NAME" ]] || HOST_NAME="$HOST_IP"

log "Installer v${INSTALLER_VERSION} | Stack ${STACK_VERSION} | IP=${HOST_IP} HOST=${HOST_NAME}"

# ---------- data disk (optional but recommended) ----------
if [[ "$SETUP_DISK" == "true" && "$SKIP_DISK_SETUP" != "true" ]]; then
  setup_data_disk
fi
# If the data mount exists, ensure podman storage is pointed at it (idempotent).
if mountpoint -q "$DATA_MOUNT" 2>/dev/null && [[ ! -f /etc/containers/storage.conf.d/99-elastic-storage.conf ]]; then
  log "Data mount $DATA_MOUNT detected; configuring podman storage on it..."
  mkdir -p "$DATA_MOUNT/containers/storage" "$DATA_MOUNT/elastic-stack" "$DATA_MOUNT/tmp"
  chmod 700 "$DATA_MOUNT/elastic-stack" "$DATA_MOUNT/tmp" 2>/dev/null || true
  mkdir -p /etc/containers/storage.conf.d
  cat > /etc/containers/storage.conf.d/99-elastic-storage.conf <<CONF
[storage]
driver = "overlay"
graphroot = "${DATA_MOUNT}/containers/storage"
runroot = "/run/containers/storage"
CONF
  # Also set graphroot in main storage.conf (RHEL9/podman may not honor drop-in for this key).
  if [[ -f /etc/containers/storage.conf ]]; then
    if grep -q '^graphroot = ' /etc/containers/storage.conf; then
      sed -i "s|^graphroot = .*|graphroot = \"${DATA_MOUNT}/containers/storage\"|" /etc/containers/storage.conf
    elif grep -q '^#graphroot = ' /etc/containers/storage.conf; then
      sed -i "s|^#graphroot = .*|graphroot = \"${DATA_MOUNT}/containers/storage\"|" /etc/containers/storage.conf
    fi
  fi
  if command -v podman >/dev/null 2>&1 && [[ -n "$(podman ps -q 2>/dev/null)" ]]; then
    log "Stopping running containers before storage migration..."
    podman stop -a >/dev/null 2>&1 || true
  fi
  # Migrate existing podman storage if target is empty.
  if [[ -d /var/lib/containers/storage ]] && [[ "$(ls -A /var/lib/containers/storage 2>/dev/null)" ]] && [[ ! "$(ls -A "${DATA_MOUNT}/containers/storage" 2>/dev/null)" ]]; then
    log "Migrating existing podman storage to ${DATA_MOUNT}/containers/storage..."
    if command -v rsync >/dev/null 2>&1; then
      rsync -aHAX --numeric-ids /var/lib/containers/storage/ "${DATA_MOUNT}/containers/storage"/
    else
      cp -a /var/lib/containers/storage/. "${DATA_MOUNT}/containers/storage"/
    fi
    # Remove db state that embeds the old graphroot path; podman will rebuild it.
    rm -f "${DATA_MOUNT}/containers/storage/db.sql" "${DATA_MOUNT}/containers/storage/libpod/bolt_state.db"
    log "Podman storage migration complete (old data left at /var/lib/containers/storage)."
  fi
  if command -v podman >/dev/null 2>&1; then podman system migrate >/dev/null 2>&1 || true; fi
  # Migrate existing stack dir to data mount (keep compat symlink).
  for old_stack in /opt/elastic-stack /opt/elastic; do
    if [[ -d "$old_stack" && ! -L "$old_stack" && "$old_stack" != "${DATA_MOUNT}/elastic-stack" ]]; then
      if [[ -z "$(ls -A "${DATA_MOUNT}/elastic-stack" 2>/dev/null)" ]]; then
        log "Migrating $old_stack -> ${DATA_MOUNT}/elastic-stack ..."
        if command -v rsync >/dev/null 2>&1; then rsync -aHAX "$old_stack"/ "${DATA_MOUNT}/elastic-stack"/; else cp -a "$old_stack"/. "${DATA_MOUNT}/elastic-stack"/; fi
      fi
      mv "$old_stack" "${old_stack}.pre-migrate"
      ln -s "${DATA_MOUNT}/elastic-stack" "$old_stack"
      log "Symlinked $old_stack -> ${DATA_MOUNT}/elastic-stack (old at ${old_stack}.pre-migrate)"
    fi
  done
  if command -v semanage >/dev/null; then
    semanage fcontext -a -e /var/lib/containers "${DATA_MOUNT}/containers" 2>/dev/null || semanage fcontext -m -e /var/lib/containers "${DATA_MOUNT}/containers" 2>/dev/null || true
    semanage fcontext -a -t container_file_t "${DATA_MOUNT}/elastic-stack(/.*)?" 2>/dev/null || semanage fcontext -m -t container_file_t "${DATA_MOUNT}/elastic-stack(/.*)?" 2>/dev/null || true
    restorecon -R "${DATA_MOUNT}/containers" "${DATA_MOUNT}/elastic-stack" >/dev/null 2>&1 || true
  fi
fi
# Ensure data-mount fapolicyd rule exists when mount is active.
if mountpoint -q "$DATA_MOUNT" 2>/dev/null && [ -d /etc/fapolicyd/rules.d ]; then
  fap=/etc/fapolicyd/rules.d/15-podman-containers.rules
  if [[ -f "$fap" ]] && ! grep -q "$DATA_MOUNT/containers" "$fap"; then
    printf 'allow perm=any all : dir=%s/containers/\n' "$DATA_MOUNT" >> "$fap"
    fagenrules --load || true
    systemctl restart fapolicyd || true
  fi
fi


if compgen -G "$RPM_DIR/*.rpm" > /dev/null; then
  log "Installing RPMs from $RPM_DIR..."
  dnf install -y --disablerepo='*' "$RPM_DIR"/*.rpm
fi

command -v podman >/dev/null || die "podman not installed"
command -v podman-compose >/dev/null || die "podman-compose not installed"
command -v curl >/dev/null || die "curl not installed"

if [ -d /etc/fapolicyd/rules.d ]; then
  log "Configuring fapolicyd rules..."
  cat > /etc/fapolicyd/rules.d/15-podman-containers.rules <<'RULES'
allow perm=open exe=/ : path=/etc/ld.so.cache
allow perm=open exe=/ : ftype=application/x-sharedlib trust=1
allow perm=execute exe=/ : ftype=application/x-sharedlib trust=1
allow perm=any exe=/usr/bin/crun : all
allow perm=any exe=/usr/bin/conmon : all
allow perm=any exe=/usr/bin/podman : all
allow perm=any exe=/usr/libexec/podman/netavark : all
allow perm=any exe=/usr/libexec/podman/aardvark-dns : all
allow perm=any exe=/usr/libexec/podman/catatonit : all
allow perm=any all : dir=/var/lib/containers/
allow perm=any all : dir=/run/containers/
allow perm=any all : dir=/run/crun/
allow perm=any all : dir=/run/libpod/
allow perm=any all : dir=/var/tmp/containers/
allow perm=any all : dir=/var/lib/cni/
allow perm=any all : dir=/run/netns/
RULES
  # If using a secondary data disk, allow its container storage path too.
  if mountpoint -q "$DATA_MOUNT" 2>/dev/null || [[ "$SETUP_DISK" == "true" ]]; then
    printf 'allow perm=any all : dir=%s/containers/\n' "$DATA_MOUNT" >> /etc/fapolicyd/rules.d/15-podman-containers.rules
  fi
  chown root:fapolicyd /etc/fapolicyd/rules.d/15-podman-containers.rules
  chmod 644 /etc/fapolicyd/rules.d/15-podman-containers.rules
  fagenrules --load
  systemctl restart fapolicyd
  systemctl is-active --quiet fapolicyd || die "fapolicyd is not active"
fi

echo "vm.max_map_count=262144" > /etc/sysctl.d/99-elastic-stack.conf
sysctl --system >/dev/null

if systemctl is-active --quiet firewalld; then
  firewall-cmd --add-port=5601/tcp --add-port=9200/tcp --add-port=8220/tcp --permanent >/dev/null
  if [[ "$AIRGAP" == "true" ]]; then
    firewall-cmd --add-port=${ARTIFACTS_PORT:-9080}/tcp --permanent >/dev/null
  fi
  if [[ "$WITH_NPM" == "true" ]]; then
    firewall-cmd --add-port=80/tcp --add-port=443/tcp --add-port=81/tcp --permanent >/dev/null
  fi
  firewall-cmd --reload >/dev/null
fi

log "Creating directories and hardened kibana.yml..."
mkdir -p "$STACK_DIR"/{certs,config,esdata,kibanadata,fleetdata,images}
chown -R 1000:0 "$STACK_DIR"/{certs,config,esdata,kibanadata}
chown -R root:root "$STACK_DIR/fleetdata"
chmod 2770 "$STACK_DIR"/{certs,config,esdata,kibanadata,fleetdata}

cat > "$STACK_DIR/config/kibana.yml" <<KIBANAYML
xpack.security.loginAssistanceMessage: |
  You are accessing a U.S. Government (USG) Information System (IS) that is provided for USG-authorized use only. By using this IS (which includes any device attached to this IS), you consent to the following conditions: The USG routinely intercepts and monitors communications on this IS for purposes including, but not limited to, penetration testing, COMSEC monitoring, network operations and defense, personnel misconduct (PM), law enforcement (LE), and counterintelligence (CI) investigations.
xpack.security.session.idleTimeout: "15m"
xpack.security.session.lifespan: "8h"
server.ssl.supportedProtocols: ["TLSv1.3", "TLSv1.2"]
server.securityResponseHeaders.strictTransportSecurity: "max-age=31536000; includeSubDomains"
# Airgap Fleet configuration (must be in kibana.yml — not supported via env vars).
xpack.fleet.isAirGapped: ${AIRGAP:-false}
KIBANAYML

# Only set registryUrl when an EPR URL is configured (Kibana rejects an empty string).
if [[ -n "${EPR_URL:-}" ]]; then
  cat >> "$STACK_DIR/config/kibana.yml" <<KIBANAYML

xpack.fleet.registryUrl: "${EPR_URL}"
KIBANAYML
fi
chown 1000:0 "$STACK_DIR/config/kibana.yml"
chmod 640 "$STACK_DIR/config/kibana.yml"

if command -v semanage >/dev/null; then
  # Drop old blanket rule that labeled scripts container_file_t (breaks systemd execution).
  semanage fcontext -d "$STACK_DIR(/.*)?" 2>/dev/null || true
  semanage fcontext -a -t var_t "$STACK_DIR" 2>/dev/null || semanage fcontext -m -t var_t "$STACK_DIR" 2>/dev/null || true
  for sub in certs config esdata kibanadata fleetdata artifacts; do
    semanage fcontext -a -t container_file_t "$STACK_DIR/$sub(/.*)?" 2>/dev/null || \
      semanage fcontext -m -t container_file_t "$STACK_DIR/$sub(/.*)?" 2>/dev/null || true
  done
  if mountpoint -q "$DATA_MOUNT" 2>/dev/null; then
    semanage fcontext -a -t mnt_t "$DATA_MOUNT" 2>/dev/null || semanage fcontext -m -t mnt_t "$DATA_MOUNT" 2>/dev/null || true
    restorecon -F "$DATA_MOUNT" >/dev/null 2>&1 || true
  fi
  restorecon -F "$STACK_DIR" >/dev/null 2>&1 || true
  restorecon -R "$STACK_DIR"/{certs,config,esdata,kibanadata,fleetdata,artifacts} >/dev/null 2>&1 || true
fi

# ---------- externally supplied TLS certificates (optional) ----------
check_cert_pair() {
  local name="$1" crt="$2" key="$3"
  [[ -f "$crt" ]] || die "$name certificate not found: $crt"
  [[ -f "$key" ]] || die "$name key not found: $key"
  local ck kh
  ck=$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | openssl dgst -sha256) || die "$name certificate is not readable PEM"
  kh=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl dgst -sha256) || die "$name key is not an unencrypted PEM key"
  [[ "$ck" == "$kh" ]] || die "$name certificate and key do not match"
  if ! openssl x509 -in "$crt" -noout -checkhost "$HOST_NAME" >/dev/null 2>&1; then
    log "WARN: $name certificate SAN does not include hostname '$HOST_NAME' (TLS verification will fail)"
  fi
  if ! openssl x509 -in "$crt" -noout -checkip "$HOST_IP" >/dev/null 2>&1; then
    log "WARN: $name certificate SAN does not include IP '$HOST_IP'"
  fi
}

prepare_external_certs() {
  local ca="${EXTERNAL_CA:-${CERTS_DIR:+$CERTS_DIR/ca/ca.crt}}"
  local esc="${EXTERNAL_ES_CERT:-${CERTS_DIR:+$CERTS_DIR/elastic/elastic.crt}}"
  local esk="${EXTERNAL_ES_KEY:-${CERTS_DIR:+$CERTS_DIR/elastic/elastic.key}}"
  local kc="${EXTERNAL_KIBANA_CERT:-${CERTS_DIR:+$CERTS_DIR/kibana/kibana.crt}}"
  local kk="${EXTERNAL_KIBANA_KEY:-${CERTS_DIR:+$CERTS_DIR/kibana/kibana.key}}"
  local fc="${EXTERNAL_FLEET_CERT:-${CERTS_DIR:+$CERTS_DIR/fleet-server/fleet-server.crt}}"
  local fk="${EXTERNAL_FLEET_KEY:-${CERTS_DIR:+$CERTS_DIR/fleet-server/fleet-server.key}}"

  if [[ -z "$ca$esc$kc$fc" ]]; then
    return 0
  fi
  log "Installing externally supplied TLS certificates..."
  [[ -n "$ca" && -n "$esc" && -n "$esk" && -n "$kc" && -n "$kk" && -n "$fc" && -n "$fk" ]] \
    || die "External certs require ca, elastic cert/key, kibana cert/key, and fleet-server cert/key."

  command -v openssl >/dev/null 2>&1 || die "openssl is required to validate external certificates"

  mkdir -p "$STACK_DIR"/certs/{ca,elastic,kibana,fleet-server}
  cp -f "$ca"  "$STACK_DIR/certs/ca/ca.crt"
  cp -f "$esc" "$STACK_DIR/certs/elastic/elastic.crt"
  cp -f "$esk" "$STACK_DIR/certs/elastic/elastic.key"
  cp -f "$kc"  "$STACK_DIR/certs/kibana/kibana.crt"
  cp -f "$kk"  "$STACK_DIR/certs/kibana/kibana.key"
  cp -f "$fc"  "$STACK_DIR/certs/fleet-server/fleet-server.crt"
  cp -f "$fk"  "$STACK_DIR/certs/fleet-server/fleet-server.key"

  check_cert_pair elastic         "$STACK_DIR/certs/elastic/elastic.crt"                 "$STACK_DIR/certs/elastic/elastic.key"
  check_cert_pair kibana       "$STACK_DIR/certs/kibana/kibana.crt"             "$STACK_DIR/certs/kibana/kibana.key"
  check_cert_pair fleet-server "$STACK_DIR/certs/fleet-server/fleet-server.crt" "$STACK_DIR/certs/fleet-server/fleet-server.key"
  echo "External certificates accepted."
}

# Run now that $STACK_DIR/certs exists (the compose setup container skips generation
# when files are already present).
prepare_external_certs

# ---------- images (airgap load or online pull) ----------
# Use a temp dir with enough space for podman load (default /var/tmp is often too small).
mkdir -p "$TMPDIR_BASE"
export TMPDIR="$TMPDIR_BASE"

load_or_pull() {
  # load_or_pull <canonical_image> <tar_path> <alias1> [alias2 ...] [cdn_pull1] [cdn_pull2 ...]
  #   Phase 1: If canonical image already present, done.
  #   Phase 2: If any alias image already present, retag -> canonical, done.
  #   Phase 3: If tar.gz exists, load it, then retag if needed.
  #   Phase 4: Pull from each CDN/pull source in order (retag on first success).
  #   Phase 5: Die if nothing worked.
  local image="$1" tar="$2"; shift 2
  local aliases=() pull_sources=()
  for item in "$@"; do
    pull_sources+=("$item")  # all remaining args are pull sources (aliases + cdn).
  done
  if podman image exists "$image"; then log "Image present: $image"; return 0; fi
  for src in "${pull_sources[@]}"; do
    if podman image exists "$src"; then
      log "Retagting existing image $src -> $image"
      podman tag "$src" "$image"
      return 0
    fi
  done
  if [[ -f "$tar" ]]; then
    log "Loading $image from $tar (TMPDIR=$TMPDIR) ..."
    gunzip -c "$tar" | podman load
    # Retag from any alias the tar might contain under a different name.
    for src in "${pull_sources[@]}"; do
      if [[ -n "$src" ]] && podman image exists "$src"; then
        log "Retagting loaded image $src -> $image"
        podman tag "$src" "$image"
        break
      fi
    done
    podman image exists "$image" || die "Loaded $tar but image $image not found (check tar contents/tags)"
    return 0
  fi
  # No tar and no image present: try pulling each CDN source in order.
  for src in "${pull_sources[@]}"; do
    [[ -z "$src" ]] && continue
    log "Pulling $image from upstream: $src ..."
    if podman pull "$src" 2>/dev/null; then
      log "Retagting pull $src -> $image"
      podman tag "$src" "$image"
      return 0
    fi
  done
  die "All image sources exhausted for $image. Provide the tar.gz in $IMAGE_DIR or ensure network can reach the registries."
}

load_or_pull "$ES_IMAGE" "$IMAGE_DIR/elasticsearch-${STACK_VERSION}.tar.gz" "$ES_IMAGE_LEGACY" "$ES_CDN_IMAGE" "$ES_DOCKERHUB"
load_or_pull "$KIBANA_IMAGE" "$IMAGE_DIR/kibana-${STACK_VERSION}.tar.gz" "$KIBANA_IMAGE_LEGACY" "$KIBANA_CDN_IMAGE" "$KIBANA_DOCKERHUB"
# Agent: accept either current or legacy names/tarball names.
if [[ -f "$IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz" ]]; then
  load_or_pull "$AGENT_IMAGE" "$IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz" "$AGENT_IMAGE_LEGACY" "$AGENT_IMAGE_LEGACY2" "$AGENT_CDN_IMAGE" "$AGENT_DOCKERHUB"
elif [[ -f "$IMAGE_DIR/beats-elastic-agent-${STACK_VERSION}.tar.gz" ]]; then
  load_or_pull "$AGENT_IMAGE" "$IMAGE_DIR/beats-elastic-agent-${STACK_VERSION}.tar.gz" "$AGENT_IMAGE_LEGACY" "$AGENT_IMAGE_LEGACY2" "$AGENT_CDN_IMAGE" "$AGENT_DOCKERHUB"
else
  # No tar: try pulling from upstream mirrors in order.
  load_or_pull "$AGENT_IMAGE" "NO_TAR" "$AGENT_IMAGE_LEGACY" "$AGENT_IMAGE_LEGACY2" "$AGENT_CDN_IMAGE" "$AGENT_DOCKERHUB"
fi

if [[ "$AIRGAP" == "true" ]]; then
  # EPR: upstream Elastic distribution image. FIPS preferred; fall back to non-FIPS if FIPS unavailable.
  # Prefer a local tarball for true airgap; fall through to upstream pull.
  load_or_pull "$EPR_IMAGE" "$IMAGE_DIR/package-registry-${STACK_VERSION}-fips.tar.gz" "$EPR_IMAGE"
  if [[ "$EPR_IMAGE" != "$EPR_IMAGE_FIPS" ]]; then
    load_or_pull "$EPR_IMAGE_FIPS" "$IMAGE_DIR/package-registry-${STACK_VERSION}-fips.tar.gz" "$EPR_IMAGE_FIPS"
  fi

  # Artifacts web server: local tar preferred; pull from CDN if none found.
  if [[ -f "$IMAGE_DIR/nginx-$(basename "${NGINX_IMAGE##*:}").tar.gz" ]]; then
    load_or_pull "$NGINX_IMAGE" "$IMAGE_DIR/nginx-$(basename "${NGINX_IMAGE##*:}").tar.gz" "$NGINX_CDN_IMAGE"
  elif [[ -f "$IMAGE_DIR/nginx.tar.gz" ]]; then
    load_or_pull "$NGINX_IMAGE" "$IMAGE_DIR/nginx.tar.gz" "$NGINX_CDN_IMAGE"
  else
    load_or_pull "$NGINX_IMAGE" "NO_TAR" "$NGINX_CDN_IMAGE" "$NGINX_DOCKERHUB"
  fi
fi

if [[ "$WITH_NPM" == "true" ]]; then
  log "NOTE: pulling/loading Nginx Proxy Manager (NOT Iron Bank / NOT FIPS)."
  load_or_pull "$NPM_IMAGE" "$IMAGE_DIR/nginx-proxy-manager.tar.gz" "$NPM_IMAGE"
fi

# ---------- .env (passwords default to DEFAULT_PASSWORD; preserve ENCRYPTION_KEY only) ----------
if [[ -f "$STACK_DIR/.env" ]]; then
  log "Preserving ENCRYPTION_KEY from $STACK_DIR/.env (passwords use configured/default password)"
  env_get() { sed -n "s/^$1=//p" "$STACK_DIR/.env" | tail -n 1; }
  [[ -n "${ENCRYPTION_KEY:-}" ]] || ENCRYPTION_KEY="$(env_get ENCRYPTION_KEY)"
else
  log "Generating new $STACK_DIR/.env"
fi
# Default all passwords to DEFAULT_PASSWORD / --password value unless explicitly set in environment.
ELASTIC_PASSWORD="${ELASTIC_PASSWORD:-${USER_PASSWORD}}"
KIBANA_SYSTEM_PASSWORD="${KIBANA_SYSTEM_PASSWORD:-${USER_PASSWORD}}"
[[ -n "$ELASTIC_PASSWORD" ]] || ELASTIC_PASSWORD="$USER_PASSWORD"
[[ -n "$KIBANA_SYSTEM_PASSWORD" ]] || KIBANA_SYSTEM_PASSWORD="$USER_PASSWORD"
[[ -n "${ENCRYPTION_KEY:-}" ]] || ENCRYPTION_KEY=$(openssl rand -base64 48 | tr -dc A-Za-z0-9 | head -c 32)

# Size Elasticsearch heap/container memory to host RAM so ES never starves Kibana/EPR/Fleet (e.g. on 16 GB hosts).
TOTAL_RAM_MB=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 16000)
if [[ -z "${ES_HEAP:-}" ]]; then
  if   (( TOTAL_RAM_MB >= 48000 )); then ES_HEAP="12g"; ES_MEM_LIMIT="20g"
  elif (( TOTAL_RAM_MB >= 28000 )); then ES_HEAP="8g";  ES_MEM_LIMIT="12g"
  elif (( TOTAL_RAM_MB >= 12000 )); then ES_HEAP="4g";  ES_MEM_LIMIT="6g"
  else                                ES_HEAP="2g";  ES_MEM_LIMIT="4g"; fi
fi
ES_MEM_LIMIT="${ES_MEM_LIMIT:-6g}"
log "Elasticsearch heap=${ES_HEAP} mem_limit=${ES_MEM_LIMIT} (host RAM ${TOTAL_RAM_MB} MB)"
# Airgap defaults
EPR_URL=""
EPR_PORT="${EPR_PORT:-8081}"
if [[ "$AIRGAP" == "true" ]]; then
  EPR_URL="http://package-registry:8080"
fi

cat > "$STACK_DIR/.env" <<EOF
STACK_VERSION=${STACK_VERSION}
HOST_IP=${HOST_IP}
HOST_NAME=${HOST_NAME}
ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
KIBANA_SYSTEM_PASSWORD=${KIBANA_SYSTEM_PASSWORD}
ENCRYPTION_KEY=${ENCRYPTION_KEY}
ES_HEAP=${ES_HEAP}
ES_MEM_LIMIT=${ES_MEM_LIMIT}
ES_IMAGE=${ES_IMAGE}
KIBANA_IMAGE=${KIBANA_IMAGE}
AGENT_IMAGE=${AGENT_IMAGE}
ES_FIPS=${ES_FIPS}
AIRGAP=${AIRGAP}
EPR_IMAGE=${EPR_IMAGE}
EPR_URL=${EPR_URL}
EPR_PORT=${EPR_PORT}
NGINX_IMAGE=${NGINX_IMAGE}
ARTIFACTS_PORT=${ARTIFACTS_PORT}
NPM_IMAGE=${NPM_IMAGE}
EOF
chmod 600 "$STACK_DIR/.env"

# ---------- license (optional, staged for start-stack.sh) ----------
LICENSE_STAGED=false
tmplic=$(mktemp /tmp/elastic-license.XXXXXX.json)
if resolve_license_file "$tmplic" 2>/dev/null; then
  install -o root -g root -m 600 "$tmplic" "$STACK_DIR/license.json"
  LICENSE_STAGED=true
  log "License staged to $STACK_DIR/license.json (will be applied after Elasticsearch starts)."
else
  rm -f "$tmplic"
  # keep existing staged license if present
  if [[ -f "$STACK_DIR/license.json" ]]; then LICENSE_STAGED=true; fi
fi
rm -f "$tmplic"

# ---------- airgap artifact server config (nginx, Iron Bank) ----------
# Serves:
#   /downloads/                -> mirrored Elastic agent/endpoint binaries (artifacts.elastic.co layout)
#   /endpoint-artifacts/       -> mirrored Elastic Defend endpoint artifacts (artifacts.security.elastic.co layout)
# ETag is required for Elastic Defend artifact updates.
mkdir -p "$STACK_DIR"/{artifacts/downloads,artifacts/endpoint-artifacts,artifacts/nginx}

# If the installer's artifacts dir is populated and the stack dir is empty,
# auto-copy them over so Fleet/Defend artifacts are available immediately.
if [[ -d /opt/elastic-installer/artifacts && -z "$(ls -A "$STACK_DIR/artifacts/downloads/" 2>/dev/null)" ]]; then
  log "Copying airgap artifacts from /opt/elastic-installer/artifacts/ to $STACK_DIR/artifacts/ ..."
  cp -rvn /opt/elastic-installer/artifacts/downloads/* "$STACK_DIR/artifacts/downloads/" 2>/dev/null || true
  cp -rvn /opt/elastic-installer/artifacts/endpoint-artifacts/* "$STACK_DIR/artifacts/endpoint-artifacts/" 2>/dev/null || true
  chmod -R 755 "$STACK_DIR/artifacts/downloads" "$STACK_DIR/artifacts/endpoint-artifacts" 2>/dev/null || true
fi
cat > "$STACK_DIR/artifacts/nginx/artifacts.conf" <<'NGINX'
map $sent_http_etag $elastic_etag {
  "~(.*)-(.*)" "$1$2";
}
server {
  listen 8080;
  server_name localhost _;
  root /usr/share/nginx/html;

  location /downloads/ {
    alias /usr/share/nginx/html/downloads/;
    autoindex on;
    add_header ETag "$elastic_etag";
  }

  location /endpoint-artifacts/ {
    alias /usr/share/nginx/html/endpoint-artifacts/;
    autoindex on;
    add_header ETag "$elastic_etag";
  }

  location = /health {
    return 200 'ok';
    add_header Content-Type text/plain;
  }
}
NGINX
cat > "$STACK_DIR/artifacts/nginx/nginx.conf" <<'NGINXMAIN'
# Full main config for Iron Bank nginx (unprivileged user nginx; pid/logs on writable paths).
# Iron Bank's stock nginx.conf appends its own server { listen 8080; root html; } block AFTER
# conf.d/*.conf, which shadows /health and app paths. This main config includes conf.d only.
worker_processes auto;
error_log /var/log/nginx/error.log notice;
pid /var/cache/nginx/nginx.pid;

events {
  worker_connections 1024;
}

http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;

  log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                  '$status $body_bytes_sent "$http_referer" '
                  '"$http_user_agent" "$http_x_forwarded_for"';

  access_log /var/log/nginx/access.log main;
  sendfile on;
  keepalive_timeout 65;

  include /etc/nginx/conf.d/*.conf;
}
NGINXMAIN
chmod 644 "$STACK_DIR/artifacts/nginx/artifacts.conf" "$STACK_DIR/artifacts/nginx/nginx.conf"

# ---------- compose ----------
cat > "$STACK_DIR/compose.yaml" <<'YAML'
services:
  setup:
    image: ${ES_IMAGE}
    container_name: es-setup
    user: "0"
    volumes:
      - /opt/elastic-stack/certs:/usr/share/elasticsearch/config/certs:z
    environment:
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
      - KIBANA_SYSTEM_PASSWORD=${KIBANA_SYSTEM_PASSWORD}
      - HOST_IP=${HOST_IP}
      - HOST_NAME=${HOST_NAME}
    command: >
      bash -c '
        if [ ! -f config/certs/ca/ca.crt ]; then
          echo "Generating CA...";
          bin/elasticsearch-certutil ca --silent --pem -out config/certs/ca.zip;
          unzip -q config/certs/ca.zip -d config/certs;
        fi;
        if [ ! -f config/certs/elastic/elastic.crt ]; then
          echo "Generating node certificates...";
          cat > config/certs/instances.yml <<INNEREOF
      instances:
        - name: elastic
          dns: [elastic, localhost, ${HOST_NAME}]
          ip: [127.0.0.1, ${HOST_IP}]
        - name: kibana
          dns: [kibana, localhost, ${HOST_NAME}]
          ip: [127.0.0.1, ${HOST_IP}]
        - name: fleet-server
          dns: [fleet-server, localhost, ${HOST_NAME}]
          ip: [127.0.0.1, ${HOST_IP}]
      INNEREOF
          bin/elasticsearch-certutil cert --silent --pem -out config/certs/certs.zip --in config/certs/instances.yml --ca-cert config/certs/ca/ca.crt --ca-key config/certs/ca/ca.key;
          unzip -q config/certs/certs.zip -d config/certs;
        fi;
        echo "TLS setup complete.";
      '
    networks: [elastic]

  elastic:
    image: ${ES_IMAGE}
    container_name: elastic
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    mem_limit: ${ES_MEM_LIMIT:-6g}
    cpus: "6.0"
    logging:
      driver: journald
      options:
        tag: "elastic-elastic"
    volumes:
      - /opt/elastic-stack/certs:/usr/share/elasticsearch/config/certs:z
      - /opt/elastic-stack/esdata:/usr/share/elasticsearch/data:Z
    ports: ["9200:9200"]
    environment:
      - node.name=elastic
      - cluster.name=elastic-stack
      - discovery.type=single-node
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
      - bootstrap.memory_lock=true
      - ES_JAVA_OPTS=-Xms${ES_HEAP:-4g} -Xmx${ES_HEAP:-4g}
      - xpack.security.enabled=true
      - xpack.security.fips_mode.enabled=${ES_FIPS:-true}
      - xpack.security.autoconfiguration.enabled=false
      - xpack.security.audit.enabled=true
      - xpack.security.audit.logfile.events.include=access_denied,access_granted,anonymous_access_denied,authentication_failed,connection_denied,tampered_request,run_as_denied,run_as_granted
      - xpack.security.http.ssl.enabled=true
      - xpack.security.http.ssl.key=certs/elastic/elastic.key
      - xpack.security.http.ssl.certificate=certs/elastic/elastic.crt
      - xpack.security.http.ssl.certificate_authorities=certs/ca/ca.crt
      - xpack.security.http.ssl.supported_protocols=TLSv1.3,TLSv1.2
      - xpack.security.http.ssl.cipher_suites=TLS_AES_256_GCM_SHA384,TLS_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
      - xpack.security.transport.ssl.enabled=true
      - xpack.security.transport.ssl.verification_mode=certificate
      - xpack.security.transport.ssl.key=certs/elastic/elastic.key
      - xpack.security.transport.ssl.certificate=certs/elastic/elastic.crt
      - xpack.security.transport.ssl.certificate_authorities=certs/ca/ca.crt
      - xpack.security.transport.ssl.supported_protocols=TLSv1.3,TLSv1.2
    ulimits:
      memlock: {soft: -1, hard: -1}
    healthcheck:
      test: ["CMD-SHELL", "curl -sf --max-time 5 --cacert config/certs/ca/ca.crt -u elastic:${ELASTIC_PASSWORD} https://localhost:9200/_cluster/health >/dev/null || exit 1"]
      interval: 10s
      timeout: 10s
      retries: 60
    networks: [elastic]

  kibana:
    image: ${KIBANA_IMAGE}
    container_name: kibana
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    mem_limit: 4g
    cpus: "4.0"
    logging:
      driver: journald
      options:
        tag: "elastic-kibana"
    volumes:
      - /opt/elastic-stack/certs:/usr/share/kibana/config/certs:z
      - /opt/elastic-stack/config/kibana.yml:/usr/share/kibana/config/kibana.yml:ro,Z
      - /opt/elastic-stack/kibanadata:/usr/share/kibana/data:Z
    ports: ["5601:5601"]
    extra_hosts:
      - "${HOST_NAME}:${HOST_IP}"
    environment:
      - SERVER_NAME=${HOST_NAME}
      - SERVER_HOST=0.0.0.0
      - ELASTICSEARCH_HOSTS=https://elastic:9200
      - NODE_OPTIONS=--max-old-space-size=2048
      - ELASTICSEARCH_USERNAME=kibana_system
      - ELASTICSEARCH_PASSWORD=${KIBANA_SYSTEM_PASSWORD}
      - ELASTICSEARCH_SSL_CERTIFICATEAUTHORITIES=config/certs/ca/ca.crt
      - SERVER_SSL_ENABLED=true
      - SERVER_SSL_CERTIFICATE=config/certs/kibana/kibana.crt
      - SERVER_SSL_KEY=config/certs/kibana/kibana.key
      - XPACK_SECURITY_ENCRYPTIONKEY=${ENCRYPTION_KEY}
      - XPACK_ENCRYPTEDSAVEDOBJECTS_ENCRYPTIONKEY=${ENCRYPTION_KEY}
      - XPACK_REPORTING_ENCRYPTIONKEY=${ENCRYPTION_KEY}
      - XPACK_FLEET_AGENTS_FLEET_SERVER_HOSTS=["https://${HOST_NAME}:8220"]
      - XPACK_FLEET_AGENTS_ELASTICSEARCH_HOSTS=["https://${HOST_NAME}:9200"]
    healthcheck:
      test: ["CMD-SHELL", "curl -s -k https://localhost:5601/api/status | grep -q '\"level\":\"available\"'"]
      interval: 10s
      timeout: 10s
      retries: 60
    networks: [elastic]

  fleet-server:
    image: ${AGENT_IMAGE}
    container_name: fleet-server
    restart: unless-stopped
    user: "0"
    security_opt:
      - no-new-privileges:true
    mem_limit: 2g
    cpus: "2.0"
    logging:
      driver: journald
      options:
        tag: "elastic-fleet"
    volumes:
      - /opt/elastic-stack/certs:/usr/share/elastic-agent/certs:z
      - /opt/elastic-stack/fleetdata:/usr/share/elastic-agent/state:Z
    ports: ["8220:8220"]
    extra_hosts:
      - "${HOST_NAME}:${HOST_IP}"
    environment:
      - FLEET_SERVER_ENABLE=true
      - FLEET_SERVER_ELASTICSEARCH_HOST=https://elastic:9200
      - FLEET_SERVER_ELASTICSEARCH_CA=/usr/share/elastic-agent/certs/ca/ca.crt
      - FLEET_SERVER_SERVICE_TOKEN=${FLEET_SERVER_SERVICE_TOKEN:-}
      - FLEET_SERVER_POLICY_ID=fleet-server-policy
      - FLEET_SERVER_CERT=/usr/share/elastic-agent/certs/fleet-server/fleet-server.crt
      - FLEET_SERVER_CERT_KEY=/usr/share/elastic-agent/certs/fleet-server/fleet-server.key
      - FLEET_SERVER_HOST=0.0.0.0
      - FLEET_SERVER_PORT=8220
      - FLEET_URL=https://${HOST_NAME}:8220
      - FLEET_INSECURE=false
      - KIBANA_FLEET_USERNAME=elastic
      - KIBANA_FLEET_PASSWORD=${ELASTIC_PASSWORD}
      - KIBANA_FLEET_CA=/usr/share/elastic-agent/certs/ca/ca.crt
      - KIBANA_HOST=https://kibana:5601
      - FLEET_CA=/usr/share/elastic-agent/certs/ca/ca.crt
      - ELASTICSEARCH_HOST=https://elastic:9200
      - ELASTICSEARCH_CA=/usr/share/elastic-agent/certs/ca/ca.crt
    networks: [elastic]
YAML

# Append airgap services when requested (EPR + artifact web server).
if [[ "${AIRGAP}" == "true" ]]; then
  cat >> "$STACK_DIR/compose.yaml" <<'YAML'

  # Local Elastic Package Registry (airgap). FIPS variant preferred; version must match the stack.
  # Upstream image: docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips
  package-registry:
    image: ${EPR_IMAGE}
    container_name: elastic-package-registry
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    mem_limit: 4g
    cpus: "4.0"
    logging:
      driver: journald
      options:
        tag: "elastic-epr"
    environment:
      # Soft Go memory target below the 4g cgroup cap so GC does not thrash at the limit.
      - GOMEMLIMIT=3GiB
    ports: ["127.0.0.1:${EPR_PORT:-8081}:8080"]
    healthcheck:
      test: ["CMD-SHELL", "curl -sf --max-time 5 http://127.0.0.1:8080/health >/dev/null || exit 1"]
      start_period: 120s
      interval: 15s
      timeout: 10s
      retries: 40
    networks: [elastic]

  # Static artifact server (Iron Bank nginx) for agent binaries and Elastic Defend artifacts.
  # Populate ./artifacts/downloads and ./artifacts/endpoint-artifacts using airgap/mirror-artifacts.sh.
  artifacts-web:
    image: ${NGINX_IMAGE}
    container_name: elastic-artifacts
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    mem_limit: 512m
    cpus: "1.0"
    logging:
      driver: journald
      options:
        tag: "elastic-artifacts"
    volumes:
      - /opt/elastic-stack/artifacts/downloads:/usr/share/nginx/html/downloads:ro,z
      - /opt/elastic-stack/artifacts/endpoint-artifacts:/usr/share/nginx/html/endpoint-artifacts:ro,z
      - /opt/elastic-stack/artifacts/nginx/nginx.conf:/etc/nginx/nginx.conf:ro,z
      - /opt/elastic-stack/artifacts/nginx/artifacts.conf:/etc/nginx/conf.d/default.conf:ro,z
    ports: ["${ARTIFACTS_PORT:-9080}:8080"]
    healthcheck:
      test: ["CMD-SHELL", "curl -sf --max-time 5 http://127.0.0.1:8080/health >/dev/null || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 30
    networks: [elastic]
YAML
fi

# Optional Nginx Proxy Manager (NOT Iron Bank / NOT FIPS). Off by default.
# Useful for managing TLS for non-Elastic sites on the same host.
if [[ "${WITH_NPM}" == "true" ]]; then
  log "NOTE: nginx-proxy-manager is NOT an Iron Bank image and is NOT FIPS-validated. Use only where policy allows."
  mkdir -p "$STACK_DIR"/npm/{data,letsencrypt}
  cat >> "$STACK_DIR/compose.yaml" <<'YAML'

  # Optional: Nginx Proxy Manager for non-Elastic sites (NOT Iron Bank / NOT FIPS).
  npm:
    image: ${NPM_IMAGE}
    container_name: nginx-proxy-manager
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
      - "81:81"
    volumes:
      - /opt/elastic-stack/npm/data:/data:Z
      - /opt/elastic-stack/npm/letsencrypt:/etc/letsencrypt:Z
    logging:
      driver: journald
      options:
        tag: "npm"
    networks: [elastic]
YAML
fi

cat >> "$STACK_DIR/compose.yaml" <<'YAML'

networks:
  elastic:
    driver: bridge
YAML

# Ensure compose paths match the actual STACK_DIR (supports /mnt/elastic layouts).
sed -i "s|/opt/elastic-stack|${STACK_DIR}|g" "$STACK_DIR/compose.yaml"



# ---------- start script ----------
cat > "$STACK_DIR/start-stack.sh" <<'SCRIPT'
#!/bin/bash
set -euo pipefail
STACK_DIR=/opt/elastic-stack
cd "$STACK_DIR"
set -a; source .env; if [ -f .fleet-token ]; then source .fleet-token; fi; set +a
COMPOSE="podman-compose -f compose.yaml"
CURL_CA=(curl -sS --max-time 10 --cacert /opt/elastic-stack/certs/ca/ca.crt)

# Ensure each service cert is a fullchain (leaf + CA), whether self-signed or
# externally supplied. Runs on the host (openssl/awk available); podman-compose
# mangles $(...) inside compose commands, so this cannot live in the container.
normalize_certs() {
  local base="$STACK_DIR/certs"
  [ -f "$base/ca/ca.crt" ] || { echo "ERROR: missing $base/ca/ca.crt" >&2; return 1; }
  for svc in elastic kibana fleet-server; do
    local crt="$base/$svc/$svc.crt"
    [ -f "$crt" ] || { echo "ERROR: missing $crt" >&2; return 1; }
    local n
    n=$(grep -c -- '-----BEGIN CERTIFICATE-----' "$crt" || true)
    if [ "${n:-0}" -le 1 ]; then
      cat "$crt" "$base/ca/ca.crt" > "$crt.tmp"
      mv "$crt.tmp" "$crt"
    fi
  done
  find "$base" -type d -exec chmod 750 {} \;
  chown -R 1000:0 "$base"
  chmod 750 "$base" "$base/ca" "$base/elastic" "$base/kibana" "$base/fleet-server"
  chmod 640 "$base"/ca/* "$base"/elastic/* "$base"/kibana/* "$base"/fleet-server/* 2>/dev/null || true
  echo "TLS certificates ready."
}

es_code() { # http status for an authenticated ES GET
  curl -s --connect-timeout 3 --max-time 8 --cacert "$STACK_DIR/certs/ca/ca.crt" -o /tmp/es-probe.json -w '%{http_code}' \
    -u "elastic:${ELASTIC_PASSWORD}" "https://localhost:9200$1" 2>/dev/null || echo 000
}

reset_elastic_password() {
  # Reset elastic via CLI to a temp password, then set it to ELASTIC_PASSWORD from .env via REST.
  # Keeps ES and .env synchronized to the configured password (never overwrites .env with random).
  local out tmp_pw code
  out=$(podman exec elastic bin/elasticsearch-reset-password --url https://localhost:9200 -u elastic -a -b -f 2>&1) || { echo "$out" >&2; return 1; }
  tmp_pw=$(printf '%s\n' "$out" | sed -n 's/.*New \(password\|value\):[[:space:]]*//p' | tail -n 1 | tr -d '\r' | tr -d ' ')
  if [ -z "$tmp_pw" ]; then
    echo "ERROR: could not parse temp elastic password from CLI output: $out" >&2
    return 1
  fi
  code=$(curl -s --connect-timeout 3 --max-time 15 --cacert "$STACK_DIR/certs/ca/ca.crt" -o /tmp/elastic-pw.json -w '%{http_code}' \
    -u "elastic:${tmp_pw}" -X POST "https://localhost:9200/_security/user/elastic/_password" \
    -H 'Content-Type: application/json' -d "{\"password\":\"${ELASTIC_PASSWORD}\"}" 2>/dev/null || echo 000)
  if [ "$code" != "200" ] && [ "$code" != "204" ]; then
    echo "ERROR: setting elastic password to .env value failed (HTTP $code): $(cat /tmp/elastic-pw.json 2>/dev/null)" >&2
    return 1
  fi
  echo "elastic password synchronized with .env."
  return 0
}

ensure_elastic_password() { # verify elastic auth works with .env password, resetting if 401
  local code i
  for i in $(seq 1 15); do
    code=$(es_code /)
    if [ "$code" = "200" ]; then return 0; fi
    if [ "$code" = "401" ]; then
      reset_elastic_password || return 1
      code=$(es_code /)
      [ "$code" = "200" ] && return 0
    fi
    sleep 3
  done
  return 1
}

set_kibana_system_password() {
  local code="" i
  for i in $(seq 1 10); do
    code=$(curl -s --max-time 10 --cacert "$STACK_DIR/certs/ca/ca.crt" -o /tmp/kbn-pw.json -w '%{http_code}' \
      -u "elastic:${ELASTIC_PASSWORD}" -X POST "https://localhost:9200/_security/user/kibana_system/_password" \
      -H 'Content-Type: application/json' -d "{\"password\":\"${KIBANA_SYSTEM_PASSWORD}\"}" 2>/dev/null || echo 000)
    if [ "$code" = "200" ] || [ "$code" = "204" ]; then
      return 0
    fi
    sleep 6
  done
  echo "ERROR: setting kibana_system password failed (HTTP $code): $(cat /tmp/kbn-pw.json 2>/dev/null)" >&2
  return 1
}

wait_master() { # max_seconds -> 0 ok, 1 timeout/no master, 2 master up but elastic password mismatch (401)
  local tries=$(( ${1:-120} / 3 )) i code
  for i in $(seq 1 "$tries"); do
    code=$(es_code /_cluster/health)
    case "$code" in
      200) return 0 ;;
      401) return 2 ;;
    esac
    sleep 3
  done
  return 1
}

apply_staged_license() {
  [ -f "$STACK_DIR/license.json" ] || return 1
  local code
  code=$(curl -s --connect-timeout 5 --max-time 30 --cacert "$STACK_DIR/certs/ca/ca.crt" -o /tmp/license-apply.json -w '%{http_code}' \
    -u "elastic:${ELASTIC_PASSWORD}" -X PUT "https://localhost:9200/_license?acknowledge=true" \
    -H 'Content-Type: application/json' --data-binary @"$STACK_DIR/license.json" 2>/dev/null || echo 000)
  if [ "$code" != "200" ]; then
    echo "WARN: license apply returned HTTP $code: $(cat /tmp/license-apply.json 2>/dev/null | head -c 600)" >&2
    return 1
  fi
  return 0
}

license_fips_capable() {
  curl -s --max-time 10 --cacert "$STACK_DIR/certs/ca/ca.crt" -u "elastic:${ELASTIC_PASSWORD}" \
    "https://localhost:9200/_license" 2>/dev/null | \
    python3 -c "import sys,json; t=json.load(sys.stdin)['license']['type'].lower(); sys.exit(0 if t in ('platinum','enterprise','trial') else 1)" 2>/dev/null
}

set_es_fips() { # true|false
  if grep -q '^ES_FIPS=' "$STACK_DIR/.env"; then
    sed -i "s/^ES_FIPS=.*/ES_FIPS=$1/" "$STACK_DIR/.env"
  else
    printf 'ES_FIPS=%s\n' "$1" >> "$STACK_DIR/.env"
  fi
  export ES_FIPS="$1"
  $COMPOSE up -d elastic
}

ensure_master_and_license() {
  local want_fips="${ES_FIPS:-true}" rc=0
  set +e; wait_master 45; rc=$?; set -e
  if [ "$rc" = "0" ]; then
    echo "Elasticsearch master is up."
    return 0
  fi
  if [ "$rc" = "2" ]; then
    echo "Elasticsearch master is up but elastic password differs from .env; resetting..."
    reset_elastic_password || true
    set +e; wait_master 60; rc=$?; set -e
    [ "$rc" = "0" ] && { echo "Elasticsearch master is up."; return 0; }
  fi
  if [ "$want_fips" = "true" ] && podman logs elastic 2>&1 | grep -q "FIPS mode cannot be used with a"; then
    echo "Detected FIPS + BASIC license deadlock."
    echo "Bootstrapping with FIPS temporarily disabled so the staged license can be applied..."
    set_es_fips false
    set +e; wait_master 90; rc=$?; set -e
    if [ "$rc" = "2" ]; then
      reset_elastic_password || true
      set +e; wait_master 60; rc=$?; set -e
    fi
    if [ "$rc" != "0" ]; then
      echo "ERROR: Elasticsearch master not ready during FIPS-off bootstrap." >&2
      podman logs --tail 60 elastic >&2 || true
      return 1
    fi
    ensure_elastic_password || true
    if apply_staged_license && license_fips_capable; then
      echo "FIPS-capable license applied; re-enabling Elasticsearch FIPS mode..."
      set_es_fips true
      # Retry loop: restart ES with FIPS on and wait for green + valid license.
      local fips_attempt=0
      while [ "$fips_attempt" -lt 3 ]; do
        fips_attempt=$((fips_attempt + 1))
        set +e; wait_master 180; rc=$?; set -e
        if [ "$rc" = "0" ] && license_fips_capable; then
          echo "Elasticsearch is up in FIPS mode with a valid license."
          return 0
        fi
        echo "Retry $fips_attempt/3: Elasticsearch not green or license expired; waiting..."
        sleep 15
      done
      echo "ERROR: Elasticsearch failed to reach FIPS + green state after retries." >&2
      podman logs --tail 60 elastic >&2 || true
      return 1
    fi
    echo "ERROR: Could not apply a Platinum/Enterprise license for FIPS mode." >&2
    echo "Provide one via --license/--license-enc (or LICENSE_PASS for license.enc) and re-run, or pass --no-fips." >&2
    return 1
  fi
  # Final non-FIPS / general attempt
  if wait_master 60; then
    ensure_elastic_password || true
    # If license staged and license is still BASIC and FIPS is wanted, apply license then restart FIPS.
    if [ "${ES_FIPS:-true}" = "true" ] && [ -f "$STACK_DIR/license.json" ] && ! license_fips_capable; then
      if apply_staged_license && license_fips_capable; then
        echo "License applied; restarting Elasticsearch with FIPS enabled..."
        set_es_fips true
        wait_master 180 || true
      fi
    fi
    echo "Elasticsearch master is up."; return 0
  fi
  echo "ERROR: Elasticsearch not ready (no elected master responding to authenticated API)." >&2
  podman logs --tail 100 elastic >&2 || true
  return 1
}

wait_kibana() {
  echo "Waiting for Kibana..."
  for i in $(seq 1 180); do
    s=$("${CURL_CA[@]}" -u "elastic:${ELASTIC_PASSWORD}" https://localhost:5601/api/status 2>/dev/null || true)
    if echo "$s" | grep -q '"level":"available"'; then echo "Kibana is up."; return 0; fi
    sleep 5
  done
  echo "ERROR: Kibana not ready" >&2; podman logs --tail 120 kibana >&2 || true; return 1
}

case "${1:-up}" in
  up)
    $COMPOSE up -d setup
    for i in $(seq 1 90); do
      st=$(podman inspect --format '{{.State.Status}} {{.State.ExitCode}}' es-setup 2>/dev/null || echo "missing 1")
      echo "$st" | grep -q "exited 0" && { echo "Setup complete."; break; }
      echo "$st" | grep -q "exited" && { podman logs es-setup >&2; exit 1; }
      sleep 2
    done

    normalize_certs

    # Bring up airgap support services if present in compose.
    # EPR indexes ~15k package zips on first boot and only opens :8080 once done; do NOT block ES startup on it.
    if [ "${AIRGAP:-false}" = "true" ]; then
      $COMPOSE up -d package-registry artifacts-web || true
      echo "Checking airgap support services (EPR may continue indexing in background)..."
      for i in $(seq 1 15); do
        if curl -sf --max-time 3 http://127.0.0.1:${ARTIFACTS_PORT:-9080}/health >/dev/null 2>&1; then echo "Artifacts web server is up."; break; fi
        sleep 2
      done
      if curl -sf --max-time 3 http://127.0.0.1:${EPR_PORT:-8081}/health >/dev/null 2>&1; then
        echo "Package registry is up."
      else
        echo "Package registry still indexing packages in background (normal on first boot)."
      fi
    fi
    # Optional NPM (if service exists in compose)
    if $COMPOSE config --services 2>/dev/null | grep -qx npm; then
      $COMPOSE up -d npm || true
    fi

    export ES_FIPS="${ES_FIPS:-true}"
    $COMPOSE up -d elastic
    ensure_master_and_license

    ensure_elastic_password || { echo "ERROR: cannot authenticate to Elasticsearch as elastic" >&2; exit 1; }
    echo "Setting kibana_system password..."
    set_kibana_system_password
    echo "kibana_system password set."

    $COMPOSE up -d kibana; wait_kibana

    echo "Configuring Fleet..."
    KBN=https://localhost:5601
    AUTH="elastic:${ELASTIC_PASSWORD}"
    fleet_api() { # method url outfile jsondata
      local method="$1" url="$2" out="$3" data="$4" i code
      for i in $(seq 1 30); do
        code=$("${CURL_CA[@]}" -o "$out" -w '%{http_code}' -u "$AUTH" -H 'kbn-xsrf: true' -H 'Content-Type: application/json' -X "$method" "$url" -d "$data" 2>/dev/null || echo 000)
        case "$code" in 200|201|202|204|409) return 0 ;; esac
        if [ "$code" = "400" ]; then
          echo "WARN: Fleet API $method $url HTTP 400: $(head -c 400 "$out" 2>/dev/null)" >&2
          return 0
        fi
        sleep 5
      done
      echo "WARN: Fleet API $method $url failed (HTTP $code): $(head -c 400 "$out" 2>/dev/null)" >&2
      return 0
    }
    fleet_api POST "$KBN/api/fleet/setup" /tmp/fleet-setup.json '{}'
    # Trust our CA in the default Fleet output (needed for agent monitoring over HTTPS)
    FP=$(openssl x509 -fingerprint -sha256 -noout -in "${STACK_DIR}/certs/ca/ca.crt" | sed 's/.*=//;s/://g' | tr 'A-F' 'a-f')
    fleet_api PUT "$KBN/api/fleet/outputs/fleet-default-output" /tmp/fleet-output.json "{\"name\":\"default\",\"type\":\"elasticsearch\",\"hosts\":[\"https://${HOST_NAME}:9200\"],\"is_default\":true,\"is_default_monitoring\":true,\"ca_trusted_fingerprint\":\"$FP\"}"
    fleet_api POST "$KBN/api/fleet/agent_policies?sys_monitoring=true" /tmp/fleet-policy.json '{"id":"fleet-server-policy","name":"Fleet Server policy","namespace":"default","monitoring_enabled":["logs","metrics"],"has_fleet_server":true}'
    TOKEN=""
    if [ -f "$STACK_DIR/.fleet-token" ]; then
      TOKEN=$(sed -n 's/^FLEET_SERVER_SERVICE_TOKEN=//p' "$STACK_DIR/.fleet-token" | tail -n 1)
    fi
    if [ -z "$TOKEN" ]; then
      fleet_api POST "$KBN/api/fleet/service_tokens" /tmp/fleet-token.json '{}'
      TOKEN=$(python3 -c 'import json; d=json.load(open("/tmp/fleet-token.json")); print(d.get("value") or (d.get("item") or {}).get("value",""))' 2>/dev/null || true)
      if [ -n "$TOKEN" ]; then
        printf 'FLEET_SERVER_SERVICE_TOKEN=%s\n' "$TOKEN" > "$STACK_DIR/.fleet-token"
        chmod 600 "$STACK_DIR/.fleet-token"
      fi
    fi
    if [ -n "$TOKEN" ]; then
      export FLEET_SERVER_SERVICE_TOKEN="$TOKEN"
      echo "Fleet service token ready."
    else
      echo "WARN: could not obtain Fleet service token" >&2
    fi

    # Configure local agent binary download source for airgap (serves /downloads/ from artifacts-web)
    if [ "${AIRGAP:-false}" = "true" ]; then
      ARTIFACTS_BASE_URL="http://${HOST_NAME}:${ARTIFACTS_PORT:-9080}/downloads/"
      echo "Configuring Fleet agent binary download source -> ${ARTIFACTS_BASE_URL}"
      # Always use POST with explicit id for first-create, then PUT to update (idempotent).
      # Some Kibana versions reject PUT to an ID-less endpoint; prefer explicit POST+PUT.
      DL_CODE=$("${CURL_CA[@]}" -o /tmp/fleet-dl.json -w '%{http_code}' -u "$AUTH" -H 'kbn-xsrf: true' -H 'Content-Type: application/json' -X PUT "$KBN/api/fleet/agent_download_sources/local-airgap" -d "{\"name\":\"Local Airgap Artifacts\",\"host\":\"${ARTIFACTS_BASE_URL}\",\"is_default\":true}" 2>/dev/null || echo 000)
      if [ "$DL_CODE" = "404" ] || [ "$DL_CODE" = "400" ]; then
        # Fallback: POST with explicit id.
        fleet_api POST "$KBN/api/fleet/agent_download_sources" /tmp/fleet-dl2.json "{\"id\":\"local-airgap\",\"name\":\"Local Airgap Artifacts\",\"host\":\"${ARTIFACTS_BASE_URL}\",\"is_default\":true}"
      elif [ "$DL_CODE" = "409" ]; then
        # Conflict — resource exists; overwrite with PUT.
        fleet_api PUT "$KBN/api/fleet/agent_download_sources/local-airgap" /tmp/fleet-dl3.json "{\"name\":\"Local Airgap Artifacts\",\"host\":\"${ARTIFACTS_BASE_URL}\",\"is_default\":true}"
      fi
      # Also ensure default output points at our ES (idempotent)
      fleet_api PUT "$KBN/api/fleet/outputs/fleet-default-output" /tmp/fleet-output2.json "{\"name\":\"default\",\"type\":\"elasticsearch\",\"hosts\":[\"https://${HOST_NAME}:9200\"],\"is_default\":true,\"is_default_monitoring\":true,\"ca_trusted_fingerprint\":\"$FP\"}"
      echo "Fleet agent download source configured (local-airgap)."
      echo "NOTE: Populate ${STACK_DIR}/artifacts/downloads/ and ${STACK_DIR}/artifacts/endpoint-artifacts/ using airgap/mirror-artifacts.sh on a connected machine."
      echo "NOTE: For Elastic Defend, set each policy's advanced artifact base URL to http://${HOST_NAME}:${ARTIFACTS_PORT:-9080}/endpoint-artifacts/ (per OS) in the integration policy."

      # Pre-flight check: warn if artifact directories are empty before Fleet starts.
      DL_COUNT=$(find "$STACK_DIR/artifacts/downloads/" -type f 2>/dev/null | wc -l || echo 0)
      EP_COUNT=$(find "$STACK_DIR/artifacts/endpoint-artifacts/" -type f 2>/dev/null | wc -l || echo 0)
      if [ "$DL_COUNT" -eq 0 ]; then
        echo "WARN: artifacts/downloads/ is empty — Fleet agents won't download binaries until populated."
      else
        echo "Artifacts check: downloads/ has $DL_COUNT file(s)."
      fi
      if [ "$EP_COUNT" -eq 0 ]; then
        echo "WARN: artifacts/endpoint-artifacts/ is empty — Elastic Defend won't serve endpoints until populated."
      else
        echo "Artifacts check: endpoint-artifacts/ has $EP_COUNT file(s)."
      fi
    fi

    $COMPOSE up -d fleet-server
    echo "Waiting for Fleet Server..."
    fleet_healthy=false
    for i in $(seq 1 36); do
      s=$(curl -sk --connect-timeout 2 --max-time 5 https://localhost:8220/api/status 2>/dev/null || true)
      if echo "$s" | grep -q 'HEALTHY'; then fleet_healthy=true; echo "Fleet Server healthy."; echo "$s"; break; fi
      sleep 5
    done
    if [ "$fleet_healthy" != "true" ]; then
      echo "WARN: Fleet Server not healthy yet; checking logs for stale token/state..." >&2
      podman logs --tail 25 fleet-server >&2 2>&1 || true
      if podman logs fleet-server 2>&1 | grep -qiE '401|403|unauthorized|security_exception|token.*(invalid|expired|not found)|fleet-server.*already'; then
        echo "Refreshing Fleet service token and re-enrolling Fleet Server with clean state..."
        rm -f "$STACK_DIR/.fleet-token"
        TOKEN=""
        fleet_api POST "$KBN/api/fleet/service_tokens" /tmp/fleet-token.json '{}'
        TOKEN=$(python3 -c 'import json; d=json.load(open("/tmp/fleet-token.json")); print(d.get("value") or (d.get("item") or {}).get("value",""))' 2>/dev/null || true)
        if [ -n "$TOKEN" ]; then
          printf 'FLEET_SERVER_SERVICE_TOKEN=%s\n' "$TOKEN" > "$STACK_DIR/.fleet-token"
          chmod 600 "$STACK_DIR/.fleet-token"
          export FLEET_SERVER_SERVICE_TOKEN="$TOKEN"
          podman rm -f fleet-server >/dev/null 2>&1 || true
          rm -rf "$STACK_DIR/fleetdata"/*
          $COMPOSE up -d fleet-server
          for i in $(seq 1 36); do
            s=$(curl -sk --connect-timeout 2 --max-time 5 https://localhost:8220/api/status 2>/dev/null || true)
            if echo "$s" | grep -q 'HEALTHY'; then fleet_healthy=true; echo "Fleet Server healthy."; echo "$s"; break; fi
            sleep 5
          done
        fi
      fi
    fi

    # Apply license if staged and different/not yet active (idempotent). Safe to re-run.
    if [ -f "$STACK_DIR/license.json" ]; then
      if ! license_fips_capable; then
        echo "Applying Elastic license from $STACK_DIR/license.json ..."
        if apply_staged_license; then echo "License applied."; else echo "WARN: License apply failed; see /tmp/license-apply.json" >&2; fi
      fi
      "${CURL_CA[@]}" -u "elastic:${ELASTIC_PASSWORD}" "https://localhost:9200/_license" 2>/dev/null \
        | python3 -c "import sys,json; d=json.load(sys.stdin)['license']; print('License: type={} status={} expiry={}'.format(d.get('type'),d.get('status'),d.get('expiry_date_in_millis')))" 2>/dev/null || true
    fi

    if [ "${AIRGAP:-false}" = "true" ]; then
      if curl -sf --max-time 3 http://127.0.0.1:${EPR_PORT:-8081}/health >/dev/null 2>&1; then
        echo "Package registry healthy."
      else
        echo "NOTE: package-registry is still indexing packages (check: curl -s http://127.0.0.1:${EPR_PORT:-8081}/health)."
      fi
    fi
    $COMPOSE ps
    ;;
  down) $COMPOSE down ;;
  status) $COMPOSE ps ;;
  *) echo "Usage: $0 {up|down|status}"; exit 1 ;;
esac
SCRIPT
# Ensure start script paths match the actual STACK_DIR.
sed -i "s|/opt/elastic-stack|${STACK_DIR}|g" "$STACK_DIR/start-stack.sh"
chown root:root "$STACK_DIR/start-stack.sh"
chmod 700 "$STACK_DIR/start-stack.sh"
if command -v semanage >/dev/null; then
  semanage fcontext -a -t bin_t "$STACK_DIR/start-stack.sh" 2>/dev/null || \
    semanage fcontext -m -t bin_t "$STACK_DIR/start-stack.sh" 2>/dev/null || true
fi
restorecon -F "$STACK_DIR/start-stack.sh" >/dev/null 2>&1 || chcon -t bin_t "$STACK_DIR/start-stack.sh" 2>/dev/null || true

# ---------- systemd ----------
cat > /etc/systemd/system/elastic-stack.service <<EOF
[Unit]
Description=Elastic Stack (Elasticsearch, Kibana, Fleet Server) via Podman
RequiresMountsFor=${STACK_DIR}
Wants=network-online.target fapolicyd.service
After=local-fs.target network-online.target fapolicyd.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${STACK_DIR}
ExecStart=/bin/bash ${STACK_DIR}/start-stack.sh up
ExecStop=/usr/bin/podman-compose -f ${STACK_DIR}/compose.yaml down
TimeoutStartSec=1800

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl reset-failed elastic-stack.service >/dev/null 2>&1 || true
systemctl enable elastic-stack.service >/dev/null

log "Starting Elastic Stack..."
"$STACK_DIR/start-stack.sh" up

log "Installation complete."
echo "  Kibana: https://${HOST_NAME}:5601"
echo "  User:   elastic"
echo "  Pass:   ${ELASTIC_PASSWORD}  (stored in ${STACK_DIR}/.env)"
echo "  CA:     ${STACK_DIR}/certs/ca/ca.crt"
echo "  Images: ${IMAGE_DIR} (for airgap: podman save | gzip)"
cat > /root/README-elastic-stack.md <<EOF
# Elastic Stack installation (installer v${INSTALLER_VERSION})

## Endpoints
- Kibana:        https://${HOST_NAME}:5601
- Elasticsearch: https://${HOST_NAME}:9200
- Fleet Server:  https://${HOST_NAME}:8220
- Package Reg.:  http://127.0.0.1:${EPR_PORT:-8081}/health (airgap only, host loopback; Kibana uses http://package-registry:8080)

## Credentials & TLS
- User: elastic
- Password: stored in ${STACK_DIR}/.env (ELASTIC_PASSWORD; default default_PASSWORD_8675309)
- CA cert: ${STACK_DIR}/certs/ca/ca.crt

## Layout & images
- Stack dir: ${STACK_DIR} (on /dev/sdb mounted at ${DATA_MOUNT})
- Podman graphroot: ${DATA_MOUNT}/containers/storage
- Image archives: ${IMAGE_DIR}
- Elasticsearch FIPS: ${ES_FIPS} (requires Platinum/Enterprise license; bootstrapped automatically)

## Airgap / Elastic Defend (Airgap=${AIRGAP})
- Local Package Registry (EPR): docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips
  (FIPS variant preferred; falls back to non-FIPS if FIPS image unavailable.)
- Artifact server: ${NGINX_IMAGE} on port ${ARTIFACTS_PORT:-9080}
  - Agent binaries:   ${STACK_DIR}/artifacts/downloads/
  - Defend artifacts: ${STACK_DIR}/artifacts/endpoint-artifacts/
  - Mirror on a connected host with: airgap/mirror-artifacts.sh
  - In Kibana Fleet integration policy, point Defend artifact downloads at:
    http://${HOST_NAME}:${ARTIFACTS_PORT:-9080}/endpoint-artifacts/

## Operations
  sudo ${STACK_DIR}/start-stack.sh {up|down|status}
  sudo /opt/elastic-installer/install-elastic-stack.sh --up
  sudo /opt/elastic-installer/install-elastic-stack.sh --status
  sudo systemctl status elastic-stack.service
EOF
echo "  Docs:   /root/README-elastic-stack.md"
