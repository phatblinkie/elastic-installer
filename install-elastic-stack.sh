#!/bin/bash
set -euo pipefail
INSTALLER_VERSION="1.0.6"

STACK_VERSION="${STACK_VERSION:-9.5.6}"
STACK_DIR="${STACK_DIR:-/opt/elastic-stack}"
RPM_DIR="${RPM_DIR:-/root/rpms}"
IMAGE_DIR="${IMAGE_DIR:-/root/container-images}"
ES_IMAGE="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"
KIBANA_IMAGE="docker.elastic.co/kibana/kibana:${STACK_VERSION}"
AGENT_IMAGE="docker.elastic.co/elastic-agent/elastic-agent:${STACK_VERSION}"
AGENT_IMAGE_FALLBACK="docker.elastic.co/beats/elastic-agent:${STACK_VERSION}"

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
    --version) STACK_VERSION="$2"; ES_IMAGE="docker.elastic.co/elasticsearch/elasticsearch:${STACK_VERSION}"; KIBANA_IMAGE="docker.elastic.co/kibana/kibana:${STACK_VERSION}"; AGENT_IMAGE="docker.elastic.co/elastic-agent/elastic-agent:${STACK_VERSION}"; AGENT_IMAGE_FALLBACK="docker.elastic.co/beats/elastic-agent:${STACK_VERSION}"; shift 2 ;;
    --image-dir) IMAGE_DIR="$2"; shift 2 ;;
    --rpm-dir) RPM_DIR="$2"; shift 2 ;;
    --certs-dir) CERTS_DIR="$2"; shift 2 ;;
    --ca-cert) EXTERNAL_CA="$2"; shift 2 ;;
    --es-cert) EXTERNAL_ES_CERT="$2"; shift 2 ;;
    --es-key) EXTERNAL_ES_KEY="$2"; shift 2 ;;
    --kibana-cert) EXTERNAL_KIBANA_CERT="$2"; shift 2 ;;
    --kibana-key) EXTERNAL_KIBANA_KEY="$2"; shift 2 ;;
    --fleet-cert) EXTERNAL_FLEET_CERT="$2"; shift 2 ;;
    --fleet-key) EXTERNAL_FLEET_KEY="$2"; shift 2 ;;
    -h|--help) sed -n '1,30p' "$0"; exit 0 ;;
    *) die "Unknown arg: $1" ;;
  esac
done

if [[ "$MODE" == "down" ]]; then cd "$STACK_DIR" && podman-compose -f compose.yaml down; exit 0; fi
if [[ "$MODE" == "status" ]]; then cd "$STACK_DIR" && podman-compose -f compose.yaml ps; exit 0; fi
if [[ "$MODE" == "up" ]]; then exec "$STACK_DIR/start-stack.sh" up; fi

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
load_or_pull() {
  local image="$1" tar="$2"
  if podman image exists "$image"; then log "Image present: $image"; return 0; fi
  if [[ -f "$tar" ]]; then
    log "Loading $image from $tar ..."
    gunzip -c "$tar" | podman load
  else
    log "Pulling $image ..."
    podman pull "$image"
  fi
}
load_or_pull "$ES_IMAGE" "$IMAGE_DIR/elasticsearch-${STACK_VERSION}.tar.gz"
load_or_pull "$KIBANA_IMAGE" "$IMAGE_DIR/kibana-${STACK_VERSION}.tar.gz"
if [[ -f "$IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz" ]]; then
  load_or_pull "$AGENT_IMAGE" "$IMAGE_DIR/elastic-agent-${STACK_VERSION}.tar.gz"
elif [[ -f "$IMAGE_DIR/beats-elastic-agent-${STACK_VERSION}.tar.gz" ]]; then
  load_or_pull "$AGENT_IMAGE_FALLBACK" "$IMAGE_DIR/beats-elastic-agent-${STACK_VERSION}.tar.gz"
  AGENT_IMAGE="$AGENT_IMAGE_FALLBACK"
else
  if ! podman image exists "$AGENT_IMAGE"; then
    podman pull "$AGENT_IMAGE" || { log "Falling back to $AGENT_IMAGE_FALLBACK"; podman pull "$AGENT_IMAGE_FALLBACK"; AGENT_IMAGE="$AGENT_IMAGE_FALLBACK"; }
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
cat > "$STACK_DIR/.env" <<EOF
STACK_VERSION=${STACK_VERSION}
HOST_IP=${HOST_IP}
HOST_NAME=${HOST_NAME}
ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
KIBANA_SYSTEM_PASSWORD=${KIBANA_SYSTEM_PASSWORD}
ENCRYPTION_KEY=${ENCRYPTION_KEY}
AGENT_IMAGE=${AGENT_IMAGE}
EOF
chmod 600 "$STACK_DIR/.env"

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

networks:
  elastic:
    driver: bridge
YAML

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

    $COMPOSE up -d fleet-server
    echo "Waiting for Fleet Server..."
    for i in $(seq 1 150); do
      s=$(curl -sk https://localhost:8220/api/status 2>/dev/null || true)
      if echo "$s" | grep -q 'HEALTHY'; then echo "Fleet Server healthy."; echo "$s"; break; fi
      sleep 5
    done
    $COMPOSE ps
    ;;
  down) $COMPOSE down ;;
  status) $COMPOSE ps ;;
  *) echo "Usage: $0 {up|down|status}"; exit 1 ;;
esac
SCRIPT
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
