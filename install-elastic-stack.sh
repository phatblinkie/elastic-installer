#!/bin/bash
set -euo pipefail
INSTALLER_VERSION="1.2.1"

STACK_VERSION="${STACK_VERSION:-9.5.6}"
STACK_DIR="${STACK_DIR:-}"
RPM_DIR="${RPM_DIR:-/opt/elastic-installer/rpms}"
IMAGE_DIR="${IMAGE_DIR:-/opt/elastic-installer/container-images}"
TMPDIR_BASE="${TMPDIR_BASE:-}"   # podman load temp dir (needs space for large tars); override with --tmpdir

# Secondary-disk storage (recommended: /var is often too small for container images/layers)
# Defaults are hard-coded for this deployment; override with --data-disk/--data-mount/--skip-disk-setup.
DATA_DISK="${DATA_DISK:-/dev/sdb}"          # block device to partition+format+mount
DATA_MOUNT="${DATA_MOUNT:-/mnt/elastic}"
SETUP_DISK=false
SKIP_DISK_SETUP=false

# Canonical image names match Iron Bank provenance.
ES_IMAGE="registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${STACK_VERSION}"
KIBANA_IMAGE="registry1.dso.mil/ironbank/elastic/kibana/kibana:${STACK_VERSION}"
AGENT_IMAGE="registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${STACK_VERSION}"
# Legacy names (old tarballs / old installs) accepted for compatibility.
ES_IMAGE_LEGACY="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"
KIBANA_IMAGE_LEGACY="docker.elastic.co/kibana/kibana:${STACK_VERSION}"
AGENT_IMAGE_LEGACY="docker.elastic.co/elastic-agent/elastic-agent:${STACK_VERSION}"
AGENT_IMAGE_LEGACY2="docker.elastic.co/beats/elastic-agent:${STACK_VERSION}"

# Airgap / Elastic Defend support (opt-in)
AIRGAP=false
EPR_IMAGE="docker.elastic.co/package-registry/distribution:${STACK_VERSION}"
EPR_IMAGE_FIPS="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"
NGINX_IMAGE="registry1.dso.mil/ironbank/opensource/nginx/nginx:1.31.11"
ARTIFACTS_PORT="${ARTIFACTS_PORT:-9080}"
ARTIFACTS_DIR=""          # host dir containing mirrored artifacts (defaults to $STACK_DIR/artifacts)

# Optional NPM (NOT Iron Bank / NOT FIPS) -- off by default
WITH_NPM=false
NPM_IMAGE="docker.io/jc21/nginx-proxy-manager:2.12.3"

# License (plaintext JSON, or an openssl-encrypted bundle for safe repo storage)
LICENSE_FILE=""
LICENSE_ENC=""
LICENSE_PASS="${LICENSE_PASS:-}"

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
    --airgap) AIRGAP=true; shift ;;
    --epr-image) EPR_IMAGE="$2"; shift 2 ;;
    --nginx-image) NGINX_IMAGE="$2"; shift 2 ;;
    --artifacts-port) ARTIFACTS_PORT="$2"; shift 2 ;;
    --artifacts-dir) ARTIFACTS_DIR="$2"; shift 2 ;;
    --with-npm) WITH_NPM=true; shift ;;
    --npm-image) NPM_IMAGE="$2"; shift 2 ;;
    --data-disk) DATA_DISK="$2"; SETUP_DISK=true; shift 2 ;;
    --data-mount) DATA_MOUNT="$2"; shift 2 ;;
    --setup-disk) SETUP_DISK=true; shift ;;
    --skip-disk-setup) SKIP_DISK_SETUP=true; shift ;;
    --stack-dir) STACK_DIR="$2"; shift 2 ;;
    --version) STACK_VERSION="$2"; ES_IMAGE="registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${STACK_VERSION}"; KIBANA_IMAGE="registry1.dso.mil/ironbank/elastic/kibana/kibana:${STACK_VERSION}"; AGENT_IMAGE="registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${STACK_VERSION}"; ES_IMAGE_LEGACY="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"; KIBANA_IMAGE_LEGACY="docker.elastic.co/kibana/kibana:${STACK_VERSION}"; AGENT_IMAGE_LEGACY="docker.elastic.co/elastic-agent/elastic-agent:${STACK_VERSION}"; AGENT_IMAGE_LEGACY2="docker.elastic.co/beats/elastic-agent:${STACK_VERSION}"; EPR_IMAGE="docker.elastic.co/package-registry/distribution:${STACK_VERSION}"; EPR_IMAGE_FIPS="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"; shift 2 ;;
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
    *) die "Unknown arg: $1" ;;
  esac
done

# Auto-enable secondary-disk setup when the default/selected disk is present.
if [[ "$SKIP_DISK_SETUP" != "true" && "$SETUP_DISK" != "true" && -n "$DATA_DISK" && -b "$DATA_DISK" ]]; then
  SETUP_DISK=true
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
  log "Configured podman graphroot -> ${mount}/containers/storage"

  # Apply new storage config.
  if command -v podman >/dev/null 2>&1; then
    podman system migrate >/dev/null 2>&1 || true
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
    log "Migration complete. Old data left at $old (remove manually after verifying)."
  fi

  # SELinux contexts for the new locations.
  if command -v semanage >/dev/null; then
    semanage fcontext -a -e /var/lib/containers "${mount}/containers" 2>/dev/null || \
      semanage fcontext -m -e /var/lib/containers "${mount}/containers" 2>/dev/null || true
    semanage fcontext -a -t container_file_t "${mount}/elastic-stack(/.*)?" 2>/dev/null || \
      semanage fcontext -m -t container_file_t "${mount}/elastic-stack(/.*)?" 2>/dev/null || true
    restorecon -R "$mount/containers" "$mount/elastic-stack" >/dev/null 2>&1 || true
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
  if [[ -n "$LICENSE_FILE" ]]; then
    [[ -f "$LICENSE_FILE" ]] || die "License file not found: $LICENSE_FILE"
    cp -f "$LICENSE_FILE" "$out"
    return 0
  fi
  local enc="$LICENSE_ENC"
  if [[ -z "$enc" && -f "$(dirname "$0")/license/license.enc" ]]; then
    enc="$(dirname "$0")/license/license.enc"
  fi
  if [[ -n "$enc" ]]; then
    [[ -f "$enc" ]] || die "Encrypted license not found: $enc"
    if [[ -z "$LICENSE_PASS" ]]; then
      read -r -s -p "License decryption password: " LICENSE_PASS || true; echo
    fi
    [[ -n "$LICENSE_PASS" ]] || die "License decryption password required (--license-pass or LICENSE_PASS)"
    decrypt_license "$enc" "$LICENSE_PASS" > "$out" || { rm -f "$out"; die "Failed to decrypt license (wrong password or corrupt file)"; }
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
  # shellcheck disable=SC1090
  set -a; source "$STACK_DIR/.env"; set +a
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
read -r -p "Elastic IP address [${DEFAULT_IP}]: " USER_IP
HOST_IP=${USER_IP:-$DEFAULT_IP}
read -r -p "Elastic hostname/FQDN [${DEFAULT_HOSTNAME}]: " USER_HOSTNAME
HOST_NAME=${USER_HOSTNAME:-$DEFAULT_HOSTNAME}
[[ -n "$HOST_NAME" ]] || HOST_NAME="$HOST_IP"
read -r -s -p "Elastic 'elastic' user password [leave blank to generate random]: " USER_ELASTIC_PASSWORD || true
echo
USER_ELASTIC_PASSWORD=${USER_ELASTIC_PASSWORD:-}
if [[ -n "$USER_ELASTIC_PASSWORD" ]]; then
  read -r -s -p "Confirm elastic password: " USER_ELASTIC_PASSWORD2 || true
  echo
  [[ "$USER_ELASTIC_PASSWORD" == "${USER_ELASTIC_PASSWORD2:-}" ]] || die "Passwords do not match."
fi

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
  if command -v podman >/dev/null 2>&1 && [[ -n "$(podman ps -q 2>/dev/null)" ]]; then
    log "Stopping running containers before storage migration..."
    podman stop -a >/dev/null 2>&1 || true
  fi
  if command -v podman >/dev/null 2>&1; then podman system migrate >/dev/null 2>&1 || true; fi
  # Migrate existing podman storage if target is empty.
  if [[ -d /var/lib/containers/storage ]] && [[ "$(ls -A /var/lib/containers/storage 2>/dev/null)" ]] && [[ ! "$(ls -A "${DATA_MOUNT}/containers/storage" 2>/dev/null)" ]]; then
    log "Migrating existing podman storage to ${DATA_MOUNT}/containers/storage..."
    if command -v rsync >/dev/null 2>&1; then
      rsync -aHAX --numeric-ids /var/lib/containers/storage/ "${DATA_MOUNT}/containers/storage"/
    else
      cp -a /var/lib/containers/storage/. "${DATA_MOUNT}/containers/storage"/
    fi
    log "Podman storage migration complete (old data left at /var/lib/containers/storage)."
  fi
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

cat > "$STACK_DIR/config/kibana.yml" <<'KIBANAYML'
xpack.security.loginAssistanceMessage: |
  You are accessing a U.S. Government (USG) Information System (IS) that is provided for USG-authorized use only. By using this IS (which includes any device attached to this IS), you consent to the following conditions: The USG routinely intercepts and monitors communications on this IS for purposes including, but not limited to, penetration testing, COMSEC monitoring, network operations and defense, personnel misconduct (PM), law enforcement (LE), and counterintelligence (CI) investigations.
xpack.security.session.idleTimeout: "15m"
xpack.security.session.lifespan: "8h"
server.ssl.supportedProtocols: ["TLSv1.3", "TLSv1.2"]
server.securityResponseHeaders.strictTransportSecurity: "max-age=31536000; includeSubDomains"
KIBANAYML
chown 1000:0 "$STACK_DIR/config/kibana.yml"
chmod 640 "$STACK_DIR/config/kibana.yml"

if command -v semanage >/dev/null; then
  semanage fcontext -a -t container_file_t "$STACK_DIR(/.*)?" 2>/dev/null || semanage fcontext -m -t container_file_t "$STACK_DIR(/.*)?" 2>/dev/null || true
  restorecon -R "$STACK_DIR" >/dev/null || true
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
  local esc="${EXTERNAL_ES_CERT:-${CERTS_DIR:+$CERTS_DIR/es01/es01.crt}}"
  local esk="${EXTERNAL_ES_KEY:-${CERTS_DIR:+$CERTS_DIR/es01/es01.key}}"
  local kc="${EXTERNAL_KIBANA_CERT:-${CERTS_DIR:+$CERTS_DIR/kibana/kibana.crt}}"
  local kk="${EXTERNAL_KIBANA_KEY:-${CERTS_DIR:+$CERTS_DIR/kibana/kibana.key}}"
  local fc="${EXTERNAL_FLEET_CERT:-${CERTS_DIR:+$CERTS_DIR/fleet-server/fleet-server.crt}}"
  local fk="${EXTERNAL_FLEET_KEY:-${CERTS_DIR:+$CERTS_DIR/fleet-server/fleet-server.key}}"

  if [[ -z "$ca$esc$kc$fc" ]]; then
    return 0
  fi
  log "Installing externally supplied TLS certificates..."
  [[ -n "$ca" && -n "$esc" && -n "$esk" && -n "$kc" && -n "$kk" && -n "$fc" && -n "$fk" ]] \
    || die "External certs require ca, es01 cert/key, kibana cert/key, and fleet-server cert/key."

  command -v openssl >/dev/null 2>&1 || die "openssl is required to validate external certificates"

  mkdir -p "$STACK_DIR"/certs/{ca,es01,kibana,fleet-server}
  cp -f "$ca"  "$STACK_DIR/certs/ca/ca.crt"
  cp -f "$esc" "$STACK_DIR/certs/es01/es01.crt"
  cp -f "$esk" "$STACK_DIR/certs/es01/es01.key"
  cp -f "$kc"  "$STACK_DIR/certs/kibana/kibana.crt"
  cp -f "$kk"  "$STACK_DIR/certs/kibana/kibana.key"
  cp -f "$fc"  "$STACK_DIR/certs/fleet-server/fleet-server.crt"
  cp -f "$fk"  "$STACK_DIR/certs/fleet-server/fleet-server.key"

  check_cert_pair es01         "$STACK_DIR/certs/es01/es01.crt"                 "$STACK_DIR/certs/es01/es01.key"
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
  local image="$1" tar="$2"; shift 2
  local aliases=("$@")
  if podman image exists "$image"; then log "Image present: $image"; return 0; fi
  # Accept an already-present legacy/alias name and retag to canonical.
  for alt in "${aliases[@]}"; do
    if [[ -n "$alt" ]] && podman image exists "$alt"; then
      log "Retagging $alt -> $image"
      podman tag "$alt" "$image"
      return 0
    fi
  done
  if [[ -f "$tar" ]]; then
    log "Loading $image from $tar (TMPDIR=$TMPDIR) ..."
    gunzip -c "$tar" | podman load
    # If the tar contained a legacy name, retag to the canonical name.
    if ! podman image exists "$image"; then
      for alt in "${aliases[@]}"; do
        if [[ -n "$alt" ]] && podman image exists "$alt"; then
          log "Retagging $alt -> $image"
          podman tag "$alt" "$image"
          break
        fi
      done
    fi
    podman image exists "$image" || die "Loaded $tar but image $image not found (check tar contents/tags)"
  else
    log "Pulling $image ..."
    podman pull "$image"
  fi
}

load_or_pull "$ES_IMAGE" "$IMAGE_DIR/elasticsearch-${STACK_VERSION}.tar.gz" "$ES_IMAGE_LEGACY"
load_or_pull "$KIBANA_IMAGE" "$IMAGE_DIR/kibana-${STACK_VERSION}.tar.gz" "$KIBANA_IMAGE_LEGACY"
# Agent: accept either current or legacy names/tarball names.
if [[ -f "$IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz" ]]; then
  load_or_pull "$AGENT_IMAGE" "$IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz" "$AGENT_IMAGE_LEGACY" "$AGENT_IMAGE_LEGACY2"
elif [[ -f "$IMAGE_DIR/beats-elastic-agent-${STACK_VERSION}.tar.gz" ]]; then
  load_or_pull "$AGENT_IMAGE" "$IMAGE_DIR/beats-elastic-agent-${STACK_VERSION}.tar.gz" "$AGENT_IMAGE_LEGACY" "$AGENT_IMAGE_LEGACY2"
else
  if ! podman image exists "$AGENT_IMAGE" && ! podman image exists "$AGENT_IMAGE_LEGACY" && ! podman image exists "$AGENT_IMAGE_LEGACY2"; then
    podman pull "$AGENT_IMAGE" || die "Missing agent image. Provide $IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz for airgap installs."
  fi
  if ! podman image exists "$AGENT_IMAGE"; then
    for alt in "$AGENT_IMAGE_LEGACY" "$AGENT_IMAGE_LEGACY2"; do
      if podman image exists "$alt"; then podman tag "$alt" "$AGENT_IMAGE"; break; fi
    done
  fi
fi

if [[ "$AIRGAP" == "true" ]]; then
  # EPR: upstream Elastic distribution image (no Iron Bank equivalent confirmed).
  # Prefer a local tarball for true airgap.
  if [[ -f "$IMAGE_DIR/package-registry-${STACK_VERSION}.tar.gz" ]]; then
    load_or_pull "$EPR_IMAGE" "$IMAGE_DIR/package-registry-${STACK_VERSION}.tar.gz"
  elif podman image exists "$EPR_IMAGE"; then
    log "Image present: $EPR_IMAGE"
  else
    log "Pulling $EPR_IMAGE (upstream; not Iron Bank) ..."
    podman pull "$EPR_IMAGE" || die "Missing EPR image. Provide $IMAGE_DIR/package-registry-${STACK_VERSION}.tar.gz for airgap installs."
  fi

  # Artifacts web server: Iron Bank nginx preferred.
  if [[ -f "$IMAGE_DIR/nginx-$(basename "${NGINX_IMAGE##*:}").tar.gz" ]]; then
    load_or_pull "$NGINX_IMAGE" "$IMAGE_DIR/nginx-$(basename "${NGINX_IMAGE##*:}").tar.gz"
  elif [[ -f "$IMAGE_DIR/nginx.tar.gz" ]]; then
    load_or_pull "$NGINX_IMAGE" "$IMAGE_DIR/nginx.tar.gz"
  else
    load_or_pull "$NGINX_IMAGE" "$IMAGE_DIR/nginx-${NGINX_IMAGE##*:}.tar.gz"
  fi
fi

if [[ "$WITH_NPM" == "true" ]]; then
  log "NOTE: pulling/loading Nginx Proxy Manager (NOT Iron Bank / NOT FIPS)."
  if [[ -f "$IMAGE_DIR/nginx-proxy-manager.tar.gz" ]]; then
    load_or_pull "$NPM_IMAGE" "$IMAGE_DIR/nginx-proxy-manager.tar.gz"
  else
    load_or_pull "$NPM_IMAGE" "$IMAGE_DIR/nginx-proxy-manager.tar.gz"
  fi
fi

# ---------- .env (preserve existing secrets) ----------
if [[ -f "$STACK_DIR/.env" ]]; then
  log "Preserving existing $STACK_DIR/.env"
  # shellcheck disable=SC1090
  set -a; source "$STACK_DIR/.env"; set +a
else
  log "Generating new $STACK_DIR/.env"
fi
# User-supplied password overrides generated/preserved value
if [[ -n "${USER_ELASTIC_PASSWORD:-}" ]]; then
  ELASTIC_PASSWORD="$USER_ELASTIC_PASSWORD"
fi
# Ensure all secrets exist
[[ -n "${ELASTIC_PASSWORD:-}" ]] || ELASTIC_PASSWORD=$(openssl rand -base64 24 | tr -dc A-Za-z0-9 | head -c 24)
[[ -n "${KIBANA_SYSTEM_PASSWORD:-}" ]] || KIBANA_SYSTEM_PASSWORD=$(openssl rand -base64 24 | tr -dc A-Za-z0-9 | head -c 24)
[[ -n "${ENCRYPTION_KEY:-}" ]] || ENCRYPTION_KEY=$(openssl rand -base64 48 | tr -dc A-Za-z0-9 | head -c 32)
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
AGENT_IMAGE=${AGENT_IMAGE}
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
cat > "$STACK_DIR/artifacts/nginx/artifacts.conf" <<'NGINX'
map $sent_http_etag $elastic_etag {
  "~(.*)-(.*)" "$1$2";
}
server {
  listen 8080;
  server_name _;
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
chmod 644 "$STACK_DIR/artifacts/nginx/artifacts.conf"

# ---------- compose ----------
cat > "$STACK_DIR/compose.yaml" <<'YAML'
services:
  setup:
    image: docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}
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
        if [ ! -f config/certs/es01/es01.crt ]; then
          echo "Generating node certificates...";
          cat > config/certs/instances.yml <<INNEREOF
      instances:
        - name: es01
          dns: [es01, localhost, ${HOST_NAME}]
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

  es01:
    image: docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}
    container_name: es01
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    mem_limit: 24g
    cpus: "8.0"
    logging:
      driver: journald
      options:
        tag: "elastic-es01"
    volumes:
      - /opt/elastic-stack/certs:/usr/share/elasticsearch/config/certs:z
      - /opt/elastic-stack/esdata:/usr/share/elasticsearch/data:Z
    ports: ["9200:9200"]
    environment:
      - node.name=es01
      - cluster.name=elastic-stack
      - discovery.type=single-node
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
      - bootstrap.memory_lock=true
      - ES_JAVA_OPTS=-Xms12g -Xmx12g
      - xpack.security.enabled=true
      - xpack.security.fips_mode.enabled=true
      - xpack.security.autoconfiguration.enabled=false
      - xpack.security.audit.enabled=true
      - xpack.security.audit.logfile.events.include=access_denied,access_granted,anonymous_access_denied,authentication_failed,connection_denied,tampered_request,run_as_denied,run_as_granted
      - xpack.security.http.ssl.enabled=true
      - xpack.security.http.ssl.key=certs/es01/es01.key
      - xpack.security.http.ssl.certificate=certs/es01/es01.crt
      - xpack.security.http.ssl.certificate_authorities=certs/ca/ca.crt
      - xpack.security.http.ssl.supported_protocols=TLSv1.3,TLSv1.2
      - xpack.security.http.ssl.cipher_suites=TLS_AES_256_GCM_SHA384,TLS_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
      - xpack.security.transport.ssl.enabled=true
      - xpack.security.transport.ssl.verification_mode=certificate
      - xpack.security.transport.ssl.key=certs/es01/es01.key
      - xpack.security.transport.ssl.certificate=certs/es01/es01.crt
      - xpack.security.transport.ssl.certificate_authorities=certs/ca/ca.crt
      - xpack.security.transport.ssl.supported_protocols=TLSv1.3,TLSv1.2
    ulimits:
      memlock: {soft: -1, hard: -1}
    healthcheck:
      test: ["CMD-SHELL", "curl -s --cacert config/certs/ca/ca.crt https://localhost:9200 | grep -q 'missing authentication credentials'"]
      interval: 10s
      timeout: 10s
      retries: 60
    networks: [elastic]

  kibana:
    image: docker.elastic.co/kibana/kibana:${STACK_VERSION}
    container_name: kibana
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    mem_limit: 8g
    cpus: "8.0"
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
      - ELASTICSEARCH_HOSTS=https://${HOST_NAME}:9200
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
      - XPACK_FLEET_ISAIRGAPPED=${AIRGAP:-false}
      - XPACK_FLEET_REGISTRYURL=${EPR_URL:-}
    healthcheck:
      test: ["CMD-SHELL", "curl -s -k https://localhost:5601/api/status | grep -q '\"level\":\"available\"'"]
      interval: 10s
      timeout: 10s
      retries: 60
    networks: [elastic]

  fleet-server:
    image: ${AGENT_IMAGE}
    container_name: fleet-server
    user: "0"
    security_opt:
      - no-new-privileges:true
    mem_limit: 8g
    cpus: "8.0"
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
      - FLEET_SERVER_ELASTICSEARCH_HOST=https://${HOST_NAME}:9200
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
      - ELASTICSEARCH_HOST=https://${HOST_NAME}:9200
      - ELASTICSEARCH_CA=/usr/share/elastic-agent/certs/ca/ca.crt
    networks: [elastic]
YAML

# Append airgap services when requested (EPR + artifact web server).
if [[ "${AIRGAP}" == "true" ]]; then
  cat >> "$STACK_DIR/compose.yaml" <<'YAML'

  # Local Elastic Package Registry (airgap). Version must match the stack.
  # Upstream image: docker.elastic.co/package-registry/distribution:${STACK_VERSION}
  # (No Iron Bank EPR image was available at time of writing; swap EPR_IMAGE if one exists.)
  package-registry:
    image: ${EPR_IMAGE}
    container_name: elastic-package-registry
    security_opt:
      - no-new-privileges:true
    mem_limit: 1g
    cpus: "1.0"
    logging:
      driver: journald
      options:
        tag: "elastic-epr"
    # no host port publish; Kibana reaches this via http://package-registry:8080 on the docker network
    healthcheck:
      test: ["CMD-SHELL", "curl -sf http://localhost:8080/health >/dev/null || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 30
    networks: [elastic]

  # Static artifact server (Iron Bank nginx) for agent binaries and Elastic Defend artifacts.
  # Populate ./artifacts/downloads and ./artifacts/endpoint-artifacts using airgap/mirror-artifacts.sh.
  artifacts-web:
    image: ${NGINX_IMAGE}
    container_name: elastic-artifacts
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
      - /opt/elastic-stack/artifacts/nginx/artifacts.conf:/etc/nginx/conf.d/default.conf:ro,z
    ports: ["${ARTIFACTS_PORT:-9080}:8080"]
    healthcheck:
      test: ["CMD-SHELL", "curl -sf http://localhost:8080/health >/dev/null || exit 1"]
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
set -a; source .env; [ -f .fleet-token ] && source .fleet-token; set +a
COMPOSE="podman-compose -f compose.yaml"
CURL_CA=(curl -sS --cacert /opt/elastic-stack/certs/ca/ca.crt)

# Ensure each service cert is a fullchain (leaf + CA), whether self-signed or
# externally supplied. Runs on the host (openssl/awk available); podman-compose
# mangles $(...) inside compose commands, so this cannot live in the container.
normalize_certs() {
  local base="$STACK_DIR/certs"
  [ -f "$base/ca/ca.crt" ] || { echo "ERROR: missing $base/ca/ca.crt" >&2; return 1; }
  for svc in es01 kibana fleet-server; do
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
  chmod 750 "$base" "$base/ca" "$base/es01" "$base/kibana" "$base/fleet-server"
  chmod 640 "$base"/ca/* "$base"/es01/* "$base"/kibana/* "$base"/fleet-server/* 2>/dev/null || true
  echo "TLS certificates ready."
}

wait_es() {
  echo "Waiting for Elasticsearch..."
  for i in $(seq 1 150); do
    if "${CURL_CA[@]}" https://localhost:9200 2>/dev/null | grep -q 'missing authentication credentials'; then
      echo "Elasticsearch is up."; return 0; fi
    sleep 5
  done
  echo "ERROR: Elasticsearch not ready" >&2; podman logs --tail 100 es01 >&2 || true; return 1
}
wait_kibana() {
  echo "Waiting for Kibana..."
  for i in $(seq 1 180); do
    s=$("${CURL_CA[@]}" https://localhost:5601/api/status 2>/dev/null || true)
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

    # Bring up airgap support services if present in compose
    if [ "${AIRGAP:-false}" = "true" ]; then
      $COMPOSE up -d package-registry artifacts-web || true
      echo "Waiting for package-registry..."
      for i in $(seq 1 60); do
        if curl -sf http://localhost:${EPR_PORT:-8081}/health >/dev/null 2>&1; then echo "Package registry is up."; break; fi
        sleep 2
      done
      echo "Waiting for artifacts web server..."
      for i in $(seq 1 30); do
        if curl -sf http://localhost:${ARTIFACTS_PORT:-9080}/health >/dev/null 2>&1; then echo "Artifacts web server is up."; break; fi
        sleep 2
      done
    fi
    # Optional NPM (if service exists in compose)
    if $COMPOSE config --services 2>/dev/null | grep -qx npm; then
      $COMPOSE up -d npm || true
    fi

    $COMPOSE up -d es01; wait_es

    echo "Setting kibana_system password..."
    printf '%s\n%s\n' "$KIBANA_SYSTEM_PASSWORD" "$KIBANA_SYSTEM_PASSWORD" | \
      podman exec -i es01 bin/elasticsearch-reset-password --url https://localhost:9200 -u kibana_system -b -i >/dev/null || true

    $COMPOSE up -d kibana; wait_kibana

    echo "Configuring Fleet..."
    KBN=https://localhost:5601
    AUTH="elastic:${ELASTIC_PASSWORD}"
    fleet_api() { # method url outfile jsondata
      local method="$1" url="$2" out="$3" data="$4" i code
      for i in $(seq 1 30); do
        code=$("${CURL_CA[@]}" -o "$out" -w '%{http_code}' -u "$AUTH" -H 'kbn-xsrf: true' -H 'Content-Type: application/json' -X "$method" "$url" -d "$data" 2>/dev/null || echo 000)
        case "$code" in 200|201|202|204|409) return 0 ;; esac
        sleep 5
      done
      echo "WARN: Fleet API $method $url failed (HTTP $code); see $out" >&2
      return 0
    }
    fleet_api POST "$KBN/api/fleet/setup" /tmp/fleet-setup.json '{}'
    # Trust our CA in the default Fleet output (needed for agent monitoring over HTTPS)
    FP=$(openssl x509 -fingerprint -sha256 -noout -in /opt/elastic-stack/certs/ca/ca.crt | sed 's/.*=//;s/://g' | tr 'A-F' 'a-f')
    fleet_api PUT "$KBN/api/fleet/outputs/fleet-default-output" /tmp/fleet-output.json "{\"name\":\"default\",\"type\":\"elasticsearch\",\"hosts\":[\"https://${HOST_NAME}:9200\"],\"is_default\":true,\"is_default_monitoring\":true,\"ca_trusted_fingerprint\":\"$FP\"}"
    fleet_api POST "$KBN/api/fleet/agent_policies?sys_monitoring=true" /tmp/fleet-policy.json '{"id":"fleet-server-policy","name":"Fleet Server policy","namespace":"default","monitoring_enabled":["logs","metrics"],"has_fleet_server":true}'
    fleet_api POST "$KBN/api/fleet/service_tokens" /tmp/fleet-token.json '{}'
    TOKEN=$(python3 -c 'import json; d=json.load(open("/tmp/fleet-token.json")); print(d.get("value",""))' 2>/dev/null || true)
    if [ -n "$TOKEN" ]; then
      printf 'FLEET_SERVER_SERVICE_TOKEN=%s\n' "$TOKEN" > "$STACK_DIR/.fleet-token"
      chmod 600 "$STACK_DIR/.fleet-token"
      export FLEET_SERVER_SERVICE_TOKEN="$TOKEN"
      echo "Fleet service token created."
    fi

    # Configure local agent binary download source for airgap (serves /downloads/ from artifacts-web)
    if [ "${AIRGAP:-false}" = "true" ]; then
      ARTIFACTS_BASE_URL="http://${HOST_NAME}:${ARTIFACTS_PORT:-9080}/downloads/"
      echo "Configuring Fleet agent binary download source -> ${ARTIFACTS_BASE_URL}"
      # Create (or update) a download source pointing at the local artifact mirror.
      fleet_api POST "$KBN/api/fleet/agent_download_sources" /tmp/fleet-dl.json "{\"item\":{\"id\":\"local-airgap\",\"name\":\"Local Airgap Artifacts\",\"host\":\"${ARTIFACTS_BASE_URL}\",\"is_default\":true}}" || true
      fleet_api PUT  "$KBN/api/fleet/agent_download_sources/local-airgap" /tmp/fleet-dl2.json "{\"item\":{\"name\":\"Local Airgap Artifacts\",\"host\":\"${ARTIFACTS_BASE_URL}\",\"is_default\":true}}" || true
      # Also ensure default output points at our ES (idempotent)
      fleet_api PUT "$KBN/api/fleet/outputs/fleet-default-output" /tmp/fleet-output2.json "{\"name\":\"default\",\"type\":\"elasticsearch\",\"hosts\":[\"https://${HOST_NAME}:9200\"],\"is_default\":true,\"is_default_monitoring\":true,\"ca_trusted_fingerprint\":\"$FP\"}"
      echo "Fleet agent download source configured (local-airgap)."
      echo "NOTE: Populate ${STACK_DIR}/artifacts/downloads/ and ${STACK_DIR}/artifacts/endpoint-artifacts/ using airgap/mirror-artifacts.sh on a connected machine."
      echo "NOTE: For Elastic Defend, set each policy's advanced artifact base URL to http://${HOST_NAME}:${ARTIFACTS_PORT:-9080}/endpoint-artifacts/ (per OS) in the integration policy."
    fi

    $COMPOSE up -d fleet-server
    echo "Waiting for Fleet Server..."
    for i in $(seq 1 150); do
      s=$(curl -sk https://localhost:8220/api/status 2>/dev/null || true)
      if echo "$s" | grep -q 'HEALTHY'; then echo "Fleet Server healthy."; echo "$s"; break; fi
      sleep 5
    done

    # Apply license if staged (idempotent). Safe to re-run.
    if [ -f "$STACK_DIR/license.json" ]; then
      echo "Applying Elastic license from $STACK_DIR/license.json ..."
      LIC_HTTP=$(curl -sS --cacert /opt/elastic-stack/certs/ca/ca.crt -o /tmp/license-apply.json -w '%{http_code}' \
        -u "elastic:${ELASTIC_PASSWORD}" -X PUT "https://localhost:9200/_license?acknowledge=true" \
        -H 'Content-Type: application/json' --data-binary @"$STACK_DIR/license.json" 2>/dev/null || echo 000)
      if [ "$LIC_HTTP" = "200" ]; then
        echo "License applied."
        curl -sS --cacert /opt/elastic-stack/certs/ca/ca.crt -u "elastic:${ELASTIC_PASSWORD}" "https://localhost:9200/_license" 2>/dev/null \
          | python3 -c "import sys,json; d=json.load(sys.stdin)['license']; print('  type={} status={} expiry={}'.format(d.get('type'),d.get('status'),d.get('expiry_date_in_millis')))" 2>/dev/null || true
      else
        echo "WARN: License apply failed (HTTP $LIC_HTTP); see /tmp/license-apply.json" >&2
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
chmod 700 "$STACK_DIR/start-stack.sh"

# ---------- systemd ----------
cat > /etc/systemd/system/elastic-stack.service <<EOF
[Unit]
Description=Elastic Stack (Elasticsearch, Kibana, Fleet Server) via Podman
Wants=network-online.target fapolicyd.service
After=network-online.target fapolicyd.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${STACK_DIR}
ExecStart=${STACK_DIR}/start-stack.sh up
ExecStop=/usr/bin/podman-compose -f ${STACK_DIR}/compose.yaml down
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable elastic-stack.service >/dev/null

log "Starting Elastic Stack..."
"$STACK_DIR/start-stack.sh" up

log "Installation complete."
echo "  Kibana: https://${HOST_NAME}:5601"
echo "  User:   elastic"
echo "  Pass:   ${ELASTIC_PASSWORD}  (stored in ${STACK_DIR}/.env)"
echo "  CA:     ${STACK_DIR}/certs/ca/ca.crt"
echo "  Images: ${IMAGE_DIR} (for airgap: podman save | gzip)"
echo "  Docs:   /root/README-elastic-stack.md"
