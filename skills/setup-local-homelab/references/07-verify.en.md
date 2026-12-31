# 07 · Acceptance

> English · [中文](07-verify.md)

> **The only standard of acceptance: measured evidence from a non-local source.**
> A curl that works on the host machine itself does not count.

---

## Evidence Chain

```
Layer 1  Configuration   the file contains the correct values
Layer 2  Process         the service is running, the port is listening
Layer 3  Local host      a local curl gets the expected response
Layer 4  Remote client   another device / network stack gets the expected response   ← only this layer counts
```

Sources for layer 4, by trustworthiness:

| Source | Trustworthiness |
|---|---|
| Non-local source queries in the DNS log | High |
| LAN client requests in the gateway access log | High |
| A real phone's browser / app | High |
| Probing the host machine port from another network stack | Medium |
| Hitting the public address from a machine outside the home | High (the only way to verify the public path) |

---

## Layered Checklist

### L0 Environment

- [ ] The machine can reach the internet, and the egress public IP can be looked up (**use a domestic service**)
- [ ] The runtime engine is running (`docker info`)
- [ ] DNS resolution works
- [ ] Sleep is disabled, and no unexpected process is holding off a sleep assertion

### L1 Host Services

- [ ] MySQL is listening on 3306 and root can log in
- [ ] The business database and user are created, with correct grants
- [ ] Object storage (if used) is listening on the S3 port
- [ ] Split DNS (if needed) is listening on 53
- [ ] Every item is checked with a **functional probe**, not "is the port there" —
      a daemon started as root has its socket invisible to a non-root `lsof`

### L2 Gateway (plaintext on the LAN)

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<GATEWAY_HTTP_PORT>/healthz
```

- [ ] 200
- [ ] Every path prefix hits the correct backend
- [ ] The wrong backend is not pulled in

### L3 Split DNS (if enabled)

```bash
dig +short +time=2 @127.0.0.1 <DOMAIN> A
dig +short +time=2 @<LAN_IP> <DOMAIN> A
grep 'from <LAN_SUBNET>' $DNS_LOG | grep -v "from <HOST_IP>:"
```

- [ ] The domains in the override table resolve to the host machine's **actual** IP (if the IP drifted, this goes red)
- [ ] There are **non-local source** queries in the log ← this is the item that counts as "devices at home are using it"
- [ ] Subdomains hit as well
- [ ] Domains outside the override table resolve through passthrough
- [ ] A non-existent domain returns NXDOMAIN instead of a timeout
- [ ] An AAAA query returns NOERROR with an empty answer, not NXDOMAIN

**Accept with a real resolver** (`templates/lan-dns/clientcheck/`),
do not rely on `dig` alone.

### L4 LAN Client

- [ ] A phone (toggle Wi-Fi off and on once to force a lease renewal) can open the entry point
- [ ] The phone goes over the LAN IP (check the client IP in the gateway access log)
- [ ] It can download files, upload files, and call an authenticated endpoint

### L5 Public End to End

**It must be hit from a machine outside the home.**

```bash
# on a cloud host / an off-site NAS / a phone's cellular connection
curl -s -o /dev/null -w '%{http_code}\n' https://<DOMAIN>:<HTTPS_PORT>/healthz
```

- [ ] 200
- [ ] The certificate chain is valid, the domain matches, and it has not expired
- [ ] The time to first byte is reasonable (for streaming endpoints see pitfall 15)

---

## Script

```bash
bash scripts/verify-home-path.sh
```

It checks four things:
1. The host machine's split DNS: is the process running? Do `dig @127.0.0.1` and `dig @<LAN_IP>`
   resolve consistently? Does public resolution give the public IP (which shows the split is
   working)?
2. **Probing the host machine's published port from the container network stack** — it approximates an
   "external LAN client" and surfaces "the host machine works but the LAN does not" early.
3. **Whether there are non-local source queries in the DNS log** — the host machine's own dig
   traffic must be excluded.
4. Gateway health.

A non-zero exit code means there is a hard failure. "To be verified" means the evidence is
insufficient and it has to be filled in by hand.

---

## Two Measurement Traps You Must Know

### Testing the Public Ingress from the Host Machine Always Times Out

The host machine's preferred DNS is usually the router / ISP ONT, so the domain resolves to the
public IP, while the upstream NAT does not support loopback.

```bash
# wrong: code=000 is guaranteed
curl -s -o /dev/null -w '%{http_code}\n' https://<DOMAIN>:<HTTPS_PORT>/healthz

# right: pin the LAN IP
curl -s -o /dev/null -w '%{http_code}\n' \
  --resolve <DOMAIN>:<HTTPS_PORT>:<LAN_IP> \
  https://<DOMAIN>:<HTTPS_PORT>/healthz
```

**A real public end-to-end test must be run from outside the home** (pitfall 44).

### The Host Machine Not Answering `dig @its-own-LAN-IP` Does Not Mean the LAN Is Down

This is a forwarding-path problem from the host machine to its own LAN IP.
**Before changing the router's DNS you must verify with a real device** (pitfall 4).

---

## Change → Minimum Regression

| Change | At least re-run |
|---|---|
| Change the nginx configuration | L2 + L4 |
| Change the DNS / override table | L3 + L4 |
| Change the port mapping | L4 + L5 |
| Change the domain records | L3 + L5 (**and confirm the plan for the old clients**) |
| Replace the certificate | L5 |
| Change the backend | L2 + L4 |
| Change autostart / power | **really reboot once**, then hit L5 from outside the home after 10 minutes |

---

## Verifying the Script Itself (Independent of Deployment)

After changing a `.ps1`, first prove it is correct, then talk about deployment:

```bash
bash scripts/verify-ps-syntax.sh    # syntax parsing + UTF-8 BOM check (no need to install PowerShell)
bash scripts/verify-ps-parity.sh    # byte-by-byte comparison of the bash and PowerShell renderers
```

**Windows-only behaviour (registering a scheduled task, binding port 53, firewall rules) can only be verified on a real machine.**
See `docs/windows-verification.en.md` for the command-by-command list.
