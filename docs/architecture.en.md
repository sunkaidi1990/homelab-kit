# General Architecture

> The architecture described here is independent of any specific device. Everything tied to
> a personal environment (domain, IP, ports, paths, credentials) is collected into two files,
> `homelab.env` and `routes.tsv`, which the Agent fills in per environment.

## Goals

Run a number of backend services on **one always-on machine at home**, let both family
members and people on the internet reach them, and make this procedure reusable without
re-deriving anything when the machine or the household changes.

## Non-goals

- No pursuit of high availability. A single point is a single point: power loss is power loss.
- No pursuit of network quality beyond free home broadband. Home upstream bandwidth is a hard constraint.
- Not a replacement for a cloud provider's ICP filing, CDN, or WAF capabilities.

---

## Layered Model

```
┌────────────────────────────────────────────────────────────────────────┐
│ Entry layer  router port mapping / Cloudflare Tunnel                   │
├────────────────────────────────────────────────────────────────────────┤
│         Forwards a public port (or domain) into the house              │
├────────────────────────────────────────────────────────────────────────┤
│ TLS layer  Let's Encrypt certificates + DDNS                           │
├────────────────────────────────────────────────────────────────────────┤
│         Syncs the domain and certificate with the public IP            │
├────────────────────────────────────────────────────────────────────────┤
│ Gateway layer  local nginx                                             │
├────────────────────────────────────────────────────────────────────────┤
│         Dispatches one domain + path prefixes to backends              │
├────────────────────────────────────────────────────────────────────────┤
│ Application layer  backends (containers or host processes) + DB + files│
├────────────────────────────────────────────────────────────────────────┤
│ Ops layer  autostart, backup, monitoring, acceptance scripts           │
└────────────────────────────────────────────────────────────────────────┘
```

The point of the layering is: **each layer fails differently, and the troubleshooting order
differs**. Ingress layer down → check port mapping and DNS first; gateway layer down → check
the containers and the nginx config first; application layer down → check the backend logs.
Investigating them together wastes a lot of time.

---

## Decision Tree 1: Public Ingress Option

```
Do you need an independent subdomain for each application?
├─ Yes → Cloudflare Tunnel (one domain rule per application, configured in the Dashboard)
└─ No ↓
Can public 443 be reached directly from outside?
├─ Yes → self-hosted direct, listen on 443 (least work)
└─ No ↓
Do you have a domain?
├─ Yes → self-hosted direct + another port (DNS-01 for the certificate, DNS-only A record)
└─ No → Cloudflare Tunnel (a free subdomain works too) or give up on public ingress
```

### Option A: Self-hosted Direct (`direct`)

```
Public IP:9443 → router port mapping → local nginx :9443 (TLS)
                              └─ http 80 (plaintext on the LAN)
```

- **Advantages**: lowest latency (measured: self-hosted direct 48–183ms, tunnel 955–1605ms);
  no dependency on any third party; path-prefix dispatch means adding an application only
  changes one nginx file.
- **Costs**: you need your own domain; you must issue the certificate yourself (DNS-01);
  you need DDNS when the public IP changes; the carrier may block ports.
- **Certificate**: when 80/443 are unreachable, only **DNS-01** works (verify by editing a
  DNS TXT record). Both HTTP-01 and TLS-ALPN-01 require 80/443 to be reachable.

### Option B: Cloudflare Tunnel (`tunnel`)

```
Public → Cloudflare edge → tunnel client → local http://localhost:<port>
```

- **Advantages**: no public IP needed, no port mapping, no self-signed certificate;
  free subdomain; HTTPS out of the box.
- **Costs**: latency is noticeably higher; Cloudflare must be used as DNS; adding an
  application means configuring one more rule in the Dashboard; the free tier limits the
  number of tunnel connectors (2).

### Key Constraint: The Two Are Mutually Exclusive on the Same Domain

The Cloudflare edge **does not proxy 9443**. So "orange-cloud CNAME → tunnel" and
"DNS-only A record → public IP" cannot coexist on the same domain. Switching is a
**type replacement** (delete the CNAME first, then write the A record), not an addition.

---

## Decision Tree 2: Do You Need Split-horizon DNS (`split-horizon`)?

```
Can your public IP reach the port you mapped, directly from inside the house?
├─ Yes (single NAT, or an upstream NAT that supports hairpin NAT) → no split-horizon DNS needed
└─ No ↓
Do you use Cloudflare Tunnel?
├─ Yes → not needed (the domain is resolved at the edge; going out over the public path from home is fine)
└─ No → split-horizon DNS is needed
```

**Why it is needed**: the carrier's ONT usually does not support NAT loopback (hairpin NAT).
After a home device resolves to the public IP and connects back, the traffic hits the ONT
and is dropped. Split-horizon DNS makes home devices resolve the domain to the **LAN IP**
and go straight over the internal network.

**Split-horizon DNS must run on the host, not in a container.**
Docker Desktop's port forwarder forwards TCP from LAN sources but **does not forward UDP** —
if it is put in a container, `dig` on the host gets an answer while not a single query from
any LAN device arrives, and no error is reported at all. This is the pitfall this project is
most likely to fall into.

The split-horizon DNS implementation lives in `templates/lan-dns/`; it is pure Go standard
library, about 300 lines, and behaves like dnsmasq's `address=`: the domains in the override
table and their subdomains all match, and every other query is passed through to the
upstream unchanged.

---

## Decision Tree 3: Which Layer Should Hold the Files

```
Does your application ship its own local file service (and can it be changed to write to local disk)?
├─ Yes → write to disk. Zero client changes, prefer this.
└─ No ↓
Does your application only speak the S3 protocol?
├─ Yes → S3-compatible object storage such as SeaweedFS
└─ No → change the application (preferred) or use a file gateway to do the S3 translation
```

**The decision hinges on what form of URL the application returns**:

- It returns a **relative path** (e.g. `/api/files/abc123`) → it can be switched to on-disk
  storage smoothly, with no client change.
- It returns an **absolute object-storage URL** (e.g. `https://oss-cn-x.aliyuncs.com/...`) →
  after switching to on-disk storage the client must go through the application's own file API.

**Signature compatibility is a hard constraint**: SeaweedFS only implements SigV2 / SigV4,
and **does not support Aliyun OSS V1 (HMAC-SHA1) signatures**.
Connecting directly with `aliyun-sdk-oss` is guaranteed to return 403, so you must switch to
an S3 SDK such as boto3 / aws-sdk-java v2.

---

## Path-prefix Routing Conventions

One domain carries multiple applications, distinguished by path prefix:

| Prefix | Points to | Mode |
|---|---|---|
| `/api/` | home management backend | prefix |
| `/ai-api/` | AI butler backend | prefix |
| `/sa-api/` | startup assistant backend | strip |
| `/downloads/` | static installer directory | strip |

### The Two `proxy_pass` Forms

- **`prefix` mode** (the backend ships its own context-path):
  `location /app` (no trailing slash) + `proxy_pass http://upstream;`
  (**without the trailing slash**) — the prefix is passed through as-is and the backend
  absorbs it.
- **`strip` mode** (the backend has no context-path):
  `location /app/` (**with the trailing slash**) + `proxy_pass http://upstream/;`
  (**with the trailing slash**) — nginx strips the prefix before forwarding.

**Both slashes must be present, or both must be absent.**
When `proxy_pass` carries a URI part, nginx replaces the matched location prefix with it,
so adding the trailing slash only to `proxy_pass` leaves the backend with `//api/hello`.

**Mixing the two causes 404s or duplicated path segments.** At deployment time it must match
the backend's actual configuration — do not guess.

### Once a Prefix Is Set, Do Not Change It

The client base URL is **compiled into the installer package**.
Changing a prefix means every user has to upgrade the package, and old versions
**silently point at the wrong path** — what users see is "the API returns 404", not
"the address changed".

---

## Port Allocation Rules

| Port | Purpose |
|---|---|
| 53 | split-horizon DNS (host) |
| 3306 | MySQL (host) |
| 3000–3099 | business backends |
| 4000–4099 | backends without context-path |
| 8082 | gateway plaintext LAN ingress |
| 9443 | gateway public TLS ingress |
| 8333 / 8888 / 9333 / 8080 | S3 / filer / master / volume |

**Avoid these ports**: 25, 80, 443, 445, 8080, 8443 (blocked at the carrier line level in
some regions), plus common service default ports such as 3306, 6379, and 27017.

**The gateway's 8080 is easily contested** (business backends, the object-storage volume and
the tunnel ingress may all want it), so list what is already taken before picking a port:

```bash
docker ps --format "table {{.Names}}\t{{.Ports}}"
```

---

## Data Flow and Trust Boundaries

```
                    ┌───────────────┐
   Public internet ▶│ Router NAT     │  ← the only public exposure
                    └───────┬───────┘
                            │ allow exactly 1 port
                    ┌───────▼───────┐
   LAN devices     ▶│ Host nginx     │  ← trust boundary for home devices
                    └───────┬───────┘
                            │
              ┌─────────────┼─────────────┐
              ▼             ▼             ▼
          Backends  Split-horizon DNS   MySQL
```

Three things must be clear:

1. **The router is the only public exposure.** Every device at home sits on the same flat
   LAN, so if a backend container is published to `0.0.0.0`, any device on the LAN can
   connect to it directly — including guest phones and IoT devices. **The preferred approach
   is to put the backend container on the `homelab-net` network and not publish any port at
   all**, with the gateway reaching it by container name; if you really do have to publish a
   port, bind `127.0.0.1`.
   Native services running on the host are the exception (`host.docker.internal` is only
   reachable when the service listens on `0.0.0.0`), and such services have to have their
   source restricted by the host firewall.
2. **Split-horizon DNS runs on the host, occupies port 53, and runs as root.**
   Every device in the LAN uses it by default. That is itself a "anyone can change the
   resolution" attack surface, so only administrators should edit the override table.
3. **All credentials live on this machine**: database passwords, the Cloudflare token,
   S3 keys and the JWT secret all sit in the host filesystem. So this machine's disk
   encryption and login password strength are the floor of the whole solution's strength.

---

## Failure Modes at a Glance

| Symptom | Most likely layer | Check first |
|---|---|---|
| Not reachable from the internet, fine on the LAN | ingress layer | Is the port mapping still there? Where does DNS resolve? Did the public IP change? |
| Not reachable from the LAN either | gateway layer | Are the containers running? Has the nginx config passed `nginx -t`? |
| Gateway returns 404 | gateway layer | Do the `proxy_pass` trailing slash and the backend context-path line up? |
| Home devices cannot reach it, the internet can | DNS layer | Double NAT without split-horizon DNS? Have the devices renewed their lease? |
| The chat UI hangs and never moves | gateway layer | Is SSE buffering off? Look at time to first byte, not just total duration |
| Everything drops at midnight | ops layer | Is sleep disabled in the power settings? Which process is holding the sleep assertion? |
| Nothing comes up at all after a power outage | ops layer | Full-disk encryption (FileVault/BitLocker) is stuck on the unlock screen |
| All clients suddenly fail | DNS layer | Did the DNS record change? Old clients still point at the old address |
