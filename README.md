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
sudo /opt/elastic-installer/install-elastic-stack.sh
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
- SELinux file contexts (`container_file_t` on container data dirs, `var_t` on stack dir, `mnt_t` on mountpoint root, `bin_t` on `start-stack.sh` so systemd can execute it)
- a systemd unit `elastic-stack.service` (enabled, `Type=oneshot`, `RemainAfterExit=yes`)

---

## 3. Quick start

```bash
sudo /opt/elastic-installer/install-elastic-stack.sh
```

By default the installer stores podman images/container data + the Elastic stack on a secondary disk mounted at `/mnt/elastic` (`${DATA_MOUNT}/elastic-stack` and `${DATA_MOUNT}/containers/storage`). This avoids filling `/var`.
- If `/mnt/elastic` is **already mounted** (e.g. via `/etc/fstab` UUID), the backing physical disk is detected dynamically and the disk is **never re-partitioned or reformatted**.
- On first setup (not yet mounted), it auto-picks a non-OS secondary disk (`/dev/sdb`, `/dev/sdc`, …) — it does **not** blindly assume `/dev/sdb`, because device letters can swap across reboots — and explicitly **refuses any disk backing `/`, `/boot`, or `/boot/efi`** (including LVM/device-mapper ancestry).

Overrides (usually not needed): `--data-disk /dev/sdX`, `--data-mount /mnt/elastic`, `--skip-disk-setup`.

Prompts appear **only on an interactive TTY** (`</dev/null` / detached runs never block):

1. **Elastic IP address** (default: first host IP, or `HOST_IP` from existing `.env`)
2. **Elastic hostname/FQDN** (default: `hostname -f`, or `HOST_NAME` from existing `.env`) — used in all TLS SANs and external URLs
3. **`elastic` password** (hidden, confirm; default **`default_PASSWORD_8675309`**; leave blank to accept default)

Non-interactive runs use the defaults above (no prompt reads). Supply `--password <pw>` or `ELASTIC_PASSWORD` to override the default password everywhere.

The installer then:

1. (Optional) Sets up the secondary data disk and moves podman/stack data onto it.
2. Installs RPMs from `RPM_DIR` (offline) if present.
3. Configures fapolicyd, sysctl, firewalld, directories, SELinux contexts.
4. Loads images from `IMAGE_DIR` tar.gz files (or pulls if missing). Uses `TMPDIR_BASE` (default `${STACK_DIR}/tmp`) for large `podman load` temp files.
5. Writes `${STACK_DIR}/.env` (passwords default to `default_PASSWORD_8675309`; `ENCRYPTION_KEY` preserved across re-runs). ES heap is auto-sized from host RAM (`ES_HEAP` / `ES_MEM_LIMIT` in `.env`).
6. Generates or installs TLS certs.
7. Stages the license (auto-detects `peo-iews-*.json`, `license/license.json`, or decrypts `license/license.enc` using `LICENSE_PASS`, default `default_PASSWORD_8675309`) and starts the stack:
   airgap support services (EPR + artifacts nginx) → Elasticsearch (with FIPS bootstrap if needed) → Kibana → Fleet bootstrap → Fleet Server.
8. Writes `/root/README-elastic-stack.md` with endpoints, paths, credentials location, and operations commands.

### Elasticsearch FIPS + license bootstrap

`ES_FIPS` defaults to `true` (`--no-fips` to disable). Elasticsearch refuses FIPS mode under a BASIC license, which can otherwise block master election before a license can be applied via HTTP. When a staged license exists and ES logs show `FIPS mode cannot be used with a [BASIC] license`, `start-stack.sh` automatically:
1. Temporarily sets `ES_FIPS=false` and starts ES so it elects a master.
2. Applies the staged license (`PUT /_license?acknowledge=true`) and verifies a FIPS-capable type (`enterprise`/`platinum`/`trial`).
3. Restores `ES_FIPS=true`, recreates `es01`, and verifies master + license with FIPS enabled.

When done it prints the Kibana URL, `elastic` password, CA path, and image directory.

### Re-running

Re-running the installer is safe:
- `ENCRYPTION_KEY` and `HOST_IP`/`HOST_NAME` are reused from existing `.env` (on non-interactive runs); passwords default to `default_PASSWORD_8675309` and `start-stack.sh` reconciles ES's `elastic` and `kibana_system` passwords via REST to match `.env`.
- Compose and start scripts are regenerated from the installer (atomic overwrites; running scripts are not edited in place by the installer — deploy new installer versions via `mv`).
- Existing certs are reused unless you supply external certs.
- Disk/partition and `podman system migrate` steps are skipped when `/mnt/elastic` is already mounted and podman graphroot already points at `/mnt/elastic/containers/storage` (healthy containers are not stopped).
- Containers use `restart: unless-stopped`, and `elastic-stack.service` has `RequiresMountsFor` on the stack dir so systemd waits for `/mnt/elastic` after reboot.

### Options

```
--version <x.y.z>     Stack version (default 9.5.6)
--rpm-dir <dir>       RPM directory (default /opt/elastic-installer/rpms)
--image-dir <dir>     Image archive directory (default /opt/elastic-installer/container-images)
--stack-dir <dir>     Stack directory (default /mnt/elastic/elastic-stack when data mount is used, else /opt/elastic-stack)
--tmpdir <dir>        Temp dir for podman load/save (default ${STACK_DIR}/tmp)
--password <pw>       Password for elastic / kibana_system (default: default_PASSWORD_8675309)
--data-disk <dev>     Partition+format+mount a secondary disk (e.g. /dev/sdb) and use it for container/stack data
--data-mount <path>   Data mount point (default /mnt/elastic)
--setup-disk          Configure podman storage/migrate to an already-mounted data disk (no partition/format)
--skip-disk-setup     Skip disk/storage setup even if --data-disk is passed
--certs-dir <dir>     Use externally supplied certificates (see TLS section)
--ca-cert <file>      External CA (single-file override)
--es-cert/--es-key    Elasticsearch cert/key
--kibana-cert/--kibana-key
--fleet-cert/--fleet-key
--license <file>      Apply Elastic license JSON after install
--license-enc <file>  Apply encrypted license bundle (prompts for passphrase, or set LICENSE_PASS)
--license-pass <pw>   Passphrase for --license-enc (default: LICENSE_PASS env or default_PASSWORD_8675309)
--fips | --no-fips     Enable/disable Elasticsearch FIPS mode (default enabled; ES_FIPS in .env)
--apply-license <file>          Apply license to an existing install and exit
--apply-license-enc <file>      Apply encrypted license to an existing install and exit
--airgap | --no-airgap Force airgap mode on/off (default: auto-enabled when EPR image or tarball is present)
--artifacts-dir <dir> Mirrored artifacts dir for --airgap (default ${STACK_DIR}/artifacts)
--artifacts-port <n>  Artifact server port (default 9080)
--epr-image <img>     Local EPR image (default docker.elastic.co/package-registry/distribution:<version>)
--nginx-image <img>   Artifact server image (default Iron Bank nginx)
--with-npm            Also deploy Nginx Proxy Manager (NOT Iron Bank / NOT FIPS; off by default)
--up | --down | --status   Operate an existing install without reinstalling
-h | --help
```

### Secondary disk layout

Use this when `/var` is too small for container images/layers (the EPR image is large).

- `--data-disk /dev/sdX` partitions the disk (GPT + single XFS partition), formats it (label `elastic-data`), mounts it at `--data-mount` (default `/mnt/elastic`), and adds an `/etc/fstab` entry by UUID.
- Podman container storage is moved to `${DATA_MOUNT}/containers/storage` via `/etc/containers/storage.conf.d/99-elastic-storage.conf` (graphroot). Existing `/var/lib/containers/storage` is copied when the new location is empty.
- The Elastic stack is placed at `${DATA_MOUNT}/elastic-stack` (default `/mnt/elastic/elastic-stack`). An existing `/opt/elastic-stack` (or `/opt/elastic`) is migrated and replaced with a compatibility symlink.
- SELinux file contexts and the fapolicyd rule are updated for the new container storage path.
- **Safety:** the installer refuses to partition any OS/root disk (tracked through LVM/dm to whole physical disks) or a disk with mounted partitions. Device letters (`sda`/`sdb`) may change across reboots; an already-mounted `/mnt/elastic` is resolved from its mount source and never re-partitioned. Stops containers only when an actual storage migration is required (never on idempotent re-runs).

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
sudo /opt/elastic-installer/install-elastic-stack.sh --certs-dir /root/external-certs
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
sudo /opt/elastic-installer/install-elastic-stack.sh \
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
sudo /opt/elastic-installer/install-elastic-stack.sh --up|--down|--status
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

- RPMs are installed with `dnf install -y --disablerepo='*' /opt/elastic-installer/rpms/*.rpm`.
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
sudo /opt/elastic-installer/install-elastic-stack.sh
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
- The default `elastic` (and `kibana_system`) password is **`default_PASSWORD_8675309`** as requested for scripted/unattended calls. Change it in production with `--password` / `ELASTIC_PASSWORD` (or `POST /_security/user/elastic/_password` plus updating `${STACK_DIR}/.env`). Note that `license/license.enc` is also encrypted with `default_PASSWORD_8675309` by default, so anyone with repo access can decrypt it.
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

# Use an encrypted license (default passphrase default_PASSWORD_8675309 or LICENSE_PASS)
sudo ./install-elastic-stack.sh --apply-license-enc license/license.enc

# Explicit non-interactive decrypt
sudo ./install-elastic-stack.sh --apply-license-enc license/license.enc --license-pass "$LICENSE_PASS"
```

Notes:
- License lookup order when no `--license*` flag is given: plaintext `peo-iews-*.json` next to the installer → `license/license.json` → auto-detected `license/license.enc` decrypted with `LICENSE_PASS` (default `default_PASSWORD_8675309`).
- The license JSON is the file downloaded from the Elastic license portal. It is applied with
  `PUT /_license?acknowledge=true` against the local ES using the CA in `${STACK_DIR}/certs/ca/ca.crt`.
- During a full install the license is staged to `/opt/elastic-stack/license.json` (root-only, 0600)
  and re-applied automatically on `start-stack.sh up` (idempotent).
- **Do not commit plaintext licenses.** Use the encrypted bundle instead:

```bash
./airgap/encrypt-license.sh /path/to/license.json license/license.enc
# Encrypts non-interactively with $LICENSE_PASS (default default_PASSWORD_8675309); pass a 3rd arg or use --prompt to override.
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

Zero-arg airgapped install (when the EPR image/tar and license file are present under `/opt/elastic-installer`):
```bash
sudo /opt/elastic-installer/install-elastic-stack.sh
```
Equivalent explicit form:
```bash
sudo ./install-elastic-stack.sh --airgap --artifacts-port 9080
```
Airgap resource defaults: EPR gets `mem_limit: 4g`, `cpus: "4.0"`, `GOMEMLIMIT=3GiB`; on first boot it indexes ~15,000+ package zips before opening `:8080` and turning healthy. Elasticsearch/Kibana/Fleet startup does **not** block on EPR finishing indexing. The artifacts nginx service mounts a full `nginx.conf` (without Iron Bank's built-in default `server` block) so `http://<HOST>:9080/health` returns `ok`.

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
