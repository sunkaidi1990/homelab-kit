---
name: setup-local-homelab
description: Set up a publicly reachable self-hosted service stack on an always-on machine at the user's own home (Mac mini / desktop / laptop, macOS / Windows / Linux) — a Dockerized application stack, an nginx single-domain path-prefix gateway, a self-hosted HTTPS certificate, DDNS, public port mapping, split DNS when needed, autostart, and staged acceptance checks. Use when the user says "搭个本地服务器" "让家里服务能从外网访问" "自建 HTTPS" "把服务暴露到公网" "本地部署 + 公网入口" "home server" "自托管" "homelab" "端口映射做公网访问".
---

# Build a Self-Hosted Local Server on Your Own Machine

> English · [中文](SKILL.md)

## What This Skill Produces

A service stack that runs on the user's own machine and is reachable from the public internet, plus a reproducible configuration.
**The architecture is fixed; every environment-specific value is filled in by the Agent into `homelab.env` according to the user's environment.**

Deliverables:

```
$HOME/homelab/          # Runtime directory
├── gateway/            # nginx gateway (compose + config)
├── apps/<app>/         # Each application's compose + data + logs
├── config/             # Certificates, credentials, routing table
├── data/               # Database files, object storage data
├── logs/               # Service logs
└── scripts/            # DDNS, certificate renewal, self-healing
```

## Four Hard Rules

### 1. Changing Configuration ≠ Being Fixed

**Every acceptance check must come with real measured evidence from a non-local source.**
A successful local curl does not count — "reachable locally but not from the LAN" is extremely common in practice and reports no error.
Evidence chain: DNS query log (the device really did query) → gateway access log (the request arrived and returned 200) → business data.

### 2. Once Path Prefixes, Domains, and Certificates Are Set, Do Not Change Them

The client's base URL is **compiled into the installer package**.
Changing a prefix = every user has to upgrade, and old versions **silently point at the wrong path** (users see a 404, not "the address changed").

### 3. Read Out Changes to External Systems and Get the User's Confirmation First

Changing router settings, installing system services, creating accounts, issuing certificates, switching DNS records —
these actions affect the user's home network, so **you must first read out the intended changes in text and get the user's confirmation before acting**.
Do not substitute "I'm planning to do this" for user authorization.

### 4. Fill the Gaps First; Do Not Treat the User as a Manual

For a missing environment, tools, or accounts on the user's side, **proactively do whatever you can do yourself**:
if Docker isn't installed, install it; if the database doesn't exist, create it; generate a random password and write it into a file with 600 permissions.

Things only the user can provide (domain, admin password, token, a screen the user has to click),
**ask for them all at once, and state clearly "why it is needed → what exactly you do → how to verify when it is done"**;
don't drip-feed the questions, and don't guess passwords.

When there is a fallback plan (no domain, no Cloudflare account, the machine is behind CGNAT),
spell out the cost and let the user choose; don't decide the exposure surface for them.

See `references/00-prerequisites.en.md`.

---

## Execution Procedure

Execute in order; **do not enter the next phase until the current phase's pass condition is met**.
The detailed steps for each phase are in the corresponding file under `references/`.

### Phase 0: Prerequisites Inventory, Decisions, and Configuration

1. **Take the inventory of gaps first, then install.** Run `scripts/prereq-check.sh`
   (Windows: `powershell -File scripts\prereq-check.ps1`) to get the pass/fail results,
   then sort every item against `references/00-prerequisites.en.md`:
   - **Class A (you can fill it yourself)**: Docker, Go, MySQL, acme.sh, directories, shared Docker network, random password →
     **just do it and self-check afterwards**, don't ask the user "do you want to install it"
   - **Class B (only the user can provide)**: domain, admin password, DNS token, screens to click →
     **list them all at once** with "why it is needed → what exactly you do → how to verify when it is done", and keep working on the parts that don't depend on them
   - **Class C (there is a fallback)**: no domain / no Cloudflare account / CGNAT →
     explain the cost, let the user choose, don't decide the exposure surface for them
2. Run `scripts/probe-env.sh` (Windows: `powershell -File scripts\probe-env.ps1`) and
   collect: operating system, architecture, memory, default network interface and IP, public IP, occupied ports, disk space.
3. Read the three decision trees in `docs/architecture.en.md` and settle three values:
   - **Entry mode** `direct` (self-hosted direct) / `tunnel` (Cloudflare Tunnel)
   - **Whether to use split DNS** `true` / `false`
   - **Certificate method** `letsencrypt-dns01` / `http01` / `selfsigned`
4. Copy and fill in the configuration:
   ```bash
   cp templates/homelab.env.example homelab.env
   cp templates/routes.tsv.example routes.tsv
   ```
   **Every TODO must be cleared.** See `references/02-config.en.md`.
5. Fill in a **prerequisites checklist** for the user:
   what was filled in automatically, what still needs one step from them, and what the alternative is if they don't do it.
   Pick the template in the user's language: `templates/prereq-checklist.template.en.md`
   for English, `templates/prereq-checklist.template.md` for Chinese.

**Pass condition**: every Class A item in the checklist has passed its self-check; every Class B item is either obtained, or the user has explicitly declined it and the fallback plan is recorded;
`homelab.env` has no TODO, and `DOMAIN`, `LAN_IP`, `PUBLIC_IP`,
`DOCKER_BIN`, and `GATEWAY_HTTPS_PORT` all have values.

### Phase 1: Host Machine Basics

Docker runtime, MySQL, power and sleep settings.
See `references/01-probe.en.md` and `docs/os-setup.en.md`.

**Pass condition**: `docker info` succeeds; MySQL can be logged into; sleep is 0 and no unexpected process is holding the sleep assertion.

### Phase 2: Gateway

1. Create the shared Docker network (create it only once; the gateway and all backends use it):
   ```bash
   docker network create homelab-net
   ```
   The gateway and backend compose projects **must both** declare `external: true`,
   otherwise the network name gets the project name prefixed and the two sides cannot connect (pitfall 47).
2. `scripts/render-templates.sh` generates the nginx configuration from `homelab.env` + `routes.tsv`.
3. **Validate first with `nginx -t` in a throwaway container**, so a single semicolon never takes the gateway down.
   The validation container must join `homelab-net` — nginx resolves upstream hostnames at startup (pitfall 46).
4. `scripts/issue-cert.sh` issues the certificate (DNS-01). The script confirms that the gateway actually serves this certificate
   before it writes the `cert-ready` marker.
5. Start the gateway and validate again with `nginx -t`.
   **The backend containers must start first**: the gateway resolves upstream names at startup, and it cannot come up before the backends are up.

**Pass condition**: `http://127.0.0.1:<GATEWAY_HTTP_PORT>/healthz` returns 200.
(A container showing Started does not mean nginx can already answer; poll for readiness before validating — pitfall 48.)

### Phase 3: Public Internet Ingress

1. DNS record: in direct mode it is a **DNS-only A record** (a CNAME of the same name must be **deleted before it is written** — that is a type replacement);
   in tunnel mode it is one Published application route added in the Cloudflare Dashboard.
2. Router port mapping: `public port` → `<LAN_IP>:<GATEWAY_HTTPS_PORT>`.
   Under double NAT the **ISP ONT must be configured as well**. Also set a **static DHCP binding** for this machine.
3. `scripts/ddns-update.py` keeps the A record up to date (it is guarded by the `cert-ready` marker).

**Pass condition**: `dig +short @<PUBLIC_DNS> <DOMAIN> A` equals the current public IP.

### Phase 4: Split DNS (only when `SPLIT_DNS_ENABLED=true`)

**It is needed only under "double NAT and the upstream does not support NAT loopback".**
Once it is installed, make sure it runs on the **host machine** — Docker does not forward UDP from LAN sources,
so a DNS service inside a container receives not a single query from home devices, and reports no error.

Install: `templates/lan-dns/install-macos.sh` or `install-windows.ps1`.
Then set the preferred DNS to `<LAN_IP>` in the router's DHCP settings.

**Pass condition**: the DNS log shows queries **from a non-local source**. Only this counts as "home devices are using it".

### Phase 5: Autostart and Power

Four layers of dependency; if one is missing, everything breaks:

```
① Auto-login → ② Runtime autostart → ③ Container restart policy → ④ Host service
```

**You must tell the user honestly**: with full-disk encryption (FileVault / BitLocker) enabled,
the machine stops at the disk unlock screen after power-on; the OS has not started and there is no network, so **unattended recovery is impossible**.
Auto-login is only one of the prerequisites, and its cost is that anyone who touches the screen can go straight into the desktop.

**Pass condition**: the PID in `launchctl list` is not `-` / the scheduled task status is "running".
Then **really reboot once** to verify, and 10 minutes later hit the public ingress from outside the home.

### Phase 6: Onboarding an Application

For each application: add one line to `routes.tsv` (prefix, upstream name, target, mode;
add the artifact path and health endpoint too if it should be deployable automatically) →
put the compose file and `.env` in place → re-render →
**recreate the gateway container** → client base URL = `https://<DOMAIN>:<HTTPS_PORT><prefix>`.

**Do not mix up the modes**: the backend ships its own context-path → `prefix` (`proxy_pass` without a trailing slash);
the backend has none → `strip` (`proxy_pass` with a trailing slash). Mixing them causes 404s or duplicated paths.

When the application is **already running** and you only changed the code, do not
redo this phase: run `scripts/deploy-app.sh <app> <new-artifact-path>` (the agent
invokes it). It swaps the artifact, recreates the container, probes the health
endpoint, and rolls back automatically on failure. See `references/09-redeploy.md`.

### Phase 7: Acceptance

`scripts/verify-home-path.sh` plus L0–L5 in `docs/verification.en.md`.
If you changed any `.ps1`, run `scripts/verify-ps-syntax.sh` and `scripts/verify-ps-parity.sh` first.

**Final pass condition**: from a machine **outside the home** (cloud host / off-site NAS / phone cellular data)
the public ingress opens, returns 200, and the certificate is valid.

### Phase 8: Backup and Monitoring

A backup must be **verified by restoring it**, not just by verifying that the backup ran.
Monitoring must be **probed from the outside**; local monitoring can only prove that the machine is alive.

---

## Common Failures → Where to Look

`docs/pitfalls.en.md` is the main index. Look it up by symptom:

| Symptom | Pitfall # |
|---|---|
| Not reachable from the internet, reachable on the LAN | 6, 9, 10, 19 |
| Not reachable from the LAN either | 11, 12 |
| Home devices cannot reach it, the internet can | 1, 5, 8 |
| Configuration changed but nothing happened | 11 (content changes in a single-file bind mount do not take effect) |
| Gateway 404 / duplicated path | 12 |
| Streaming endpoint stuck | 15 |
| The certificate issuance script fails for no clear reason | 17 |
| All old clients break after switching DNS | 20 |
| A container cannot reach a service on the host machine | 21 |
| Nothing comes up at all after a power loss | 29, 30 |
| Everything drops at midnight | 35 |
| The Docker GUI will not open | 36 |
| "Configured but not working" | 43, 44 |
| `nginx -t` reports host not found in upstream | 46 (the validation container must join the shared Docker network) |
| The gateway reports duplicate upstream and will not start | 47 (declare an upstream of the same name only once) |
| Accepted right after startup and got "no response" | 48 (wait until nginx is really listening before validating) |
| Container name Conflict | 49 (container names and ports must be staggered) |
| The deploy script reports 404 and rolls back every time | 52 (the health endpoint must be the full path through the gateway) |
| The container was recreated but the app still runs the old version | 53 (the compose service name must match the container name) |
| The rollback landed on a different version | 54 (rollback semantics when building in place) |

## Reference Files

| File | Contents |
|---|---|
| `references/00-prerequisites.en.md` | Prerequisites inventory: what you fill in yourself, what needs the user's help, how to degrade when something is missing |
| `references/01-probe.en.md` | Environment probe: how to measure each item and how to judge it |
| `references/02-config.en.md` | Field-by-field explanation of `homelab.env` / `routes.tsv` |
| `references/03-gateway.en.md` | Gateway rendering, the two `proxy_pass` modes, streaming and WebSocket |
| `references/04-tls-ddns.en.md` | Certificate issuance and renewal, DDNS, record type replacement |
| `references/05-split-dns.en.md` | How split DNS works, the source code, installation and self-check |
| `references/06-autostart.en.md` | The four autostart layers, the power policy, the limits of full-disk encryption |
| `references/07-verify.en.md` | Layered acceptance checklist and evidence requirements |
| `references/08-app.en.md` | The complete steps for onboarding one application |
| `references/09-redeploy.en.md` | Releasing a new version after a code change: swap the artifact, probe, roll back on failure |
