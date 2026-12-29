#!/bin/bash
set -euo pipefail

# Use a temp dir with enough space for podman load/save operations.
export TMPDIR="${TMPDIR:-/opt/.tmp}"
mkdir -p "$TMPDIR"

# Pull/save Elastic Stack images for airgapped install.
# - ES/Kibana/Agent: Iron Bank (registry1.dso.mil) -- requires login.
# - Package Registry (EPR): upstream docker.elastic.co (no Iron Bank image confirmed).
# - Nginx (artifact web server): Iron Bank.
# - Nginx Proxy Manager (optional): upstream (NOT Iron Bank / NOT FIPS).

STACK_VERSION="${STACK_VERSION:-9.5.6}"
NGINX_TAG="${NGINX_TAG:-1.31.11}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-${SCRIPT_DIR}/container-images}"
mkdir -p "$OUT_DIR"

echo "== Elastic airgap image puller =="
echo "Stack version: ${STACK_VERSION}"
echo "Output dir:    ${OUT_DIR}"
echo

read -r -p "Pull Iron Bank images (ES/Kibana/Agent/nginx)? [Y/n]: " DO_IB
DO_IB=${DO_IB:-Y}
if [[ "$DO_IB" =~ ^[Yy]$ ]]; then
  echo "Logging into registry1.dso.mil (Iron Bank)..."
  read -r -p "Registry username: " REGISTRY_USERNAME
  read -r -s -p "Registry password: " REGISTRY_PASSWORD
  echo
  printf "%s\n" "$REGISTRY_PASSWORD" | podman login --username "$REGISTRY_USERNAME" --password-stdin registry1.dso.mil
  unset REGISTRY_PASSWORD

  for img in \
    "registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${STACK_VERSION}" \
    "registry1.dso.mil/ironbank/elastic/kibana/kibana:${STACK_VERSION}" \
    "registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${STACK_VERSION}" \
    "registry1.dso.mil/ironbank/opensource/nginx/nginx:${NGINX_TAG}"; do
    echo "Pulling $img ..."
    podman pull "$img"
  done

  echo "Saving Elastic images (Iron Bank names)..."
  podman save "registry1.dso.mil/ironbank/elastic/elasticsearch/elasticsearch:${STACK_VERSION}" | gzip > "${OUT_DIR}/elasticsearch-${STACK_VERSION}.tar.gz"
  podman save "registry1.dso.mil/ironbank/elastic/kibana/kibana:${STACK_VERSION}" | gzip > "${OUT_DIR}/kibana-${STACK_VERSION}.tar.gz"
  podman save "registry1.dso.mil/ironbank/elastic/beats/elastic-agent:${STACK_VERSION}" | gzip > "${OUT_DIR}/elastic-agent-${STACK_VERSION}.tar.gz"

  echo "Saving Iron Bank nginx..."
  podman save "registry1.dso.mil/ironbank/opensource/nginx/nginx:${NGINX_TAG}" | gzip > "${OUT_DIR}/nginx-${NGINX_TAG}.tar.gz"
fi

read -r -p "Pull upstream Elastic Package Registry (EPR) image? [Y/n]: " DO_EPR
DO_EPR=${DO_EPR:-Y}
if [[ "$DO_EPR" =~ ^[Yy]$ ]]; then
  EPR_IMAGE="docker.elastic.co/package-registry/distribution:${STACK_VERSION}-fips"
  echo "Pulling ${EPR_IMAGE} (upstream; no Iron Bank EPR confirmed)..."
  podman pull "$EPR_IMAGE"
  podman save "$EPR_IMAGE" | gzip > "${OUT_DIR}/package-registry-${STACK_VERSION}-fips.tar.gz"
fi

read -r -p "Pull Nginx Proxy Manager (NOT Iron Bank / NOT FIPS, optional)? [y/N]: " DO_NPM
DO_NPM=${DO_NPM:-N}
if [[ "$DO_NPM" =~ ^[Yy]$ ]]; then
  NPM_IMAGE="${NPM_IMAGE:-docker.io/jc21/nginx-proxy-manager:2.12.3}"
  echo "Pulling ${NPM_IMAGE} ..."
  podman pull "$NPM_IMAGE"
  podman save "$NPM_IMAGE" | gzip > "${OUT_DIR}/nginx-proxy-manager.tar.gz"
fi

echo
echo "Done. Images in ${OUT_DIR}:"
ls -lh "${OUT_DIR}"
