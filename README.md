# Elastic Stack (Elasticsearch + Kibana + Fleet Server) — Airgap Installer

Installer version: **v1.0.5**
Stack version: **9.5.6** (default, overridable)
Target OS: **RHEL 9 / Podman (rootful)**, works with **SELinux enforcing** and **fapolicyd active**.

The installer deploys a single-node stack with rootful Podman:

| Service | Container | Host port | Purpose |
|---|---|---|---|
| Elasticsearch | `es01` | 9200 | Data store |
| Kibana | `kibana` | 5601 | UI + Fleet management |
| Fleet Server | `fleet-server` | 8220 | Agent enrollment endpoint |

All runtime state lives under `/opt/elastic-stack`:

```
/opt/elastic-stack/
├── .env              # generated secrets (chmod 600)
├── .fleet-token      # Fleet service token (chmod 600)
├── certs/            # CA + service certs (fullchain)
├── compose.yaml
├── start-stack.sh
├── esdata/
├── kibanadata/
└── fleetdata/
```

---

## 1. Bundle contents

The tarball is built with full paths and is extracted from `/`:

```
root/install-elastic-stack.sh     # the installer
root/rpms/                        # RPMs for offline install (podman-compose + deps)
root/container-images/            # podman save | gzip archives for offline load
root/README-elastic-stack.md      # this file
```

Extract:

```bash
sudo tar -C / -xzf elastic-stack-airgap-9.5.6.tar.gz
sudo /root/install-elastic-stack.sh
```

---

## 2. Requirements

- RHEL 9.x, root/sudo, `podman` installed (rootful storage at `/var/lib/containers/storage`).
- `openssl` on the host (used for cert and fingerprint handling).
- The bundle's RPMs (installed automatically with `--disablerepo='*'`).
- Ports **5601/tcp**, **9200/tcp**, **8220/tcp** reachable from your clients (firewalld is opened automatically).
- For airgap installs: the three image archives under `root/container-images/` (or pre-loaded images).

The installer also configures:
- `vm.max_map_count=262144`
- fapolicyd allow rules for Podman/crun and container storage
- SELinux file contexts (`container_file_t`) for `/opt/elastic-stack`
- a systemd unit `elastic-stack.service` (enabled, `Type=oneshot`, `RemainAfterExit=yes`)

---

## 3. Quick start

```bash
sudo /root/install-elastic-stack.sh
```

You are prompted for:

1. **Elastic IP address** (default: first host IP)
2. **Elastic hostname/FQDN** (default: `hostname -f`) — used in all TLS SANs and external URLs
3. **`elastic` password** (hidden, confirm; leave blank to generate a random one)

The installer then:

1. Installs RPMs from `RPM_DIR` (offline) if present.
2. Configures fapolicyd, sysctl, firewalld, directories, SELinux contexts.
3. Loads images from `IMAGE_DIR` tar.gz files (or pulls if missing).
4. Creates/preserves `/opt/elastic-stack/.env`.
5. Generates or installs TLS certs.
6. Starts the stack in order: setup (certs) → ES → Kibana → Fleet bootstrap → Fleet Server.

When done it prints the Kibana URL, `elastic` password, CA path, and image directory.

### Re-running

Re-running the installer is safe:
- `/opt/elastic-stack/.env` is **preserved** unless you supply a new `elastic` password.
- Compose and start scripts are regenerated from the installer.
- Existing certs are reused unless you supply external certs.

### Options

```
--version <x.y.z>     Stack version (default 9.5.6)
--rpm-dir <dir>       RPM directory (default /root/rpms)
--image-dir <dir>     Image archive directory (default /root/container-images)
--certs-dir <dir>     Use externally supplied certificates (see TLS section)
--ca-cert <file>      External CA (single-file override)
--es-cert/--es-key    Elasticsearch cert/key
--kibana-cert/--kibana-key
--fleet-cert/--fleet-key
--up | --down | --status   Operate an existing install without reinstalling
-h | --help
```

---

## 4. TLS / SSL

Two modes are supported.

### 4.1 Self-signed (default)

When no external certs are supplied, the installer generates:

- a CA: `/opt/elastic-stack/certs/ca/ca.crt` (+ `ca.key`)
- service certs for `es01`, `kibana`, `fleet-server`

Certificate SANs include:

- service DNS names (`es01`, `kibana`, `fleet-server`, `localhost`)
- the configured **hostname/FQDN**
- the configured **IP**

Each service cert is normalized to a **fullchain** (leaf + CA) by `start-stack.sh` before ES
starts. Fleet's default output gets `ca_trusted_fingerprint` computed from the CA, so
agents enrolled through Fleet trust it automatically.

Kibana and Fleet Server connect to ES via the FQDN, using an internal
`extra_hosts` mapping (`FQDN -> HOST_IP`), so the certificate SAN only needs to match
the FQDN/IP.

**Agents** (remote machines) must trust the CA themselves — see section 6.

### 4.2 Externally supplied certificates

Use either a directory or individual files. Individual flags override directory entries.

```bash
sudo /root/install-elastic-stack.sh --certs-dir /root/external-certs
```

Expected layout:

```
external-certs/
├── ca/
│   └── ca.crt                                # trust anchor (may be a bundle)
├── es01/
│   ├── es01.crt
│   └── es01.key
├── kibana/
│   ├── kibana.crt
│   └── kibana.key
└── fleet-server/
    ├── fleet-server.crt
    └── fleet-server.key
```

or explicitly:

```bash
sudo /root/install-elastic-stack.sh \
  --ca-cert /root/certs/ca.crt \
  --es-cert /root/certs/es01.crt --es-key /root/certs/es01.key \
  --kibana-cert /root/certs/kibana.crt --kibana-key /root/certs/kibana.key \
  --fleet-cert /root/certs/fleet-server.crt --fleet-key /root/certs/fleet-server.key
```

Requirements and behavior:

- **PEM format**; keys must be **unencrypted**.
- The installer validates that each cert and key match (public-key hash) and dies on mismatch.
- SAN check: the installer warns if a cert's SAN does not include the configured FQDN or IP.
  Include **both** (`DNS:elastic.example.org`, `IP:192.168.10.218`) to avoid verification failures.
- Cert files may be **leaf-only** or **fullchain**:
  - leaf-only: the CA is appended automatically;
  - multi-cert: the supplied chain is kept as-is. If your CA is an intermediate, supply
    `leaf + intermediates` in the service cert (ordered), or put the full chain in `ca.crt`.
- The Fleet default output `ca_trusted_fingerprint` is computed from the supplied CA,
  so enrolled agents trust it.
- The setup container skips generation when `/opt/elastic-stack/certs/ca/ca.crt` and the
  service certs already exist.

---

## 5. Accessing the stack

After a successful install:

| What | Where |
|---|---|
| Kibana | `https://<HOST_NAME>:5601` |
| Elasticsearch | `https://<HOST_NAME>:9200` |
| Fleet Server | `https://<HOST_NAME>:8220` |
| CA | `/opt/elastic-stack/certs/ca/ca.crt` |
| Credentials | `/opt/elastic-stack/.env` (user `elastic`) |

```bash
sudo grep ELASTIC_PASSWORD /opt/elastic-stack/.env
sudo cat /opt/elastic-stack/certs/ca/ca.crt   # copy to clients/agents
```

Operations:

```bash
sudo /opt/elastic-stack/start-stack.sh up|down|status
# or
sudo /root/install-elastic-stack.sh --up|--down|--status
sudo systemctl status elastic-stack
sudo podman logs -f es01
sudo podman logs -f kibana
sudo podman logs -f fleet-server
```

---

## 6. Enrolling agents

1. In Kibana go to **Fleet → Agents → Add agent** and copy the enrollment token.
2. Point the agent at `https://<HOST_NAME>:8220`.
3. Give the agent the CA (`--certificate-authorities`) so it trusts the stack.

Windows (PowerShell, from the extracted agent directory):

```powershell
.\elastic-agent.exe install `
  --url=https://<HOST_NAME>:8220 `
  --enrollment-token=<TOKEN> `
  --certificate-authorities="C:\path\to\ca.crt"
```

Linux (from the extracted agent directory):

```bash
sudo ./elastic-agent install \
  --url=https://<HOST_NAME>:8220 \
  --enrollment-token=<TOKEN> \
  --certificate-authorities=/path/to/ca.crt
```

Notes:

- Remote clients must resolve `<HOST_NAME>` to this VM (split DNS or a hosts-file entry).
  If a client resolves the FQDN to a public IP, enrollment will fail — use a hosts entry
  or the LAN IP in the Fleet output until DNS is corrected.
- If an agent was partially installed, uninstall first:
  `.\elastic-agent.exe uninstall` (Windows) / `sudo elastic-agent uninstall` (Linux).
- The Fleet **default output** is `https://<HOST_NAME>:9200`. If you change the FQDN later,
  update **Fleet → Settings → Outputs → default** as well.

---

## 7. Airgap notes

- Images are loaded with `gunzip -c <tar.gz> | podman load`; if an image already exists it
  is not reloaded.
- To create archives on a connected host:

```bash
podman save docker.elastic.co/elasticsearch/elasticsearch:9.5.6 | gzip > elasticsearch-9.5.6.tar.gz
podman save docker.elastic.co/kibana/kibana:9.5.6 | gzip > kibana-9.5.6.tar.gz
podman save docker.elastic.co/elastic-agent/elastic-agent:9.5.6 | gzip > elastic-agent-9.5.6.tar.gz
```

- RPMs are installed with `dnf install -y --disablerepo='*' /root/rpms/*.rpm`.
- The installer does not need internet access when the image archives and RPMs are present.

---

## 8. Troubleshooting

**`es-setup` fails with unexpected EOF / syntax errors**
- You are using an old installer. Use v1.0.5+ from this bundle. Old versions embedded
  `$(...)` command substitution in the compose file, which `podman-compose` mangles.

**ES certificate errors / healthcheck failing**
- Cert files must be fullchains. `start-stack.sh` normalizes them automatically; if you
  changed certs manually, rerun `sudo /opt/elastic-stack/start-stack.sh up`.
- To fully regenerate self-signed certs:

```bash
sudo /opt/elastic-stack/start-stack.sh down
sudo rm -rf /opt/elastic-stack/certs/*
sudo /root/install-elastic-stack.sh
```

**Agent: `x509: certificate signed by unknown authority`**
- The agent does not trust your CA. Reinstall the agent with `--certificate-authorities`
  pointing at `/opt/elastic-stack/certs/ca/ca.crt` (copied to the client).

**Agent: `lookup es01: no such host`**
- The Fleet default output still points at `es01`. Set it to `https://<HOST_NAME>:9200`
  in **Fleet → Settings → Outputs → default**.

**Agent: `connect: connection refused`**
- The client resolved the FQDN to the wrong IP. Add a hosts entry/DNS record pointing at
  this VM, and make sure 8220/tcp is reachable.

**fapolicyd/SELinux**
- The installer writes `/etc/fapolicyd/rules.d/15-podman-containers.rules` and restarts
  fapolicyd, then sets `container_file_t` contexts on `/opt/elastic-stack`. Do not disable
  either service manually; report the specific denial if problems persist
  (`ausearch -m avc -ts recent`).

**Changing the `elastic` password later**
- Update it with the Elasticsearch password API, then edit `/opt/elastic-stack/.env`
  (and restart Kibana/Fleet) — or reinstall with a new password prompt. Keep
  `/opt/elastic-stack/.env` in sync, or Fleet bootstrap on next start will fail.

---

## 9. Security notes

- `.env` and `.fleet-token` are root-only (0600). Never share them.
- The default `elastic` password is generated randomly unless you supply one; store it safely.
- Kibana/ES/Fleet listen on all interfaces (ports 5601/9200/8220). Restrict them with
  firewalld or put a reverse proxy/access list in front if the host is network-exposed.

---

## 10. License (automated, offline)

The installer can apply an Elastic license automatically (no internet required).

```bash
# Apply a plaintext license file during install
sudo ./install-elastic-stack.sh --license /path/to/license.json

# Apply on an already-installed stack (no reinstall)
sudo ./install-elastic-stack.sh --apply-license /path/to/license.json

# Use an encrypted license (safe to keep in git) -- prompts for password
sudo ./install-elastic-stack.sh --apply-license-enc license/license.enc

# Non-interactive decrypt
sudo ./install-elastic-stack.sh --apply-license-enc license/license.enc --license-pass "$LICENSE_PASS"
```

Notes:
- The license JSON is the file downloaded from the Elastic license portal. It is applied with
  `PUT /_license?acknowledge=true` against the local ES using the CA in `/opt/elastic-stack/certs/ca/ca.crt`.
- During a full install the license is staged to `/opt/elastic-stack/license.json` (root-only, 0600)
  and re-applied automatically on `start-stack.sh up` (idempotent).
- **Do not commit plaintext licenses.** Use the encrypted bundle instead:

```bash
./airgap/encrypt-license.sh /path/to/license.json license/license.enc   # creates AES-256-CBC PBKDF2 bundle
```

`license/license.enc` is safe to commit; the plaintext `.json` is ignored by `.gitignore`.
The installer will auto-detect `license/license.enc` next to the script if no `--license*` arg is given.

---

## 11. Airgapped Elastic Defend (offline Fleet + endpoint protection)

For a fully airgapped deployment (no internet on the Elastic host or endpoints), the stack needs
three local pieces. The installer can wire them up on the same host:

1. **Local Elastic Package Registry (EPR)** — serves Fleet integration packages (incl. `endpoint`).
   - Image: `docker.elastic.co/package-registry/distribution:<STACK_VERSION>` (upstream; no Iron Bank
     EPR image was confirmed). Version must match the stack.
2. **Local artifact web server** — Iron Bank nginx serving mirrored agent binaries and Elastic Defend
   endpoint artifacts on port 9080 (configurable).
3. **Fleet/Kibana airgap config** — `xpack.fleet.isAirGapped: true` and `xpack.fleet.registryUrl` pointed
   at the local EPR; a Fleet agent binary download source pointing at the local artifact server.

### Prepare on a CONNECTED machine

```bash
# 1) Pull/save container images (ES/Kibana/Agent + Iron Bank nginx + upstream EPR)
STACK_VERSION=9.5.6 ./pull-ironbank-images.sh

# 2) Mirror agent binaries + Elastic Defend endpoint artifacts
STACK_VERSION=9.5.6 DOWNLOAD_BASE_DIR=./artifacts ./airgap/mirror-artifacts.sh
# mirrors linux x86_64 + windows x86_64 by default (see OS_LIST/LINUX_ARCHES/WINDOWS_ARCHES)
```

Copy `container-images/` and `artifacts/` to the airgapped host.

### Install (airgapped)

```bash
sudo ./install-elastic-stack.sh --airgap \
  --license-enc license/license.enc --license-pass "$LICENSE_PASS" \
  --artifacts-port 9080
```

This brings up `package-registry` (EPR) and `elastic-artifacts` (nginx) alongside ES/Kibana/Fleet,
sets Kibana to airgapped mode + local EPR, and configures a Fleet "Local Airgap Artifacts" agent
download source (`http://<HOST_NAME>:9080/downloads/`).

### Elastic Defend specifics

- Place mirrored agent binaries under `/opt/elastic-stack/artifacts/downloads/` (layout must match
  `artifacts.elastic.co/downloads/`).
- Place mirrored endpoint artifacts under `/opt/elastic-stack/artifacts/endpoint-artifacts/` (layout must
  match `artifacts.security.elastic.co/`, i.e. keep the `downloads/endpoint/...` paths). The nginx config
  sets a compatible `ETag` header (required or endpoints will not update artifacts).
- In the Elastic Defend integration policy (per OS), set the advanced artifact base URL to:
  - `linux.advanced.artifacts.global.base_url:   http://<HOST_NAME>:9080/endpoint-artifacts`
  - `windows.advanced.artifacts.global.base_url: http://<HOST_NAME>:9080/endpoint-artifacts`
  - `mac.advanced.artifacts.global.base_url:     http://<HOST_NAME>:9080/endpoint-artifacts`
- Refresh endpoint artifacts periodically on a connected machine and re-copy them (see
  `airgap/mirror-artifacts.sh`; based on Elastic's offline-endpoints docs).

### Image provenance / FIPS notes

- ES, Kibana, Elastic Agent, nginx: Iron Bank images (default).
- Package Registry (EPR): upstream `docker.elastic.co/package-registry/distribution:<ver>` (no IB image
  confirmed). FIPS EPR images (`-fips`) are available starting Elastic 9.6; 9.5.6 uses the standard image.
- Nginx Proxy Manager (`--with-npm`): **NOT Iron Bank, NOT FIPS**. Optional, off by default. Only enable
  where policy allows; it is intended to help manage TLS for non-Elastic sites on the same host.
- The host OS is expected to be FIPS-enabled with SELinux + fapolicyd enforcing (installer configures fapolicyd rules).
