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
bash scripts/verify-home-path.sh
```

The full staged procedure is in [docs/deployment-sop.md](docs/deployment-sop.md).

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

## Verifying the PowerShell scripts (no PowerShell required)

The repo ships 6 `.ps1` files. Two layers of verification work on any machine with Docker:

```bash
bash scripts/verify-ps-syntax.sh    # parse check + UTF-8 BOM check
bash scripts/verify-ps-parity.sh    # diff the bash and PowerShell renderers byte-for-byte
```

The on-the-box checks (registering the scheduled task, binding port 53, firewall rules)
can only happen on Windows — one command runs all of them:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

It runs all six groups of checks, prints a "passed N / failed N / skipped N" summary at the
end, and writes the full output to `verify-windows.log`. Step-by-step commands in
[docs/windows-verification.md](docs/windows-verification.md).

---

## Quick start (for agents)

Install the skill directory from this repo into your agent's skills directory:

```
skills/setup-local-homelab/   →  ~/.qoder-cn/skills/setup-local-homelab/
                                or ~/.claude/skills/setup-local-homelab/
                                or your agent's equivalent
```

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
│   ├── SKILL.md               the skill, written for agents
│   └── references/            per-stage detail and troubleshooting
├── templates/
│   ├── homelab.env.example    the single source of configuration
│   ├── routes.tsv.example     path-prefix routing table
│   ├── prereq-checklist.template.md  prerequisites checklist (filled in by the agent)
│   ├── gateway/               nginx gateway templates
│   ├── app/                   compose / env templates
│   ├── lan-dns/               split-horizon DNS source + installers for both platforms
│   └── services/              macOS launchd / Windows Task Scheduler templates
├── scripts/
│   ├── probe-env.*            environment probe
│   ├── prereq-check.*         prerequisites inventory (what you can fix, what needs the user)
│   ├── render-templates.*     template rendering
│   ├── verify-home-path.*     staged acceptance
│   ├── verify-ps-syntax.*     parse-check the PowerShell scripts (no PowerShell needed)
│   ├── verify-ps-parity.*     diff the bash and PowerShell renderers byte-for-byte
│   ├── verify-windows.ps1     on-the-box acceptance on Windows (one command, six groups)
│   ├── select-ports.*         port selection
│   ├── issue-cert.sh          certificate issuance (acme.sh)
│   └── ddns-update.py         Cloudflare DDNS updater
└── examples/demo-app/         minimal runnable example (one command to prove the chain)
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
subdomain per app. See [docs/architecture.md](docs/architecture.md).

---

## What is OS-independent

| Component | Portability |
|---|---|
| Architecture, decision trees, path-prefix routing, nginx config | fully portable |
| Split-horizon DNS (Go source) | cross-compiles (mac / windows / linux) |
| Acceptance methodology and pitfall library | fully portable |
| Docker Compose structure | fully portable |
| Autostart, power management, certificate issuance | need the per-OS implementation in [docs/os-setup.md](docs/os-setup.md) |
| Registering the split-DNS server as a system service | needs launchd (mac) / Task Scheduler (win) |

---

## Contributing

Pitfalls you hit are the most valuable contribution here.
Before submitting, run `scripts/verify-home-path.sh` and make sure **your domain, IPs,
passwords, Wi-Fi SSID and key paths are not in any file** — see the scrub list in
[docs/security.md](docs/security.md).

## Disclaimer

This project ships methods and scripts; it makes no decisions for you.
Exposing a service publicly moves the attack surface into your home network.
Work through every item in [docs/security.md](docs/security.md) yourself.

## License

MIT
