# Deployment SOP

> This is an **executable** runbook. Every step has preconditions, commands, pass conditions
> and failure troubleshooting.
> It works for humans and for Agents alike.

**Four disciplines that run through the whole procedure**:

1. After changing anything, run the corresponding verification items, **and attach one piece of
   evidence from a non-local source**.
2. For anything that touches router settings, installs a system service, or creates accounts,
   **read the intended changes out to the user for confirmation first**.
3. Once path prefixes, domains and certificates are set, **do not change them** — the client
   address is compiled into the installer package, and old versions silently point at the
   wrong path.
4. **Fill the gaps yourself where you can**: install what is missing, then verify it.
   For what only the user can provide (a domain, a router password, an API token, a screen
   to click), ask **once**, and spell out *why it is needed → what to do → how we confirm it
   worked*. Where an alternative exists, state the cost and let the user choose.

---

## Stage 0: Prerequisites, Probe and Decide

**Preconditions**: an always-on machine. Whether Docker is installed does not matter — an
uninstalled Docker is one of the gaps this stage is supposed to close.

### 0.1 Inventory the gaps first

Go through `skills/setup-local-homelab/references/00-prerequisites.md` and sort everything
that is missing into three buckets:

| Bucket | Examples | What to do |
|---|---|---|
| **A · You fill it** | Docker, Go, MySQL, acme.sh, directories, shared network, random passwords | **Install it and verify it** — do not hand it back to the user |
| **B · User assists** | Domain, router/ONT admin password, DNS API token, screens to click | **Ask once**: why it is needed → what to do → how we confirm it worked |
| **C · Has a fallback** | No domain, no Cloudflare account, machine behind CGNAT | State the cost, let the user choose — do not decide their attack surface for them |

Installing software and changing system configuration affect the user's machine:
read out what you are about to install and get confirmation first.

The inventory script already encodes every one of those pass conditions — run it first
instead of guessing:

```bash
bash scripts/prereq-check.sh              # print the checklist
bash scripts/prereq-check.sh --write      # write prereq-checklist.md
# Windows: powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1 [-Write]
```

### 0.2 Run the environment probe

```bash
bash scripts/probe-env.sh
```

It outputs: operating system, CPU architecture, memory, default interface and IP, public IP,
ports already in use, traces of a reverse proxy / port mapping, free disk space,
and a **list of open questions that need your decision** (for example: do you have a domain,
who is your DNS provider, is the house behind double NAT).

### 0.3 Make three decisions

Open the three decision trees in `docs/architecture.md` and settle each one:

| Decision | Options | Basis |
|---|---|---|
| Ingress mode | `direct` / `tunnel` | Do you have a domain, is 443 reachable, do you need independent subdomains |
| Split-horizon DNS | `true` / `false` | Whether the house can reach its own public mapped port over the internal network |
| Certificate method | `letsencrypt-dns01` / `http01` / `selfsigned` | Whether 80/443 is reachable |

### 0.4 Fill in the config

```bash
cp templates/homelab.env.example homelab.env
cp templates/routes.tsv.example routes.tsv
$EDITOR homelab.env routes.tsv
```

**Resolve every `TODO` line before going any further.**
A value left empty in `homelab.env` will fail at some later step in an ugly way.

**How to confirm**: all TODOs are gone, and `DOMAIN`, `LAN_IP`, `PUBLIC_IP`,
`DOCKER_BIN`, `GATEWAY_HTTPS_PORT` all have values.

### 0.5 Hand over a prerequisites checklist

Copy `templates/prereq-checklist.template.en.md` (Chinese users: `templates/prereq-checklist.template.md`),
fill it in, and give it to the user:
what you already fixed (with the verification output), what still needs them
(with the steps and how to confirm), and what the fallback is if they would rather not
(with its cost).

**Keep working on the parts that do not depend on their answer** — the checklist is not
a reason to stall the whole deployment.

---

## Stage 1: Host Basics

### 1.1 Container runtime

```bash
$DOCKER info >/dev/null && echo "engine ok"
```

If it will not install, install it (Docker Desktop on macOS / Windows, Docker Engine + compose
plugin on Linux).

**Note**: the desktop Docker CLI is not in PATH,
so `DOCKER_BIN` in `homelab.env` must be an absolute path.

### 1.2 Database

A native process, not a container (a containerized database is harder to back up and migrate).

```bash
# macOS: official tar package
mysqld --initialize-insecure --basedir=$MYSQL_HOME --datadir=$HOMELAB_ROOT/data/mysql
mysqld --daemonize --basedir=$MYSQL_HOME --datadir=$HOMELAB_ROOT/data/mysql --port=$MYSQL_PORT
```

```powershell
# Windows: official zip build, registered directly as a system service
& "$env:MYSQL_HOME\bin\mysqld.exe" --install MySQL --defaults-file="$env:HOMELAB_ROOT\config\my.ini"
Start-Service MySQL
```

Create the database and the user (one set per application):

```sql
CREATE DATABASE IF NOT EXISTS <app>_app CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '<app>'@'localhost' IDENTIFIED BY '<strong_password>';
GRANT ALL PRIVILEGES ON <app>_app.* TO '<app>'@'localhost';
FLUSH PRIVILEGES;
```

**How to confirm**:
```bash
$MYSQL_HOME/bin/mysql -uroot -e "SHOW DATABASES;"
```

### 1.3 Power and sleep

See section 2 of `docs/os-setup.md`.

**How to confirm**:
```bash
pmset -g custom | grep sleep      # sleep must be 0
pmset -g assertions                # see who is holding off sleep
```

---

## Stage 2: Gateway

### 2.1 Render the configuration

```bash
bash scripts/render-templates.sh
```

It reads `homelab.env` + `routes.tsv` and generates into `$HOMELAB_ROOT/gateway/`:
`nginx-gateway.conf`, `nginx-gateway-locations.conf`, `docker-compose.yml`,
plus `$HOMELAB_ROOT/config/lan-dns.hosts`.

### 2.2 Pre-validate the nginx configuration

**Before recreating the container**, validate the syntax; do not let the gateway go down over
a single semicolon:

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER run --rm --network none \
  -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
  -v "$CERT_DIR:/etc/letsencrypt:ro" \
  nginx:alpine nginx -t
```

### 2.3 Issue the certificate

```bash
bash scripts/issue-cert.sh
```

DNS-01 needs the DNS provider's API credentials (`CF_Token` and the like in `homelab.env`).
After issuing, the script uses `openssl s_client` to confirm that the gateway really serves
this certificate, and **only then writes the `cert-ready` marker** — the DDNS script is
protected by that marker, and DNS records must not be switched before the certificate is good.

**How to confirm**: the marker file exists, and the issuer seen by `openssl s_client` is Let's Encrypt.

### 2.4 Bring up the gateway

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER compose up -d
$DOCKER exec homelab-gateway nginx -t
```

**How to confirm**:
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:$GATEWAY_HTTP_PORT/healthz
```
Returns 200.

---

## Stage 3: Public Ingress

### 3.1 DNS records

**`direct` mode**: point `<DOMAIN>` at `<PUBLIC_IP>`, **DNS-only** (grey cloud).
A record with the same name is a **type replacement**, not an addition — delete the old CNAME
first, then write the A record.

**`tunnel` mode**: in Cloudflare Dashboard → Networking → Tunnels add a
Published application route, filling in the subdomain + Service URL `http://localhost:<port>`.

### 3.2 Port mapping

On the **router**, map the `public port` to `<LAN_IP>:<GATEWAY_HTTPS_PORT>`.

With double NAT, **the ONT has to be configured as well** (see pitfall 9).

**Also set a DHCP static binding for this machine** (MAC → fixed IP),
and use that same IP as the port-mapping target. Otherwise, once the IP drifts, the mapping
points at a different machine (pitfall 10).

### 3.3 DDNS

```bash
python3 scripts/ddns-update.py
```

Periodically updates the A record to the current public IP. **Protected by the `cert-ready` marker**.

**How to confirm**:
```bash
dig +short @<PUBLIC_DNS> <DOMAIN> A     # must equal the current public IP
```

---

## Stage 4: Split-horizon DNS (only when `SPLIT_DNS_ENABLED=true`)

### 4.1 Install

```bash
bash templates/lan-dns/install-macos.sh
```

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1
```

After installing, set the primary DNS to `<LAN_IP>` in the **router's DHCP server**,
and the secondary DNS to a public DNS.

### 4.2 Verify

See L3 in `docs/verification.md`.

**How to confirm**: queries from non-local sources appear in the DNS log.

---

## Stage 5: Autostart and Staying Up

**Four layers of dependency; miss one and everything goes down**:

```
① Automatic login (GUI session)
   └─ ② Runtime autostart (Docker Desktop / Docker Engine)
        └─ ③ Container restart policy (unless-stopped)
             └─ ④ Non-container host services (MySQL / split-horizon DNS / DDNS / certificate renewal)
```

**Mind full-disk encryption**: with FileVault / BitLocker on, the machine stops at the disk
unlock screen at boot, the OS has not started and there is no network — **unattended recovery
is impossible**. See section 3 of `docs/os-setup.md` and section 3 of `docs/security.md`.

**How to confirm**:
- macOS: the first column of `launchctl list | grep <label>` is a PID, not `-`
- Windows: the task shows "Running" in Task Manager, and the trigger is "At startup"

**Verify with one real reboot**: pick a time that does not affect anyone else,
do not touch the keyboard the whole time, and 10 minutes later hit the public ingress from
outside the home.
If it does not come up, work down the four layers from the top.

---

## Stage 6: Onboarding an Application

For each application:

1. Add a line to `routes.tsv` (prefix, upstream name, target, mode;
   add the artifact path and health endpoint too if it should be deployable automatically)
2. Put the compose file and `.env` in `$HOMELAB_ROOT/apps/<app>/`
3. Re-render the templates and **recreate the gateway container**
   (a single-file bind mount may not pick up content changes, see pitfall 11)
4. Client base URL = `https://<DOMAIN>:<GATEWAY_HTTPS_PORT><PREFIX>`

**Do not mix up the modes** (pitfall 12): the backend ships its own context-path → `prefix`;
the backend has none → `strip`.

### 6.1 Releasing a New Version After a Code Change

When the application is already running and you only changed the code, **do not redo
Stage 6**. Add the last two columns to that application's row in `routes.tsv`
(artifact path, health endpoint) and every later release is one command:

```bash
bash scripts/deploy-app.sh <app> <new-artifact-path> --dry-run   # print the plan, change nothing
bash scripts/deploy-app.sh <app> <new-artifact-path>              # deploy for real
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <new-artifact-path> -DryRun
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <new-artifact-path>
```

The script backs up the old artifact, swaps in the new one, recreates the container,
probes the health endpoint, and **rolls back to the previous version if it does not pass**.

Two things people trip over:
- The health endpoint must be the **full path through the gateway** (pitfall 52),
  not the backend's own path
- Clients do not need a new package as long as the public prefix did not change

Details in `skills/setup-local-homelab/references/09-redeploy.en.md`.

---

## Stage 7: Verification

```bash
bash scripts/verify-home-path.sh
```

Go through L0–L5 in `docs/verification.md` item by item.

**Final pass condition**: the public ingress opens from a machine outside the home (cloud host /
off-site NAS / phone cellular), returns 200, and the certificate is valid.

---

## Stage 8: Backup and Monitoring

### Backup

Database dump + incremental upload directory, sent to an off-site target.
**The home cannot wake an off-site target that is asleep** (waking relies on L2 magic packets,
which need the same broadcast domain), so the backup job has to be able to retry and must not
give up after a single failure.

**Recovery must have been verified**, not just the backup.

### Monitoring

At least 6 items, see section 6 of `docs/security.md`.
**Monitoring must be done from outside**; local monitoring only proves the host is alive.

---

## Troubleshooting Entry Points

| Symptom | Look at first |
|---|---|
| Not reachable from the internet | `docs/pitfalls.md` pitfalls 6/9/10/19 |
| Not reachable from the LAN | pitfalls 11/12 |
| Home devices cannot reach it, the internet can | pitfalls 1/5/8 |
| Nothing comes up at all after a power outage | pitfall 29 |
| Everything drops at midnight | pitfall 35 |
| All clients suddenly fail | pitfall 20 |
| "Configured but not working" | pitfalls 43/44 |
