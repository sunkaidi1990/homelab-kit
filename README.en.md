# homelab-kit

> Turn "run a self-hosted service on one machine at home and make it reachable from outside"
> into a standardized procedure that any AI Agent can execute.
> Works on macOS / Windows / Linux.

[中文](README.md) · [Architecture](docs/architecture.en.md) · [Deployment SOP](docs/deployment-sop.en.md) · [Pitfalls](docs/pitfalls.en.md)

---

## What problem this solves

Most tutorials for "run something locally and reach it from the internet" assume you have a VPS.
But a home broadband line plus one always-on computer can do the same job — faster, cheaper,
no ICP filing required. The hard part is not the technology; it is that **every household's
differences hide in the details**:

| Variation | Your setup | Someone else's setup |
|---|---|---|
| NAT layers | ISP ONT + router, double NAT | Single NAT, NAT loopback works |
| ISP port blocking | 443/80 blocked, must use 9443 | 443 works fine |
| Certificate issuance | 80/443 unreachable, DNS-01 only | HTTP-01 is enough |
| Public IP | Dynamic, changes often, needs DDNS | Possibly static |
| Runtime | Docker Desktop under `/Applications`, not on PATH | Installed in `C:\Program Files` |
| Autostart | launchd LaunchAgent | Task Scheduler / Windows service |

If these differences are scattered across dozens of scripts and docs, every new environment
means re-deriving everything from scratch.
**This project collapses all of them into a single config file, `homelab.env`**, plus a generator,
so an Agent only has to do three things: probe the environment → fill the config → run the steps.

---

## What to prepare before you start

Requirements fall into three buckets by **who provides them**: the agent installs them,
only you can provide them (ask once, all at once), or there is a workaround.

### Only you can provide these

| Item | Notes |
|---|---|
| A domain | Needed for the certificate, the DNS records, and the address clients use. After registering it, point the NS at Cloudflare (`dig NS <domain>` shows it up) |
| A Cloudflare account | Easiest with one: DNS-01 certificates, DDNS IP updates and the fallback tunnel entry all run on it. It needs an email signup and possibly 2FA. After signing up, add the site in the Dashboard and wait until the domain status turns Active |
| The router admin password | Port forwarding is configured in the router's admin UI. Try the default password printed on the device label, then change it |
| Whether 80/443 open from the outside | Open `http://<domain>` and `https://<domain>` once over phone cellular (Wi-Fi off) and tell the agent the outcome — it decides TLS_MODE |
| The public IP | Query from inside China: `myip.ipip.net` / `ip.3322.net`. Overseas services show the transparent proxy's address on this line. Compare it with the address on your ISP ONT's WAN port — if the two differ, you are most likely behind CGNAT and have no real public IP |
| The host's LAN IP | The address of the NIC that holds the default route. It is the target of the port forwarding and the DHCP static binding |
| Administrator rights | Binding port 53, registering services / scheduled tasks and opening firewall rules all need elevation. You type the password in your own terminal — the agent does not; macOS uses `sudo`, Windows uses PowerShell "Run as administrator" |
| Whether it comes back by itself after a power cut | Docker Desktop is a GUI app — **it does not start without a sign-in**, and the whole stack goes down with it. Three things to decide: automatic sign-in (the cost: anyone who touches that screen gets straight into the desktop), disabling sleep, and auto power-on after power loss (a BIOS setting). Truly unattended recovery means turning off full-disk encryption — that is a trade-off, see `skills/setup-local-homelab/references/06-autostart.en.md` |
| A backup target (optional) | An off-site NAS or server. Create a least-privilege account and add the agent's public key to `authorized_keys`, then uploads need no password |
| A DNS API token | The "DNS robot key" the agent uses: it writes the TXT record for certificate issuance and the A record for DDNS. Which permissions to grant and which domains it may touch are spelled out in "Opening the DNS token" below |
| One access from the outside | Acceptance only counts when the request comes from outside your home network; a test over your own Wi-Fi proves nothing. See "One access from the outside" below |

**Passwords are typed by you, in your own browser or terminal — the agent does not type them for you.**
Values that genuinely belong in a config file (such as `CF_Token`) go into `homelab.env`
only (it is in `.gitignore`, mode 600); do not paste them into a chat.

**A mesh VPN such as Tailscale is not required.** The public entry in this repository is
router port forwarding or a Cloudflare Tunnel — no mesh VPN is involved.

#### Opening the DNS token (Cloudflare as the example)

A token is just a key that is allowed to do one thing. The agent uses it for two jobs: it writes a
temporary TXT record into your domain while a certificate is being issued (Let's Encrypt sees that
record and concludes you own the domain); and when your public IP changes it rewrites the A record
to the new IP (that is DDNS).

1. Cloudflare dashboard → avatar in the top right → **My Profile** → **API Tokens** → **Create Token**
2. Tick exactly two rows in the permission list:
   - `Zone` → `DNS` → `Edit`: allows adding, changing and deleting DNS records (A / TXT / CNAME …)
   - `Zone` → `Zone` → `Read`: allows reading the zone itself. The agent needs this to find the
     zone id that belongs to your domain before it knows where to write, so this row is not optional
3. Scroll down to **Zone Resources** → **Include**:
   - Pick **Specific zone** and select your one domain from the dropdown
   - Do not pick "All zones" (= every domain in the account), and do not use the old-page
     **Global API Key** (= the root credential of the whole account)
4. The string you get after Create is the token

Scoping it to "one domain" — here is what that means. Suppose Cloudflare holds three domains for
you: `blog.example.com`, `shop.example.com` and `home.example.com`. A token authorised only for
`home.example.com` can, even if it leaks, only mess with that one domain's DNS. A Global token
hands over the ability to rewrite the DNS of every domain in your account.

Put the token in `homelab.env` only — not in a chat, not in the repository.

#### One access from the outside

The goal is to confirm that the path from the public internet to this machine really works. A test
over your own Wi-Fi does not count: some routers support NAT loopback (a machine inside the LAN can
reach itself via the public IP), so the house test can pass while the outside path is still broken;
the other way round, an ISP ONT plus a router often has no loopback at all, so the house test fails
while the public path is actually fine. You need one request from a network that is not your home.

Two ways, pick either:

- **Phone cellular** (most direct): turn Wi-Fi off on the phone and open
  `https://<domain>:<port>/healthz` over 4G/5G (`<port>` is the `GATEWAY_HTTPS_PORT` value in
  `homelab.env`). A 200 means the public path works; a failure points at port forwarding, carrier
  restrictions or the certificate.
- **Remote check services**: `https://www.itdog.cn/http/` takes a URL and tests it from nodes
  across the country; `https://check-host.net/` offers an HTTP check.

Report the outcome to the agent: if it works it proceeds with the "direct public access" path; if
not, port forwarding and carrier restrictions get checked first, or the tunnel approach is used
instead.

### The agent installs these

Docker, Go 1.21+, MySQL, acme.sh, python3 (the DDNS script needs it), the `homelab-net` network, and the run-directory skeleton.
With the tunnel entry you also need `cloudflared`, plus one `cloudflared tunnel login` (it authorises in the browser).
`bash scripts/prereq-check.sh` judges each item and installs whatever is missing.

### Workarounds when something is missing

| Missing | Workaround | Cost |
|---|---|---|
| A domain | A temporary Cloudflare Tunnel hostname / a self-signed certificate + access by IP | The temporary hostname changes; clients must trust the self-signed certificate |
| No Cloudflare account | The Aliyun / Tencent Cloud DNS API, or HTTP-01 | Another account to open; HTTP-01 needs port 80 open to the internet |
| A public IP (CGNAT) | Cloudflare Tunnel is the only option | Traffic goes through a third-party edge; if the tunnel drops, everything drops |
| The router admin password | You configure it yourself, or switch to a tunnel (no port forwarding needed) | The tunnel path loses the certainty of the port-forwarding layer |

---

## Three core principles

### 1. Correct configuration ≠ the path actually works

This is the single most important idea in the project.
"The router DHCP is configured and the container listens on 0.0.0.0:53" looks perfect and can
still be completely broken — Docker Desktop's port forwarder **does not forward UDP queries
originating from the LAN**, so a containerized dnsmasq never receives a single request from
your phone, and reports no error whatsoever.

So every acceptance check in this project demands **hard evidence from a non-local source**:

```
DNS query log (proves the device actually queried)
   → gateway access log (proves the request arrived, 200)
      → business data (proves the result is correct)
```

### 2. Differences live in one place; the logic is shared

`homelab.env` + `routes.tsv` are the only two files that need per-environment edits.
The nginx gateway config, compose files and service definitions are all generated from them
by `scripts/render-templates.*`.

### 3. Every conclusion needs evidence

Any "it's fixed" must answer: how was it verified? Was it the same thing that was broken?
The acceptance scripts in this project do not accept "I configured it, so it works" —
only actual probe results.

---

## Quick start (for humans)

```bash
git clone <this-repo> homelab-kit
cd homelab-kit

# 0) Inventory what is missing — install what you can install, right now
bash scripts/prereq-check.sh                   # Windows: powershell -File scripts\prereq-check.ps1
bash scripts/prereq-check.sh --write           # also write a checklist to hand to the user

# 1) Probe the environment, get a pre-filled config skeleton
bash scripts/probe-env.sh                      # Windows: powershell -File scripts\probe-env.ps1
cp templates/homelab.env.example homelab.env   # Windows: copy
cp templates/routes.tsv.example routes.tsv
$EDITOR homelab.env routes.tsv                # fill in every TODO

# 2) Generate configuration
bash scripts/render-templates.sh               # Windows: powershell -File scripts\render-templates.ps1

# 3) Bring it up
$COMPOSE_CMD -f $HOMELAB_ROOT/gateway/docker-compose.yml up -d

# 4) Verify (must pass)
bash scripts/verify-home-path.sh               # Windows: powershell -File scripts\verify-home-path.ps1

# 5) Later, when you change the code: swap the artifact, recreate, probe, roll back on failure
bash scripts/deploy-app.sh <app> <new-artifact> # Windows: powershell -File scripts\deploy-app.ps1 <app> <new-artifact>
```

`deploy-app` is the release script: it backs up the old artifact, swaps in the new one,
recreates the container the app runs in, then probes the health endpoint declared in
`routes.tsv`. If the probe does not pass, it puts the old artifact back, recreates again,
and exits non-zero — you never end up with a half-deployed version. The artifact path and
the health endpoint live in columns 5 and 6 of `routes.tsv`.

`prereq-check` sorts the gaps into three buckets: **what it can fix itself gets fixed**
(Docker, the database, directories, the shared network), **what only the user can supply
gets listed once** (domain, router password, API token), and **what has a substitute gets
a cost explained so the user can choose** (CGNAT, no domain).
After handing over the checklist, keep going on the parts that do not wait for a reply.

The full staged procedure is in [docs/deployment-sop.en.md](docs/deployment-sop.en.md).

---

## Try the demo first (30 seconds)

Not sure whether this fits your setup? Run the demo. It starts a stand-in backend and a
gateway for real, then proves **path-prefix routing, TLS and backend isolation** one by one:

```bash
bash examples/demo-app/run.sh up
```

```
  OK   gateway ready
  OK   HTTP /health -> ok
  OK   strip mode: prefix stripped, backend received /api/hello
  OK   prefix mode: prefix passed through, backend strips it
  OK   TLS entry (:19443) answers too
  OK   backend has no listening port (only the gateway can reach it)
```

The demo uses ports 18082 / 19443 and its own container name, so it never touches
anything you are already running. Clean up with `bash examples/demo-app/run.sh down`.

---

## Acceptance after the install

Installed does not mean working. Acceptance goes **layer by layer from the inside out**,
and the order matters:

| Layer | What it checks | Pass condition |
|---|---|---|
| L0 Environment | Docker running, disk/memory, sleep disabled | every gap `prereq-check` reported is closed |
| L1 Host services | MySQL and the split DNS are listening and functional | process alive, port bound, functional probe passes |
| L2 Gateway | reachable over the LAN, every path prefix hits the right backend | HTTP 200, no backend mix-ups |
| L3 Split DNS | the household devices really are using this DNS | **the DNS log shows queries from a non-local source** |
| L4 LAN client | a real phone can reach it | the phone's browser gets 200 |
| L5 Public end-to-end | reachable from outside the home | 200, valid certificate |

**L0–L4 are all seen from the host, so they only prove "the service is running".**
L3 deserves a closer look: a record your own `dig` produced does not count —
the local source has to be excluded and only queries from household devices count.

**There is exactly one final verdict**: from a machine outside the home (a cloud host, an
offsite NAS, a phone on mobile data) open
`https://<DOMAIN>:<GATEWAY_HTTPS_PORT>/`, get 200, and the certificate is valid.
The home network cannot test the public path — the ONT has no NAT loopback.

The per-layer checklists, the commands and "which layers to re-run after which change"
are in [docs/verification.en.md](docs/verification.en.md).

---

## Verifying the PowerShell scripts (no PowerShell required)

The repo ships 6 `.ps1` files, verified in three layers. The first two work on any
machine with Docker:

```bash
bash scripts/verify-ps-syntax.sh    # L1 parse check + UTF-8 BOM check
bash scripts/verify-ps-parity.sh    # L2 diff the bash and PowerShell renderers byte-for-byte
```

The third layer is on the box itself (registering the scheduled task, binding port 53,
firewall rules). One command runs all six groups of checks:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

It prints a "passed N / failed N / skipped N" summary at the end and writes the full
output to `verify-windows.log`.

**"Skipped" is not "passed"**: a skip means the thing is not installed on this machine —
lan-dns missing → the scheduled task, port 53 and the firewall are skipped; Docker
missing → the CLI is skipped; the gateway not running → the port checks are skipped.
Install them and run it again, and those checks become mandatory.

A real-machine run (Windows 10 22H2 / PowerShell 5.1 / not elevated):
**14 passed, 0 failed, 7 skipped** — the skips were everything not installed there.
Step-by-step commands in [docs/windows-verification.en.md](docs/windows-verification.en.md).

---

## Quick start (for agents)

Install the skill directory from this repo into your agent's skills directory:

```
skills/setup-local-homelab/   →  ~/.qoder-cn/skills/setup-local-homelab/
                                or ~/.claude/skills/setup-local-homelab/
                                or your agent's equivalent
```

The skill ships in two languages. **Install either one** — they correspond file for file:

| Version | Files | Use it when |
|---|---|---|
| Chinese | `skills/setup-local-homelab/SKILL.md` + `references/*.md` | your agent or users work in Chinese |
| English | `skills/setup-local-homelab/SKILL.en.md` + `references/*.en.md` | your agent or users work in English |

> The English `SKILL.en.md` keeps the Chinese trigger phrases in its frontmatter, so a
> Chinese-speaking user asking for "搭个本地服务器" still triggers the English skill.

Then tell the agent:

> Use the setup-local-homelab skill to build a local server on my machine.

The skill walks the agent through: prerequisites inventory → environment probe → fill
`homelab.env` → choose an entry mode → start the gateway → issue certificates →
configure split-horizon DNS → configure autostart → verify each level.
Every step has explicit pass conditions and failure paths.

**Gaps get filled on the spot**: if the user is missing Docker, a database or a generated
password, the agent installs and creates it and verifies the result. Only things the user
alone can provide — a domain, a router admin password, an API token — are asked for, and
then **once**, spelling out *why it is needed → what to do → how we confirm it worked*.

**Important**: when an action touches router settings, installs a system service, or creates
credentials, the agent should read the configuration back to the user for confirmation rather
than deciding on its own.

---

## Repository layout

```
homelab-kit/
├── README.md / README.en.md
├── CONTRIBUTING.md / CONTRIBUTING.en.md
├── LICENSE
├── docs/
│   ├── architecture.md        generic architecture + entry-mode decision tree
│   ├── deployment-sop.md      staged deployment SOP (the agent's runbook)
│   ├── os-setup.md            macOS / Windows item-by-item mapping
│   ├── pitfalls.md            pitfall library (real failures, causes, detection)
│   ├── verification.md        acceptance methodology
│   ├── windows-verification.md  verifying on Windows (parse / parity / on-the-box)
│   └── security.md            exposure, autostart and secret-handling costs
│   (every .md has a matching .en.md)
├── skills/setup-local-homelab/
│   ├── SKILL.md / SKILL.en.md  the skill, written for agents (both languages)
│   └── references/             per-stage detail and troubleshooting (both languages)
├── templates/
│   ├── homelab.env.example    the single source of configuration
│   ├── routes.tsv.example     path-prefix routing table
│   ├── prereq-checklist.template.md / .en.md  prerequisites checklist (filled in by the agent; pick the user's language)
│   ├── gateway/               nginx gateway templates
│   ├── app/                   compose / env templates
│   ├── lan-dns/               split-horizon DNS source + installers for both platforms
│   └── services/              macOS launchd / Windows Task Scheduler templates
├── scripts/
│   ├── probe-env.*            environment probe
│   ├── prereq-check.*         prerequisites inventory (what you can fix, what needs the user)
│   ├── render-templates.*     template rendering
│   ├── deploy-app.*           release: swap artifact → recreate → probe → roll back on failure
│   ├── verify-home-path.*     staged acceptance
│   ├── verify-ps-syntax.*     parse-check the PowerShell scripts (no PowerShell needed)
│   ├── verify-ps-parity.*     diff the bash and PowerShell renderers byte-for-byte
│   ├── verify-windows.ps1     on-the-box acceptance on Windows (one command, six groups)
│   ├── select-ports.*         port selection
│   ├── issue-cert.sh          certificate issuance (acme.sh)
│   └── ddns-update.py         Cloudflare DDNS updater
└── examples/demo-app/         minimal runnable example (one command to prove the chain; bilingual README)
```

---

## Architecture at a glance

```
                     public internet
                          │
              ┌───────────┴───────────┐
              │                       │
       router port forward     Cloudflare Tunnel (alternative)
       publicIP:9443            edge → this machine
              │                       │
              └───────────┬───────────┘
                          ▼
                 local nginx gateway
              (single domain, path-prefix routing)
         ┌────────┬────────┬────────┐
         ▼        ▼        ▼        ▼
      /api/   /ai-api/  /sa-api/  /downloads/
         │        │        │        │
    app backend  backend  backend  static dir
                      │
              ┌───────┴────────┐
              ▼                ▼
        local MySQL      file storage (disk / S3)
```

One domain, many applications, distinguished by **path prefix** — no need to request a
subdomain per app. See [docs/architecture.en.md](docs/architecture.en.md).

---

## What is OS-independent

| Component | Portability |
|---|---|
| Architecture, decision trees, path-prefix routing, nginx config | fully portable |
| Split-horizon DNS (Go source) | cross-compiles (mac / windows / linux) |
| Acceptance methodology and pitfall library | fully portable |
| Docker Compose structure | fully portable |
| Autostart, power management, certificate issuance | need the per-OS implementation in [docs/os-setup.en.md](docs/os-setup.en.md) |
| Registering the split-DNS server as a system service | needs launchd (mac) / Task Scheduler (win) |

---

## Contributing

Pitfalls you hit are the most valuable contribution here.
Before submitting, run `scripts/verify-home-path.sh` and make sure **your domain, IPs,
passwords, Wi-Fi SSID and key paths are not in any file** — see the scrub list in
[docs/security.en.md](docs/security.en.md).

## Disclaimer

This project ships methods and scripts; it makes no decisions for you.
Exposing a service publicly moves the attack surface into your home network.
Work through every item in [docs/security.en.md](docs/security.en.md) yourself.

## License

MIT
