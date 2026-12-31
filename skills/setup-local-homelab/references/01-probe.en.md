# 01 · Environment Probe

> English · [中文](01-probe.md)

> The purpose of probing is not to collect information, but to **determine every value in the configuration**.
> Each probe item gives: the command, how to judge the result, and which field of `homelab.env` it determines.

Automatic probe script: `scripts/probe-env.sh` (Windows: `scripts\probe-env.ps1`).
What follows covers the parts the script does not cover, or that need human judgment.

---

## 1. Operating System and Architecture

```bash
uname -srm            # Linux
sw_vers               # macOS
systeminfo | head -5  # Windows
```

| Probe result | Decides |
|---|---|
| macOS / Windows | Use `scripts/*.ps1` and `templates/lan-dns/install-windows.ps1` |
| Linux | Docker Engine; `host.docker.internal` needs `extra_hosts` |

The architecture (`x86_64` / `arm64`) decides which version of the binary to download.

---

## 2. Default Network Interface and the Machine's LAN IP

**This value drifts.** DHCP renewal, a reboot after a power loss, switching Wi-Fi — any of them can change it.
Anywhere it is hard-coded will eventually fail after some power loss (pitfall 10).

```bash
# macOS
route -n get default | grep interface
ipconfig getifaddr en0

# Linux
ip route get 1.1.1.1 | grep -oP 'dev \K\S+'
hostname -I | awk '{print $1}'

# Windows
Get-NetRoute -DestinationPrefix '0.0.0.0/0' |
  Sort-Object RouteMetric |
  Select-Object -First 1 -ExpandProperty InterfaceAlias
Get-NetIPAddress -InterfaceAlias '<alias>' -AddressFamily IPv4 |
  Select-Object -First 1 -ExpandProperty IPAddress
```

**Pass condition**: what you got is a private range like `192.168.x.x`, not `169.254.x.x` (that means no lease was obtained).

**Decides**: `LAN_IP`, `LAN_IFACE`.

---

## 3. Public Egress IP

**Do not trust overseas IP lookup services** — on some lines the traffic goes through a transparent proxy, and the source IP that is shown is the proxy's address (pitfall 6).

```bash
curl -s --max-time 8 https://myip.ipip.net    | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1
curl -s --max-time 8 http://ip.3322.net       | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1
```

More reliable is to read the WAN port information directly from the ISP ONT.

**Decides**: `PUBLIC_IP` (the DDNS script keeps it up to date).

---

## 4. Occupied Ports

```bash
# macOS / Linux
lsof -nP -iTCP -sTCP:LISTEN | awk 'NR>1 {print $9}' | sort -u
docker ps --format "table {{.Names}}\t{{.Ports}}"

# Windows
Get-NetTCPConnection -State Listen | Select-Object LocalAddress, LocalPort
```

**Must avoid**:
- 25, 80, 443, 445, 8080, 8443 — some carriers block these at the line level
- 3306, 6379, 27017 — the default ports of common services
- 53 — needed by split DNS
- 8080 — especially prone to three-way contention (the application backend, the object storage volume, and the tunnel ingress may all want it)

**Decides**: `GATEWAY_HTTP_PORT`, `GATEWAY_HTTPS_PORT`,
and the local port of each application in `routes.tsv`.

---

## 5. Disk and Memory

```bash
df -h ~                       # macOS / Linux
Get-PSDrive C                 # Windows
sysctl -n hw.memsize          # macOS
free -h                       # Linux
```

**Decides**: how many containers can run, where the database goes, whether an external disk is needed.
The database + the upload directory + the object storage usually need **more than 50GB** reserved in total.

---

## 6. Traces of an Existing Reverse Proxy / Port Mapping

```bash
docker ps --format '{{.Names}}\t{{.Ports}}' | grep -E '0\.0\.0\.0'
ps aux | grep -iE 'nginx|caddy|traefik|cloudflared'
```

Other services at home may already be holding 80/443, or a tunnel may already be running.
**These must be mapped out first**, otherwise Phases 2/3 will collide.

---

## 7. Questions Only the User Can Answer

Probing cannot find these; they have to be asked. **Ask them all at once, don't drip-feed.**

> These belong to **Class B (needs the user)** in `00-prerequisites.en.md`.
> How to phrase the questions, what each item has to carry, and how credentials are handed over are all on that page; here we only list the questions themselves.

| Question | Decides |
|---|---|
| Do you have a domain? Which provider hosts the NS? | `DOMAIN`, `DNS_PROVIDER` |
| How many layers of NAT are there at home? (ISP ONT + router = 2 layers) | `SPLIT_DNS_ENABLED` |
| What is the router model? What is its admin address? | How the port mapping is configured |
| Do you plan to use a self-hosted direct connection or a Cloudflare Tunnel? | `ENTRY_MODE` |
| Is the public IP dynamic? | Whether DDNS is needed |
| Are 80/443 reachable from outside? | `TLS_MODE` |
| Which applications are you going to run? Does each one need authentication? | `routes.tsv` |
| Is there an off-site backup target? | `BACKUP_*` |
| Is disk encryption enabled? | Whether unattended operation is possible |

---

## 8. How to Use the Probe Results

Write the results into `homelab.env` as the initial values, then **mark every item that is still uncertain as TODO**.
Before starting execution, the Agent should read the filled-in configuration back to the user once and then continue.
