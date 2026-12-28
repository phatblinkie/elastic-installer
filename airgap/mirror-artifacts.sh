#!/bin/bash
set -euo pipefail

# Mirror Elastic artifacts for AIRGAPPED Fleet/Elastic Defend.
# Run this on a CONNECTED machine, then copy the output directory to the
# airgapped host at /opt/elastic-stack/artifacts/ (or the --artifacts-dir used by the installer).
#
# It downloads:
#   1) Elastic Agent / beats / fleet-server / endpoint-security binaries
#      from https://artifacts.elastic.co/downloads/  (for Fleet agent download source)
#   2) Elastic Defend endpoint protection artifacts (manifest + global artifacts)
#      from https://artifacts.security.elastic.co/  (for Elastic Defend integration policy)
#
# Usage:
#   STACK_VERSION=9.5.6 DOWNLOAD_BASE_DIR=./artifacts ./airgap/mirror-artifacts.sh
#   # then copy ./artifacts/{downloads,endpoint-artifacts} to the airgapped host

STACK_VERSION="${STACK_VERSION:-9.5.6}"
ENDPOINT_VERSION="${ENDPOINT_VERSION:-$STACK_VERSION}"
DOWNLOAD_BASE_DIR="${DOWNLOAD_BASE_DIR:-./artifacts}"
ARTIFACT_DOWNLOADS_BASE_URL="${ARTIFACT_DOWNLOADS_BASE_URL:-https://artifacts.elastic.co/downloads}"
ENDPOINT_ARTIFACTS_BASE_URL="${ENDPOINT_ARTIFACTS_BASE_URL:-https://artifacts.security.elastic.co}"

# Platforms/arches to mirror. Adjust to match your enrolled endpoints.
# Default matches: RHEL9 x86_64 + mixed Windows x86_64.
OS_LIST="${OS_LIST:-linux windows}"
LINUX_ARCHES="${LINUX_ARCHES:-x86_64}"
WINDOWS_ARCHES="${WINDOWS_ARCHES:-x86_64}"

# Packages to mirror. endpoint-dev/endpoint-security is required for Elastic Defend.
COMMON_PACKAGE_PREFIXES="${COMMON_PACKAGE_PREFIXES:-beats/elastic-agent/elastic-agent beats/filebeat/filebeat beats/metricbeat/metricbeat beats/osquerybeat/osquerybeat beats/packetbeat/packetbeat beats/heartbeat/heartbeat beats/auditbeat/auditbeat fleet-server/fleet-server endpoint-dev/endpoint-security}"
WIN_ONLY_PACKAGE_PREFIXES="${WIN_ONLY_PACKAGE_PREFIXES:-beats/winlogbeat/winlogbeat}"
RPM_PACKAGES="${RPM_PACKAGES:-beats/elastic-agent/elastic-agent}"
DEB_PACKAGES="${DEB_PACKAGES:-beats/elastic-agent/elastic-agent}"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

download() {
  local url="$1" dest="$2"
  mkdir -p "$(dirname "$dest")"
  if [[ -f "$dest" ]]; then echo "  exists: $dest"; return 0; fi
  echo "  get: $url"
  curl -fL --retry 3 --retry-delay 2 -o "$dest" "$url"
}

download_packages() {
  local url_suffix="$1"; shift
  local prefixes=("$@")
  for prefix in "${prefixes[@]}"; do
    for ext in "" ".sha512" ".asc"; do
      local rel="${prefix}-${url_suffix}${ext}"
      download "${ARTIFACT_DOWNLOADS_BASE_URL}/${rel}" "${DOWNLOAD_BASE_DIR}/downloads/${rel}"
    done
  done
}

log "Mirroring agent/binary artifacts for stack ${STACK_VERSION} -> ${DOWNLOAD_BASE_DIR}/downloads"
for os in $OS_LIST; do
  case "$os" in
    linux)
      for arch in $LINUX_ARCHES; do
        download_packages "${STACK_VERSION}-linux-${arch}.tar.gz" $COMMON_PACKAGE_PREFIXES
        download_packages "${STACK_VERSION}-${arch}.rpm" $RPM_PACKAGES
        download_packages "${STACK_VERSION}-amd64.deb" $DEB_PACKAGES
      done
      ;;
    windows)
      for arch in $WINDOWS_ARCHES; do
        download_packages "${STACK_VERSION}-windows-${arch}.zip" $COMMON_PACKAGE_PREFIXES $WIN_ONLY_PACKAGE_PREFIXES
      done
      ;;
  esac
done

log "Mirroring Elastic Defend endpoint artifacts for endpoint ${ENDPOINT_VERSION} -> ${DOWNLOAD_BASE_DIR}/endpoint-artifacts"
# Manifest
manifest_rel="downloads/endpoint/manifest/artifacts-${ENDPOINT_VERSION}.zip"
download "${ENDPOINT_ARTIFACTS_BASE_URL}/${manifest_rel}" "${DOWNLOAD_BASE_DIR}/endpoint-artifacts/${manifest_rel}"

# All artifacts referenced by the manifest (relative_url starts with /downloads/...)
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
# zcat/gzip -dc are both fine; busybox zcat also works
if command -v zcat >/dev/null 2>&1; then zcat -q "${DOWNLOAD_BASE_DIR}/endpoint-artifacts/${manifest_rel}" > "$tmpdir/manifest.json"; else gzip -dc "${DOWNLOAD_BASE_DIR}/endpoint-artifacts/${manifest_rel}" > "$tmpdir/manifest.json"; fi
python3 - "$tmpdir/manifest.json" > "$tmpdir/urls.txt" <<'PY'
import json,sys
m=json.load(open(sys.argv[1]))
# manifest layout varies; handle both 'artifacts' map and 'entries' style
arts=m.get('artifacts',{})
if isinstance(arts, dict):
    for v in arts.values():
        u=v.get('relative_url') or v.get('url')
        if u: print(u.lstrip('/'))
elif isinstance(arts, list):
    for v in arts:
        u=v.get('relative_url') or v.get('url')
        if u: print(u.lstrip('/'))
PY
while IFS= read -r rel; do
  [[ -n "$rel" ]] || continue
  download "${ENDPOINT_ARTIFACTS_BASE_URL}/${rel}" "${DOWNLOAD_BASE_DIR}/endpoint-artifacts/${rel}"
done < "$tmpdir/urls.txt"

log "Done."
echo "Copy to airgapped host:"
echo "  rsync -av ${DOWNLOAD_BASE_DIR}/downloads/           <host>:/opt/elastic-stack/artifacts/downloads/"
echo "  rsync -av ${DOWNLOAD_BASE_DIR}/endpoint-artifacts/  <host>:/opt/elastic-stack/artifacts/endpoint-artifacts/"
echo
echo "Fleet agent binary download source (Kibana > Fleet > Settings > Agent Binary Download):"
echo "  http://<HOST>:${ARTIFACTS_PORT:-9080}/downloads/"
echo "Elastic Defend policy advanced settings (per OS):"
echo "  linux.advanced.artifacts.global.base_url:   http://<HOST>:${ARTIFACTS_PORT:-9080}/endpoint-artifacts"
echo "  mac.advanced.artifacts.global.base_url:     http://<HOST>:${ARTIFACTS_PORT:-9080}/endpoint-artifacts"
echo "  windows.advanced.artifacts.global.base_url: http://<HOST>:${ARTIFACTS_PORT:-9080}/endpoint-artifacts"
