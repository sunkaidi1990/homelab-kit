# Security and Costs

> Exposing a service to the public internet means moving the attack surface into your home
> network.
> This page lists every cost, **assess them yourself and then decide** — do not assume you do
> all of them.

---

## 1. Exposure Surface

### How many ports have you opened to the public internet?

| Port | Exposed to | Recommendation |
|---|---|---|
| Gateway TLS port (e.g. 9443) | **The whole internet** | This is the only port that has to be public |
| Gateway HTTP port (e.g. 8082) | LAN | **Do not** port-forward it |
| MySQL 3306 | — | **Absolutely do not** map it to the public internet |
| Object storage S3 port | — | **Absolutely do not** map it to the public internet |
| Individual business backend ports | — | **Absolutely do not** map them to the public internet |

### Do Not Publish Backend Container Ports

**Preferred: put the backend container on the `homelab-net` network and let the gateway reach it
by container name, without publishing any port at all.**
This way the backend has no listening point on the LAN at all, and no rule on the gateway can be
bypassed.

```yaml
# Preferred: same network + container name, no published port
services:
  <app>-backend:
    networks:
      - homelab-net          # external network, shared with the gateway
networks:
  homelab-net:
    external: true
```

**When you really do need direct access from the host** (debugging, host scripts), bind
`127.0.0.1`:

```yaml
ports:
  - "127.0.0.1:3003:8080"
```

**Absolutely do not** use `"3003:8080"` — that binds to `0.0.0.0`,
and any device on the LAN (including guest phones and IoT) can connect to the backend directly
and bypass every rule on the gateway.

> **Exception: native services running on the host** (not containers).
> The gateway container can only reach such a service via `host.docker.internal:<port>`,
> and that address is only reachable when the service listens on `0.0.0.0`.
> Such a service **must have its source restricted by the host firewall**, the port alone is not
> enough.

```bash
# macOS: from the LAN, only allow the subnet the gateway is on to access this port
# Windows:
New-NetFirewallRule -DisplayName "homelab app" -Direction Inbound -Protocol TCP -LocalPort 3003 -RemoteAddress 192.168.1.0/24 -Action Allow
```

### The home is one flat network

Home routers do not do client isolation by default. Guest Wi-Fi, IoT devices,
smart speakers and your backends are all in the same broadcast domain.
Having the backends listen only on `127.0.0.1` is the cheapest and most effective isolation.

---

## 2. Credentials

These things usually end up lying around on this machine:

| Credential | What it does | Consequence of a leak |
|---|---|---|
| Cloudflare API Token | Change DNS, issue certificates | The domain gets hijacked |
| Router / ONT admin password | Change port mappings, change DHCP | The whole home network is taken over |
| Database password | Application data | Data leak |
| S3 keys | Object storage read/write | File leak / deletion |
| JWT / AES keys | Forge login sessions / decrypt data | **Any user identity** |
| SSH private key | Get into the NAS / cloud host | Lateral movement |
| Application admin password | Admin console | All data + configuration |
| LLM API Key | Call the model | Charges you money |

### Principles for Handling Them

1. **One credential per purpose**. Do not use a single Cloudflare Token for every domain;
   scope it to your zone, and ask only for `Zone:DNS:Edit` + `Zone:Zone:Read`.
2. **Do not grant it if you do not have to**. If certificate issuance uses the Global API Key
   of `dns_cf`, switch to a scoped Token. Give write permission on DNS records only to the
   records that need it.
3. **File permissions**: `chmod 600` every file that contains keys; the same goes for
   certificate private keys.
4. **Do not commit them to Git**. See the scrub list below.
5. **Password reuse is the biggest mine**. If the router password and the database password
   are the same, the database password effectively lives in the router configuration.
6. **Keep the admin password separate from the database password**. An application admin can
   change the configuration, so whoever gets it can change the database connection.

### Scrub List (check item by item before committing)

```bash
grep -rniE '([0-9]{1,3}\.){3}[0-9]{1,3}' --include='*' . | grep -v '127\.0\.0\.1\|0\.0\.0\.0\|255\.255\.255'
grep -rniE '(password|passwd|secret|token|api[_-]?key|access[_-]?key)\s*[=:]' .
grep -rniE '[a-z0-9-]+\.(vip|com|cn|net|org|io|top|xyz|dev)' .
grep -rn '/Users/\|/Volumes/\|C:\\Users' .
grep -rniE 'wifi|ssid|2\.4G|5G' .
```

The six categories to check:

- [ ] Domains (your primary domain, subdomains)
- [ ] Public IPs, private IPs (non-generic reserved addresses)
- [ ] All passwords / keys / tokens
- [ ] Router and ONT models, management addresses
- [ ] User home directory paths, external volume names (volume names often carry people's names)
- [ ] Wi-Fi SSID

---

## 3. The Real Cost of Autostart on Boot

### Automatic login

**It is not a "convenience" option, it is the precondition for "can this run unattended"**:
Docker Desktop is a GUI application and does not start without a login;
user-level LaunchAgents on macOS are not loaded without a login either.

Cost: **anyone who physically touches this machine's screen can go straight into the desktop** —
credentials, `.ssh`, tokens and browser sessions are all in there.

### Full-disk encryption

With FileVault / BitLocker on, a reboot after a power cut stops at the disk unlock screen,
**the operating system has not started at all**, no network, no services.
So:

| | Full-disk encryption off | Full-disk encryption on |
|---|---|---|
| Automatic recovery after a power cut | Possible | **Impossible** |
| The disk is taken away | Credentials are readable | Credentials are not readable |

**This is a trade-off, not a simple "better".**
Wanting unattended operation means turning full-disk encryption off (plaintext disk);
wanting data safety means accepting that unlocking on site is mandatory.
**Do not describe "automatic login + auto power-on after power loss" as an unattended solution
in your reports.**

### Disabling sleep

Turning sleep off noticeably increases power consumption and heat; on laptop-class devices you
also have to consider battery ageing.
Desktops / small home servers generally do not care.
But mind the **sleep assertion** thing: IDEs and remote-control software hold
`NoIdleSleepAssertion`, and as soon as that process exits the machine sleeps and the public
ingress is cut — the prime suspect for "everything drops at midnight".

---

## 4. Certificates and Transport

- **Do not use self-signed certificates for convenience**. A self-signed certificate has to be
  installed as a root certificate by hand on a phone; every device has to go through it, and
  it easily becomes a breeding ground for bypassing verification.
  Use Let's Encrypt with DNS-01 — the cost is zero.
- **TLS versions**: enable only `TLSv1.2 TLSv1.3`, do not enable `TLSv1`/`SSLv3`.
- **A certificate is public information**. It contains only the domain, not your IP or your
  identity; holding a certificate does not mean holding access rights. The real defense is
  **the application's authentication**.

---

## 5. Application Layer

- **Every backend needs its own authentication**. The gateway only does path dispatch, it is
  not a user system.
- **Do not hang the admin console on a public path prefix**, or at least add a layer of strong
  authentication + an IP allowlist.
- **The upload directory must not be directly accessible as a static directory**. Fetch the
  bytes through the application's file API.
- **Do not put `.env`, database files or backup directories into the gateway's static
  directory**.
- **Limit the upload size** (nginx `client_max_body_size`), so that nobody can fill up the
  disk with large files.

---

## 6. Monitoring

Monitor at least the following; if any one of them goes silent it means "the whole house is
unavailable and you have no idea":

| What to monitor | Type | Explanation |
|---|---|---|
| Gateway health endpoint | HTTP | Returns 200 |
| MySQL | TCP | The port is reachable |
| Object storage | HTTP | A 403 counts as healthy (it means it is serving and requires authentication) |
| Backup log | File | The last line is a success marker |
| Machine reachability | ICMP / TCP | Probe it from the internet |
| Public ingress | HTTP | Probe it from **the internet**, not from the host |

**Monitoring must be done from outside.** Local monitoring only proves the host is alive.

---

## 7. Pre-launch Checklist

- [ ] Only the gateway's one port is open to the public internet
- [ ] All backend ports are bound to `127.0.0.1`
- [ ] The certificate is Let's Encrypt, matches the domain, and has not expired
- [ ] Every public path prefix has authentication
- [ ] Admin interfaces have extra protection
- [ ] Upload size is capped
- [ ] There is no `.env` / database / backup in the static directory
- [ ] All credential files are `chmod 600`
- [ ] Credentials are not reused for each other
- [ ] You know the state of disk encryption, and have decided on that basis whether to enable automatic login
- [ ] Sleep is disabled, and you have confirmed who holds the sleep assertion
- [ ] The backup has run once and you have verified that it **can be restored**
- [ ] It is reachable from outside the home, and also over phone cellular
- [ ] Monitoring probes from the internet and has an alerting channel
- [ ] The Git repository contains no sensitive values
