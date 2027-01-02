# Pitfall Library

> Every entry is a failure that actually happened, written up with **symptom, root cause, how to
> confirm, how to fix**.
> The format is fixed, so that an Agent can search it directly.

---

## 1. Network and DNS

### 1. Docker Does Not Forward UDP from LAN Sources

**Symptom**: the DNS service configuration inside the container is all correct, it listens on
`0.0.0.0:53`, and `dig @127.0.0.1` on the host also resolves, but **no device at home can
resolve anything**; switch to 5G and it works. No error is reported at all.

**Root cause**: Docker Desktop's port forwarder forwards LAN sources for **TCP**,
but **does not forward UDP**. A containerized dnsmasq never receives the queries from home devices.

**How to confirm**:
```bash
# The host's own dig gets an answer, but the log has no queries from LAN devices
grep 'from 192\.168\.0\.' /var/log/lan-dns.log | grep -v 'from <HOST_IP>:'
# empty → no LAN device has ever reached this DNS
```

**Fix**: **every service that home devices use belongs on the host** (root LaunchDaemon /
Windows service), not in Docker.

---

### 2. A Hand-written DNS Answer Is Judged malformed by the Resolver

**Symptom**: the phone fails to resolve directly, while desktop `dig` works fine.

**Root cause**: `dig` is forgiving, the browser's stub resolver and Go's resolver are not.
A query carrying EDNS OPT has `ARCOUNT=1`, and the hand-built answer did not zero out
NSCOUNT/ARCOUNT.

**Fix**: in the answer, zero out `out[8..9]` (NSCOUNT) and `out[10..11]` (ARCOUNT).

---

### 3. A Hand-written DNS Answer Returns `opcode: RESERVED8` and Strict Clients Drop the Packet

**Symptom**: the DNS answer comes back, but the client discards it as an invalid packet, which
shows up as "it spins forever".

**Root cause**: the RD bit was written into octet2 as `0x40`.
`out[2]` is `QR(0x80) | opcode(0x78) | AA(0x04) | TC(0x02) | RD(0x01)`,
and **RD is `0x01`**. `0x40` is a reserved bit in the opcode area.

**Fix**: only change QR (`out[2] |= 0x80`) and RA (`out[3] |= 0x80`),
leave the other bits as they are, and do not touch the opcode bits.

---

### 4. The Host Does Not Answer on Port 53 for `dig @its-own-LAN-IP`

**Symptom**: on the host itself, querying your own DNS by the LAN address finds nothing, while
`127.0.0.1` works.

**Root cause**: a forwarding-path problem from the host to its own LAN IP.

**Important**: **this does not mean LAN devices cannot reach it**. Before changing the router
DNS you must verify with a real device; do not decide that the service is broken just because
the host itself cannot query it.

---

### 5. The ONT Does Not Support NAT Loopback

**Symptom**: home devices time out when accessing the port mapped to your own public IP, while
access from the internet is fine.

**Root cause**: double NAT, the ONT does not do hairpin NAT.

**Fix**: split-horizon DNS — make home devices resolve the domain to the LAN IP.
See pitfall 1.

---

### 6. The Public IP You Looked Up Does Not Work

**Symptom**: the DNS record points at an IP, but that IP is not your home.

**Root cause**: on some lines the overseas egress goes through a transparent proxy, so the source
IP that shows up is the proxy address.

**How to confirm**: look it up with a domestic service (`myip.ipip.net`, `ip.3322.net`),
or read the WAN port information from the ONT directly. **Do not trust overseas IP lookup
services.**

---

### 7. The Router's "Preferred DNS for the WAN Port" Refuses a LAN IP

**Root cause**: some consumer router firmwares forbid a WAN DNS in the same subnet as the LAN.

**Fix**: only change the DNS field of the DHCP server, do not touch the WAN port DNS.

---

### 8. After Changing the Router DHCP DNS, Devices Still Use the Old One

**Root cause**: the DHCP lease is 120 minutes; devices have to renew the lease before they get
the new DNS.

**Fix**: toggle Wi-Fi once on the phone to force a lease renewal.

---

### 9. Under Double NAT the Port Mapping Was Only Done on One Layer

**Symptom**: not reachable from the internet, although the rule in the router's admin page looks
correct.

**Root cause**: the ONT is doing NAT as well, and the router's mapping target is unreachable at
the ONT layer.

**Fix**: **configure both the ONT and the router layers**. The common approach is to DMAT the
inbound port on the ONT to the router, and let the router map it to the machine on the LAN.

---

### 10. A Hard-coded LAN IP in the Port Forwarding Breaks Completely After DHCP Drift

**Symptom**: after a power cut and reboot, both the public ingress and the LAN ingress are dead,
while the service itself is perfectly fine.

**Root cause**: the router's port forwarding rule hard-codes the LAN IP (e.g. `192.0.2.11`),
but after the power-cut reboot DHCP handed this machine a different address (e.g.
`192.0.2.12`). The rule is still there, but it no longer points at this machine.

**How to confirm**:
```bash
ipconfig getifaddr en0    # the current actual address
```

Compare it with the router's port forwarding target and the DHCP static binding — all three.

**Fix (by priority)**:
1. Set a **DHCP static binding** for this machine on the router (MAC → fixed IP), to eliminate
   drift at the root;
2. Use the same static IP as the port forwarding target;
3. Or make the forwarding rule go through the router's UPnP / automation interface and update it
   dynamically based on the current IP;
4. On top of that, add a self-healing script that rewrites the forwarding rule automatically
   after the IP changes.

> **Note**: the "Private Wi-Fi Address (random MAC)" feature of Wi-Fi turns the MAC itself into a
> random value, so the static binding can no longer hold. To keep the static binding you have to
> turn the random MAC off, at the cost of some privacy (macOS shows a "privacy warning", which
> is expected).

---

---

## 2. Gateway and nginx

### 11. After Editing the Mounted nginx Config, the Container Still Has the Old One

**Symptom**: the host file has already been changed, but `wc -l` inside the container is a dozen
lines short and stops in the middle of a word (`ssl_sessio`); `nginx -t` reports
`unexpected end of file`, while the line number points at a line whose content is not broken at
all.

**Root cause**: on Docker Desktop, the bind-mount behavior of a **single file** differs from that
of a directory mount. Directory mounts sync in real time; after an in-place rewrite on the host
side, a single-file mount may still hold a half-written old copy in the container. Copying to a
new file and then `mv`-ing over it (changing the inode) **does not help** either.

**How to confirm** (do not guess, compare the line counts):
```bash
$DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
wc -l ./nginx-gateway.conf
```

**Fix**: **recreate the container** so that the mount is re-established.
```bash
$DOCKER compose up -d --force-recreate gateway
```
After the recreation, run `nginx -t` first to confirm that the complete file was read. The cost
is a few seconds of gateway downtime, so before changing the config, pre-validate it with
`nginx -t` in a throwaway container.

---

### 12. Gateway 404 or Duplicated Path

**Root cause**: the trailing slash of `proxy_pass` does not line up with whether the backend has
a context-path.

| Backend situation | location | proxy_pass | Effect |
|---|---|---|---|
| Ships its own context-path (e.g. `/api`) | `location /app` (no trailing slash) | `proxy_pass http://upstream;` (**no trailing slash**) | The prefix is passed through as-is |
| No context-path | `location /app/` (**with trailing slash**) | `proxy_pass http://upstream/;` (**with trailing slash**) | The prefix is stripped |

**Both slashes must be present, or both must be absent.**
When `proxy_pass` carries a URI part, nginx uses it to replace the matched location prefix;
adding the trailing slash only to `proxy_pass` while the location does not have one leaves one
extra slash after the prefix has been replaced:

```
/app/api/hello  ->  the backend receives //api/hello   (the backend usually does not
recognize it and returns 404 directly)
```

**How to confirm**: have the backend echo back the path it received (`$request_uri`), and check
whether the double slash is there.

**Fix**: match the backend's actual configuration, do not guess.

---

### 13. nginx Absolute Redirect Drops the Port

**Symptom**: browsing to `https://host:9443/app` gets redirected to `https://host/app`, and then
hangs.

**Root cause**: nginx's 301/308 absolute redirect drops non-standard ports.

**Fix**: for public paths write both `location = /prefix` and `location /prefix/`,
and **do not 301 to the version with the slash**.

---

### 14. After Changing a Path Prefix, the Browser Still Uses the Cached Old 301

**Symptom**: the configuration has already been changed, but the browser still jumps to the old
place.

**Root cause**: 301/308 are cached by browsers by default, for a long time.

**Fix**: explicitly disable caching for paths related to the login session:
```nginx
proxy_hide_header Cache-Control;
add_header Cache-Control "no-store" always;
```

---

### 15. An AI Streaming Endpoint Looks Frozen

**Symptom**: an endpoint that returns token by token makes the frontend spin forever, and then
all the content appears at once.

**Root cause**: nginx defaults to `proxy_buffering on`, which holds the answer back until the end.

**Fix**:
```nginx
proxy_buffering off;
proxy_cache off;
chunked_transfer_encoding off;
proxy_read_timeout 300s;
```

**Acceptance must not look only at the status code, it must look at time to first byte**: a true
stream should have its first byte in tens of milliseconds, then continuous increments, with the
total duration equal to the model generation time. If the time to first byte equals the total
duration, it is still buffering.

---

### 16. WebSocket Treats Ordinary Requests as an Upgrade Too

**Root cause**: writing `proxy_set_header Connection "upgrade"` directly.

**Fix**: use a map; the `map` at the httpt layer provides the variable:
```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
```

Then `proxy_set_header Connection $connection_upgrade;`

---

---

## 3. Certificates and DNS Records

### 17. acme.sh Fails Mysteriously and Exits

**Symptom**: the renewal script reports an error and exits, but the certificate is actually
already the latest one.

**Root cause**: acme.sh returns **exit code 2** when "the certificate already exists and the
renewal time has not come", which is not a failure.

**Fix**: do not write `|| exit 1`; explicitly distinguish 0 from 2.

---

### 18. Switching to an A Record Is Blocked

**Symptom**: you want to add an A record to the same domain, and the DNS provider reports an
error.

**Root cause**: a CNAME with the same name already exists (pointing at the tunnel). DNS records
are a **type replacement**, and a CNAME with the same name must be **deleted first** before the
A record can be written.

**Fix**: delete the CNAME → wait for the TTL to expire → write the DNS-only A record.

---

### 19. The Cloudflare Edge Does Not Proxy 9443

**Symptom**: after switching the domain to a DNS-only A record, going through 443 does not work,
while going through 9443 works fine.

**Root cause**: the Cloudflare edge only proxies standard ports. 9443 must be a DNS-only direct
connection.

**Fix**: "orange-cloud CNAME → tunnel" and "DNS-only A → public IP" are **mutually exclusive on
the same domain**; pick one.

---

### 20. After Switching DNS All Old Clients Fail

**Symptom**: after changing the domain record, everyone's app at home loses connection at the
same time.

**Root cause**: the client address is `https://domain:9443`; the meaning of the domain changed
(from a tunnel CNAME to an A record) but the old packages do not update.

**Fix (the order cannot be reversed)**:
1. Release the new package first (the base URL points at the new address);
2. Wait until the users have installed it;
3. Only then switch the DNS record.

To keep the old packages alive during the transition, additionally leave an old ingress in place,
and remove it only after confirming that nobody is using the old packages.

---

---

## 4. Storage

### 21. A Container Cannot Reach a Service on the Host

**Root cause**: inside the container, `127.0.0.1` is the container itself, not the host.

**Fix**: use `host.docker.internal`.
It works natively on Docker Desktop (macOS / Windows);
Linux Docker Engine needs `extra_hosts: ["host.docker.internal:host-gateway"]`.

---

### 22. An S3 Client Connecting Directly to Object Storage Returns 403

**Symptom**: the request arrives and authentication is requested, but the original SDK still
fails.

**Root cause**: the signing method is incompatible. SeaweedFS only implements SigV2 / SigV4,
and **does not support Aliyun OSS V1 (HMAC-SHA1) signatures**.

**Fix**: switch to an S3 SDK (boto3 / aws-sdk-java v2), set region to `us-east-1`,
and use `path` as the addressing style.

---

### 23. The Object Storage Port Actually Listens on Every Interface

**Symptom**: the S3 endpoint can be reached from other machines on the LAN, and only the
credentials hold it back.

**Root cause**: `weed mini -ip=127.0.0.1` **only changes the advertised address**,
while it actually binds every interface.

**Fix**: restrict the source IP in the firewall, do not rely on the startup flag.

---

### 24. After Migrating from OSS to Local Storage the Files Do Not Match

**How to confirm**: compare the sha256 of the files on disk line by line with the sha256 recorded
in the database.

**Fix**: do the migration in two stages, with object storage in between:
`OSS --(oss2 read → S3 SDK SigV4 write)--> S3 --(write to disk by objectKey + sha256 reconciliation)--> local disk`.
The objectKey rule has to stay consistent, otherwise the migrated files cannot be claimed by the
application directly.

---

---

## 5. Runtime and System

### 25. A GUI-launched Process Fails to Call the Tailscale CLI

**Symptom**: `tailscale status` works in a terminal,
but calling it from a GUI app (a SwiftUI app, a LaunchAgent, a background task) reports
"Tailscale GUI failed to start", and the caller concludes that "Tailscale is not running".

**Root cause**: on macOS, when the `TERM` environment variable is missing, the Tailscale CLI
**does not connect to the local daemon, but tries to bring up the GUI and fails**.
GUI apps are started by LaunchServices/Finder and have no `TERM` in their environment; a terminal
always has it.

**Fix**: set it explicitly in the child process environment:
```swift
if (env["TERM"] ?? "").isEmpty { env["TERM"] = "xterm-256color" }
```

**How to verify** (do not verify with the terminal's `open`, that passes the terminal's `TERM`
in):
```bash
env -u TERM open /Applications/YourApp.app
ps -Eww -p <pid> | tr ' ' '\n' | grep -c '^TERM='   # should be 0
```

---

### 26. Swift `Process` Hangs Forever / Pipe Deadlock

**Symptom**: the function that calls the external command never returns.

**Root cause** (two independent problems):
1. **Reading stdout to EOF first, then calling `waitUntilExit()`, with no timeout** —
   if the child process wants to write stderr, the stderr pipe fills up and blocks, the child
   does not exit, and stdout never reaches EOF.
2. Reading stdout and stderr **sequentially** instead of concurrently — as soon as one pipe
   fills up to 64KB, they deadlock each other.

**Fix**: read stdout / stderr **concurrently**, add a watchdog timeout,
and on timeout call `terminate()` first, then `SIGKILL` 2 seconds later.

---

### 27. The Menu Bar Network Icon Turns Into an Error State, but the Network Is Fine

**Symptom**: the Wi-Fi icon turns into an exclamation-mark/antenna shape, while System Settings
shows "connected".

**Root cause**: an old IP alias is left over on the interface (left over from
`ifconfig en0 -alias`). A DHCP renewal **does not clear it**. The system prefers that old
address, cannot find the matching gateway, and therefore decides there is "no IP address".

**How to confirm**:
```bash
ifconfig en0 | grep 'inet '
```

**Fix**:
```bash
sudo ifconfig en0 -alias <staleIP>
# let DHCP request a new address again if necessary
sudo ipconfig set en0 DHCP
```

---

### 28. `networksetup -getairportnetwork` Wrongly Reports "Not Connected to a Wireless Network"

**Root cause**: on macOS, without the "Location" permission the SSID is masked and the command
returns a misleading result.

**Fix**: use `system_profiler SPAirPortDataType` to see the real state.

---

### 29. After a Power-Cut Reboot the Machine Does Not Come Up At All

**Symptom**: the machine has power, but neither SSH nor remote control can connect, as if it had
never booted.

**Root cause**: with full-disk encryption (FileVault / BitLocker) on, the machine stops at the
disk unlock screen, **the operating system has not started at all**, no network and no services
whatsoever.

**Fix**: the only option is to type the password on site. **This cannot be bypassed by
configuration.**
State it honestly in the documentation: with full-disk encryption enabled, "unattended recovery
after a power cut" is impossible.

---

### 30. Assuming Automatic Login Means Unattended Operation

**Root cause**: with full-disk encryption enabled, automatic login only saves the second password
entry; the disk unlock step still cannot be skipped.

**Fix**: state the boundary honestly when reporting.
"Auto power-on after a power cut + automatic login" is only genuinely unattended when the **disk
is not encrypted**.

---

### 31. Logged In, but DDNS, Port Self-healing and Object Storage Did Not Run

**Root cause**: on macOS, the things in the user-level `~/Library/LaunchAgents/`
are **not loaded without a login**.

**Fix**: turn on automatic login, or move the services that must run at boot into
`/Library/LaunchDaemons/`.

---

### 32. Not a Single Container Came Up

**Root cause**: automatic login is off → Docker Desktop is a GUI application and does not start →
the engine does not start.

**Fix**: turn on automatic login first, then look at the containers.

---

### 33. The Database Starts and Exits, and the Log Repeatedly Reports the Port in Use

**Symptom**: bind failures keep appearing in the log.

**Root cause**: the instance you started by hand is still alive, and the new service manager
started another one; the two fight over the same port.

**Fix**: shut the old process down properly first, then let the service manager take over.
The order cannot be reversed — letting the manager take over directly leaves an orphan instance
holding the port.

---

### 34. The Service Manager Shows `-`

**Root cause**: the definition file was written, but **the load command was never executed**.

**Fix**: execute the load (macOS: `launchctl bootstrap`;
Windows: `Register-ScheduledTask`), then confirm the PID in the list is not `-`.

---

### 35. Everything Is Down on the Internet After Midnight

**Symptom**: in the morning none of the services at home can be reached, while the machine itself
is still alive.

**Root cause** (check both):
- sleep is not disabled in the power settings;
- another process (an IDE, remote-control software) holds `NoIdleSleepAssertion`,
  and **the machine sleeps as soon as that process exits**.

**How to confirm**:
```bash
pmset -g custom | grep sleep
pmset -g assertions
```
```powershell
powercfg /requests
```

---

### 36. The Docker UI Will Not Open, but All Containers Are Running

**Symptom**: clicking the menu bar icon does nothing, and the family thinks every service at home
is down.

**Root cause**: **the Docker Desktop GUI is hung**. The signature is
**no Renderer child process** (only the GPU and NetworkService helpers are left).

**How to confirm** (first confirm layer by layer that the service is alive, then decide that only
the dashboard is broken):
```bash
$DOCKER ps                                  # are the containers there
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8082/healthz
pgrep -f "Helper (Renderer)"                # empty = the page process is gone = the GUI is hung
```

**Fix** (from the smallest cost to the biggest):
| Method | Result |
|---|---|
| Menu bar icon → Dashboard | Goes through the tray path, zero risk, worth trying first |
| `open -a Docker` | **Proven ineffective**, the stuck instance does not respond |
| `open -n ".../Docker Desktop.app"` | **Proven ineffective**, the Electron single-instance lock makes the second instance exit immediately |
| `kill -9 <dashboard pid>` | Only reclaims the GUI, the engine is unaffected, then `open -a Docker` |
| `$DOCKER desktop restart` | An engine-level restart, about 15 seconds to full self-healing, at the cost of the whole house being unavailable for those 15 seconds |

**You must confirm the parent-child relationship before killing the GUI**: `com.docker.backend` is
the engine's root process and the GUI is its grandchild, so killing the GUI does not take the
containers with it. Use `kill -9` rather than SIGTERM, to avoid going through the GUI's own exit
path and taking the engine down with it.

---

### 37. After Backing Up to the NAS the File Count Doubles

**Symptom**: the NAS gains a double set of `._` sidecar files.

**Root cause**: macOS's `bsdtar` carries xattrs along.

**Fix**: add `COPYFILE_DISABLE=1 --no-xattrs` when packing.

---

### 38. The NAS Backup Cannot Connect

**Three independent pitfalls**:
- the DSM user **has no home directory**, so the public key cannot be installed → only expect +
  password works;
- DSM has no SFTP subsystem enabled → `scp` must be given `-O`;
- when an off-site NAS is asleep, **the home cannot wake it** (waking relies on L2 magic packets,
  which need the same broadcast domain) → the backup job has to be able to retry and must not
  give up after a single failure.

---

### 39. `find -newermt` Does Not Work on BSD

**Root cause**: BSD's `find` only accepts ISO8601 with a `T` (`2026-11-05T00:00:00`),
it cannot parse something like `1970-01-01`.

**Fix**: always put a `T` in the timestamp.

---

### 40. The expect Script Reports `spawn id not open` After the Child Process Already Exited

**Root cause**: writing a standalone `expect eof`.

**Fix**: put `expect eof` inside the same expect block.

---

### 41. All Domestic Docker Mirrors Are Dead

**Symptom**: `docker pull` times out connecting directly to Docker Hub, and every domestic
accelerator returns denied.

**Fix**: go through a mirror site, or pull apk via `mirrors.aliyun.com`.
Mind that this is a policy / upstream change, not a configuration error.

---

### 42. curl to Your Own Domain Times Out on the Cloud Host

**Root cause**: the cloud host's DNS resolver has no usable upstream.

**Fix**: pin the IP with `--resolve host:port:ip`, or just write the IP directly.

---

---

## 6. Verification

### 43. "Correctly Configured" Does Not Mean "Fixed"

**Symptom**: the router DHCP is configured, the container listens on `0.0.0.0:53`, the
documentation is written, the configuration is all correct — and the actual path is broken.

**How to confirm**: the configuration layer and the path layer are two different things.
Verification **must include one piece of measured evidence from a non-local source**.

**Fix**: three layers of evidence, none of them may be missing:
```
DNS query log (proves the device really queried)
  → Gateway access log (proves the request arrived, 200)
     → Business data (proves the result is correct)
```

Looking only at the configuration does not count. Looking only at a local `curl` working does
not count either.

---

### 44. Testing the Public Ingress from the Host Itself Always Times Out

**Root cause**: the host's preferred DNS is the ONT, the domain resolves to the public IP,
and the ONT has no NAT loopback.

**Fix**: a test from the host must pin the LAN IP:
```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  --resolve home.example.com:9443:192.0.2.12 \
  https://home.example.com:9443/healthz
```
**A real public end-to-end test must be run from a machine outside the home** (another cloud host,
an off-site NAS, phone cellular). The public path cannot be tested from home.

---

### 45. Not Running the Verification Script After Changing the Network or Ingress

**Fix**: after every network / ingress change, run `scripts/verify-home-path.sh` once.
It checks four things: the host's split-horizon DNS, probing the host's published port from
another network stack, whether there are queries from non-local sources in the DNS log, and
gateway health.

---

### 46. `nginx -t` Reports `host not found in upstream`

**Symptom**: the pre-validation command reports an error and the gateway cannot start.

```
nginx: [emerg] host not found in upstream "demo-app:8080"
```

**Root cause**: nginx has to resolve the upstream name into an IP **while parsing the
configuration**. If the pre-validation container uses `--network none`, it obviously cannot
resolve the container name — even when the syntax is completely correct it still reports this
error.

**How to confirm**:
```bash
docker run --rm --network none -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  nginx:alpine nginx -t
```
If it errors out and says host not found, that is this trap (not a syntax error).

**Fix**: attach the pre-validation container to the shared network:
```bash
docker run --rm --network homelab-net \
  -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
  -v "$CERT_DIR:/etc/letsencrypt:ro" nginx:alpine nginx -t
```

**Corollary**: the backend containers must already be running when the gateway starts.
When the backend is not up, the gateway also fails to start because it cannot resolve the
upstream — **the order is: backend first, then the gateway**.

---

### 47. Two Routes Share One upstream Name and the Gateway Fails to Start

**Symptom**:
```
nginx: [emerg] duplicate upstream "demo_app" in /etc/nginx/nginx.conf:46
```

**Root cause**: the generator emits an `upstream` block for each route line,
so two route lines with the same upstream name produce a duplicate declaration.

**How to confirm**: `grep -c "upstream <name> {" nginx-gateway.conf` is greater than 1.

**Fix**: declare the same upstream name only once and let several routes share it.
(When changing the renderer, do not forget to de-duplicate, otherwise the next person who
writes a route table will run into it.)

---

### 48. The Container Shows Started and You Verify Right Away, but nginx Is Not Listening Yet

**Symptom**: `docker compose up -d` has just returned and you curl, getting "no response",
but curling again two seconds later works fine.

**Root cause**: `up -d` only guarantees that the container process is up;
nginx still has to read the configuration, bind the port and start the workers, and there is
a time gap in between.

**How to confirm**: curl twice in a row, a few seconds apart — the first one fails and the
second one succeeds = this trap.

**Fix**: poll and wait for readiness before verifying, do not treat "just started" as
"able to serve":
```bash
for i in $(seq 1 30); do
  curl -fsS --max-time 2 http://127.0.0.1:8082/health && break
  sleep 1
done
```

---

### 49. Container Name Collision: a Demo or a Second Instance Crowds Out the Real Deployment

**Symptom**:
```
Conflict. The container name "/homelab-gateway" is already in use
```

**Root cause**: `container_name` is hard-coded, so there cannot be two containers with the
same name on the same machine.
The ports collide too.

**How to confirm**: `docker ps -a --filter name=homelab-gateway` shows whether it is your own.

**Fix**: make both the container name and the ports configurable (`GATEWAY_CONTAINER_NAME`),
and offset them when running a second instance. **Before you start, check `docker ps` to see
whether something is already running.**

---

## 7. Windows Only

### 50. An Empty Path Parameter Crashes the Whole Script on Windows PowerShell 5.1

**Symptom**:
```powershell
powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1
# prints a bare exit code 1 and nothing else — you cannot tell which step blew up
```

**Root cause**: on 5.1, `Test-Path -LiteralPath ""` throws a parameter-binding error
(`ValidateNotNullOrEmpty`), while 7.4 returns `$false`.
The scripts start with `$ErrorActionPreference = "Stop"`, so that error becomes terminating
→ exit code 1.
Every branch where the path may be empty has to short-circuit first:

```powershell
if ($MySqlBin -and -not (Test-Path -LiteralPath $MySqlBin)) { ... }
```

**How to confirm**: the same script passes under `pwsh` and fails under `powershell` — that
is this pitfall.

**Fix**: every `.ps1` starts with a `trap` that turns an unhandled error into a readable
message before exiting:

```powershell
trap {
    [Console]::Error.WriteLine("prereq-check internal error: " + $_.Exception.Message)
    [Console]::Error.WriteLine("  line $($_.InvocationInfo.ScriptLineNumber)")
    exit 1
}
```

There is one more of the same kind: `Join-Path "C:/ProgramData/homelab" "gateway"` resolves
the drive letter `C:`, which throws on a machine that does not have that drive.
Concatenate paths as strings instead: `"$root/gateway"`.

### 51. Chinese Output Turns into Garbage After Being Redirected to a File on Windows

**Symptom**: the script looks fine in the console, but a parent process captures stdout
into a file and reads it back as garbage — or the Chinese comments in the config file come
out as garbage.

**Root cause**: two things stack up.
A Chinese Windows code page is 936, and that is what `powershell` uses when it writes
output into a pipe or a file, while the reader expects UTF-8 → garbage.
And 5.1 decodes a BOM-less UTF-8 file as ANSI → the Chinese inside the file is already
broken before anything is printed.

**How to confirm**: it looks right in the console but turns into garbage after
redirection → an encoding problem; the Chinese inside a config file prints as garbage → a
read problem.

**Fix**: force UTF-8 on the output side, and force UTF-8 when reading the config:

```powershell
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)

# read the config as UTF-8 on purpose; do not use Get-Content (5.1 decodes as ANSI)
$text = [System.IO.File]::ReadAllText($EnvFile, (New-Object System.Text.UTF8Encoding($false)))
```

The `.ps1` files themselves must carry a UTF-8 BOM — without one, 5.1 parses them as ANSI,
which corrupts the Chinese comments and can even fail to parse.

---

## 8. Releasing and Rolling Back

### 52. The Health Endpoint Was Written as the Backend's Own Path, So Every Release Is Judged a Failure

**Symptom**: the deploy script always reports a failure, the artifact gets rolled back,
and the log says "last HTTP 404". The application is clearly up — it opens fine in a browser.

**Root cause**: column 6 of `routes.tsv` was filled with the backend's own path
(like `/actuator/health`), but the health check goes **through the gateway**
(`http://127.0.0.1:<GATEWAY_HTTP_PORT><column 6>`). The gateway has no such path → 404 →
the script treats it as a failure → automatic rollback.

**How to tell**:
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<GATEWAY_HTTP_PORT><column 6>
# 404 means the path is wrong
```

**Fix**: column 6 holds the **full path through the gateway**.
The backend exposes `/actuator/health` and the public prefix is `/demo-api/` →
write `/demo-api/actuator/health`. When unsure, use the address that actually
opens in the browser.

### 53. Several Services in compose, and the Service Name Does Not Match the Container Name

**Symptom**: the deploy script reports "the compose service name does not match the
container name", or the container was recreated but the application still runs the
old version.

**Root cause**: the script takes the container name from the target in column 3 of
`routes.tsv` (`container-name:port`) and then looks for a compose service with that
name. When compose calls the service `backend` but the container is `demo-backend`,
there is no match. (When compose has a single service the script uses it
automatically, so this only bites with several services.)

**How to tell**:
```bash
cd <app-dir> && docker compose config --services   # service names
docker ps --format '{{.Names}}'                      # container names
```

**Fix**: make the service name in compose match the container name.
`templates/app/docker-compose.yml.template` already writes both as the same value —
copy the template instead of writing your own.

### 54. Building In Place Means the Rollback Lands on a Different Version Than Expected

**Symptom**: after a rollback the version is wrong — it is not the version that was
running a moment ago.

**Root cause**: the new artifact and the deployment location are the same file
(built in place: the jar is written straight into the deployment directory), so this
run has no separate old version to back up. The rollback then uses the
`.deploy/previous-*` left behind by the **previous** deployment.

**How to tell**: look at the modification time of `.deploy/previous-<file-name>` —
is it left over from an earlier deployment?

**Fix**: build into a different directory and let the script copy the artifact in.
Or accept the semantics: a rollback returns to "the last version that worked",
not to "the version that was running a second ago".

