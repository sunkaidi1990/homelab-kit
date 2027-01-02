# 05 · Split DNS

> English · [中文](05-split-dns.md)

> Goal: let the devices **at home** resolve the domain to the LAN IP and go over the internal
> network directly,
> instead of resolving to the public IP and then bumping into an ISP ONT that does not support NAT
> loopback.

---

## When It Is Needed

```
Can your public IP reach the port you mapped yourself directly from home?
├─ Yes (single NAT, or the upstream NAT supports hairpin NAT) → not needed
└─ No ↓
Do you use Cloudflare Tunnel?
├─ Yes → not needed (the edge resolves correctly, going over the public internet from home is fine too)
└─ No  → needed
```

**Double NAT is the norm for domestic home broadband**: the ISP ONT does the routing + the router
does the routing.
The ONT usually does not support hairpin NAT.

---

## Hard Constraint: It Must Run on the Host Machine

**Docker Desktop's port forwarder does not forward UDP queries coming from LAN sources.**
(TCP is forwarded, UDP is not.)

The consequences of putting it in a container:
- `dig @127.0.0.1` on the host machine works
- `dig @<LAN_IP>` on the host machine may work (it goes through the local forwarding path)
- **not a single query from any device at home gets through**
- **it does not report any error at all**

This is the easiest pitfall to fall into in this whole project (pitfall 1).

---

## Implementation

`templates/lan-dns/main.go` — pure Go standard library, about 300 lines, no external dependencies.

### Behavior

- A domain in the override table → answered directly with the LAN IP, **the upstream is not queried**
- The domains in the override table and their **subdomains** all hit (same semantics as dnsmasq
  `address=`)
- A query outside the override table → **passed through as-is** to the upstream
- Non-A records (AAAA and so on) → return a NOERROR empty answer, **do not use NXDOMAIN**
  (NXDOMAIN makes the client believe the domain does not exist)
- The query log records which address every query came from — **this is the only basis for
  acceptance**

### Override Table Format

```
# one domain=IPv4 per line, lines starting with # are comments
home.example.com=192.168.1.12
```

### Two Byte Traps in a Hand-built Answer

**`RD` is `0x01`, not `0x40`.**

```
out[2] = QR(0x80) | opcode(0x78) | AA(0x04) | TC(0x02) | RD(0x01)
out[3] = RA(0x80) | Z | AD | CD | RCODE
```

When you build the answer by hand, **only change QR and RA**, and keep the RD from the query.
Writing RD as `0x40` changes the opcode, and strict clients drop the packet outright (pitfall 3).

**A query carrying EDNS OPT has `ARCOUNT=1`**, and the answer must zero out NSCOUNT and ARCOUNT,
otherwise the resolver judges it a `malformed message packet` and the phone fails to resolve
outright (pitfall 2).

### Handling AAAA

When a domain in the override table is queried for AAAA, return a NOERROR empty answer.
Test it with Go's resolver: it returns "no such host" instead of timing out.

---

## Installation

### macOS

```bash
sudo sh templates/lan-dns/install-macos.sh
```

Install it as a root LaunchDaemon (`/Library/LaunchDaemons/`),
because it has to bind port 53.

### Windows

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1
```

Install it as a scheduled task with administrator rights (trigger: at computer startup,
tick "Run whether user is logged on or not"), or register it as a Windows service with NSSM.

### The Source Code Is Cross-platform

```bash
cd templates/lan-dns
GOOS=windows GOARCH=amd64 go build -o lan-dns.exe .
GOOS=darwin  GOARCH=arm64 go build -o lan-dns .
```

Not a single line of the business logic has to be changed.

---

## On the Router Side

**DHCP server** → put `<LAN_IP>` in the preferred DNS field, and a public DNS in the alternate DNS
field.

- The field names differ by vendor (one common set is called `dhcpDnsPri` / `dhcpDnsBak`)
- The lease time is usually 120 minutes, and **devices have to renew the lease before they get the
  new DNS** (toggle Wi-Fi once on the phone)
- Fallback: put `0.0.0.0` in both fields
- **Do not touch the "preferred DNS for the WAN port"**: most firmwares forbid a WAN DNS in the same
  subnet as the LAN (pitfall 7)

---

## Acceptance

### Use a Real Resolver, Not Only dig

`dig` is very forgiving, the browser's stub resolver and Go's resolver are not.

`templates/lan-dns/clientcheck/` is a Go self-check tool:

```bash
cd templates/lan-dns/clientcheck
go build -o clientcheck . && ./clientcheck <DNS_IP> <DOMAIN>
```

No expected IP is needed: the tool looks it up in the override table (point it at a table with
`-hosts <file>` or the `LAN_DNS_HOSTS` environment variable; by default it looks at the installed
`lan-dns.hosts` and at `lan-dns.hosts.template` in the repository).
If the domain is not in that table, the override checks are skipped and only the passthrough and
NXDOMAIN checks run.

It checks five things:
1. The overridden domain resolves
2. The subdomain resolves as well
3. Querying A + AAAA together reports no error
4. **A domain outside the override table can still be resolved through passthrough** (do not take the
   upstream down)
5. A domain that does not exist reports `no such host` (which shows the NXDOMAIN passthrough is
   correct)

### Checks at Three Levels

```bash
# 1) resolution on the local machine
dig +short +time=2 @127.0.0.1 <DOMAIN> A

# 2) resolution via the LAN address
dig +short +time=2 @<LAN_IP> <DOMAIN> A

# 3) there are queries from non-local sources in the log   ← only this one counts as "devices at home are using it"
grep 'from <LAN_SUBNET>' $DNS_LOG | grep -v "from <HOST_IP>:"
```

**Check 3 must exclude the traffic generated by the local machine's own `dig`**,
otherwise "the local machine can resolve" gets mistaken for "devices at home are using it".

> The local machine's `dig @its-own-LAN-IP` getting no answer on port 53 is **normal behavior** (a
> forwarding-path problem from the local machine to its own LAN IP), it **does not mean LAN devices
> cannot reach it** (pitfall 4).
> The pass condition must be based on the query log of a real device.

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| Devices at home cannot resolve, the public internet is fine | The DNS runs in a container (pitfall 1) / the lease was not renewed (pitfall 8) / the router was not changed |
| The phone reports a resolution failure while the computer is fine | A strict client (pitfall 2/3) |
| Domains outside the override table cannot be resolved either | The upstream is configured wrongly, or the upstream is blocked |
| A domain in the override table resolves to the public IP | The override table did not take effect, or the TTL has not expired |
| Port 53 conflict | The container is still publishing 53, change the container's mapping to 5354 |
