# Verification Methodology

> The only statement this project does not accept is "I configured it, so that is how it is".
> Every conclusion must come from an actual probe, and **must point to one piece of evidence
> from a non-local source**.

---

## 1. Evidence Chain

```
Layer 1  Configuration   the file contains the correct values
Layer 2  Process         the service is running, the port is listening
Layer 3  Local host      a local curl gets the expected response
Layer 4  Other host      another device / network stack gets the expected response   ← only this layer counts
```

**Verifying only up to layer 3 and declaring "it is fixed" is the most common mistake.**
The case where the host works but the LAN does not is extremely common in practice, and it
reports no error at all.

Sources of layer 4 evidence, ranked by trustworthiness:

| Source | Trustworthiness | Explanation |
|---|---|---|
| Non-local sources in the DNS query log | High | Proves LAN devices really are using this DNS |
| LAN client requests in the gateway access log | High | Proves the request really arrived and returned 200 |
| A real phone / computer browser or app | High | End to end, but hard to automate |
| Probing the host port from another network stack | Medium | Approximates an external client, surfaces problems early |
| Hitting the public address from a machine outside the home | High | The only way to verify the public path |

---

## 2. Layered Verification Checklist

### L0 Environment

- [ ] The host can reach the internet and its egress public IP can be looked up (**use a domestic service**, see pitfall 6)
- [ ] The Docker engine is running (`docker info`)
- [ ] Hostname resolution works (`ping` or `dig` any domain)
- [ ] Sleep is disabled (`pmset -g custom` / `powercfg /requests`)

### L1 Host Services

- [ ] MySQL is listening on 3306 and root can log in
- [ ] The business database and user are created, with correct grants
- [ ] Object storage (if used) is listening on the S3 port
- [ ] Split-horizon DNS (if needed) is listening on 53
- [ ] Every item is checked with a **functional probe**, not "is the port there":
      a daemon started as root has its socket invisible to a non-root `lsof`

### L2 Gateway (plaintext on the LAN)

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8082/healthz
```

- [ ] Returns 200
- [ ] Every path prefix hits the correct backend (call one authenticated endpoint per prefix)
- [ ] The wrong backend is not pulled in (a wrong path prefix makes the backend return 404)

### L3 Split-horizon DNS (if enabled)

```bash
# Local resolution
dig +short +time=2 @127.0.0.1 <domain> A

# Resolution via the LAN address
dig +short +time=2 @<LAN_IP> <domain> A

# Are there queries from non-local sources in the log
grep 'from <LAN_SUBNET>' <DNS_LOG> | grep -v "from <HOST_IP>:"
```

- [ ] The domains in the override table resolve to the host's actual IP (**if the IP drifted, this goes red**)
- [ ] There are queries from non-local sources in the log ← **this is the item that counts as "home devices are using it"**
- [ ] The domains in the override table and their subdomains all match
- [ ] Domains outside the override table resolve normally (do not take the upstream down)
- [ ] A non-existent domain returns NXDOMAIN instead of a timeout
- [ ] An AAAA query returns NOERROR with an empty answer, not NXDOMAIN
      (NXDOMAIN makes clients think the domain does not exist)

**Verify with a real resolver, not only with `dig`**: `dig` is forgiving, while the browser's
stub resolver and Go's resolver are not. The Go self-check tool in
`templates/lan-dns/clientcheck/` exists exactly for this
(no expected IP is needed — it looks it up in the override table).

### L4 LAN Client

- [ ] A phone (toggle Wi-Fi once to force a lease renewal) can open `https://<domain>:<port>/`
- [ ] The phone goes over the LAN IP, not the public IP
      (check the client IP in the gateway access log, or in the DNS log)
- [ ] The client can download files, upload files, and call authenticated endpoints

### L5 Public End-to-End

**It must be tested from a machine outside the home.** The public path cannot be tested from
home (the ONT has no NAT loopback).

```bash
# On another machine (cloud host / off-site NAS / phone cellular)
curl -s -o /dev/null -w '%{http_code}\n' https://<domain>:<port>/healthz
```

- [ ] Returns 200
- [ ] The certificate chain is valid, matches the domain, and has not expired
- [ ] Time to first byte is reasonable (for streaming endpoints see pitfall 15)

---

## 3. Verification Script

```bash
bash scripts/verify-home-path.sh                    # macOS / Linux
powershell -File scripts\verify-home-path.ps1        # Windows
```

It does four things:

1. **Host split-horizon DNS**: is the process running? Do `dig @127.0.0.1` and `dig @<LAN_IP>`
   resolve consistently? Does public resolution give the public IP (which shows split-horizon
   is in effect)?
2. **Probing the host's published port from the container network stack** — this is the most
   effective way to approximate an "external LAN client", and it surfaces "works locally but
   not on the LAN" early.
3. **Whether there are queries from non-local sources in the DNS log** — the host's own `dig`
   traffic must be excluded, otherwise "the host can resolve it" gets mistaken for "home
   devices are using it".
4. **Gateway health**.

**A non-zero exit code means there are hard failures.** "To be verified" items mean the
evidence is insufficient and a human has to fill it in.

> On Windows you are verifying something else: whether the PowerShell scripts themselves
> are correct and runnable. Three layers (parse / parity with the bash version / on the
> real machine) — see [Verifying on Windows](windows-verification.en.md).

---

## 4. Minimal Regression for Every Change

| Change type | At least re-run |
|---|---|
| Change the nginx config | L2 + L4 |
| Change the DNS config / override table | L3 + L4 |
| Change the port mapping | L4 + L5 |
| Change the DNS record | L3 + L5 (**and confirm the handling plan for old clients**) |
| Replace the certificate | L5 |
| Change the backend | L2 + L4 |
| Release a new version (swap the artifact) | the probe the release script does by itself + L4 (**no client rebuild needed if the prefix did not change**) |
| Change autostart / power settings | **do one real reboot**, then run L5 from outside the home 10 minutes later |

**After any network/ingress change, always run the verification script**,
and the conclusion must be accompanied by one piece of measured evidence from a non-local
source.
