# 04 · Certificates and DDNS

> English · [中文](04-tls-ddns.md)

---

## Certificates

### Why DNS-01 Is the Default

| Validation method | Requirement | Applicable when |
|---|---|---|
| HTTP-01 | Port 80 is reachable from the public internet | The ISP does not block port 80 |
| TLS-ALPN-01 | Port 443 is reachable from the public internet | The ISP does not block port 443 |
| **DNS-01** | **You can change DNS records** | **Works in any situation** |

Port 80/443 of home broadband is often blocked at the line level, so DNS-01 is the default choice.
It needs API credentials for a DNS provider.

### DNS Provider Credentials

acme.sh ships with many DNS APIs:

| Provider | Environment variables |
|---|---|
| Cloudflare | `CF_Token` + `CF_Account_ID` (or `CF_Key`) |
| Alibaba Cloud | `Ali_Key` + `Ali_Secret` |
| Tencent Cloud | `Tencent_Secret_Id` + `Tencent_Secret_Key` |
| Tencent Cloud DNSPod | `DP_Id` + `DP_Token` |
| Gandi | `GANDI_API_KEY` |
| NameSilo | `NSILO_API_KEY` |

The complete list: the `acme.sh/dnsapi/` directory.

**Principle of least privilege**: the token only needs `Zone:DNS:Edit` + `Zone:Zone:Read`,
scoped to that one domain of yours.

### Issuance

```bash
export CF_Token="xxxx"
export CF_Account_ID="yyyy"
acme.sh --issue --dns dns_cf -d "$DOMAIN" --keylength ec-256
```

The script `scripts/issue-cert.sh` will:
1. Install / update acme.sh
2. Issue the certificate
3. **Use `openssl s_client` to confirm that the certificate the gateway actually serves is this one**
4. Write the `cert-ready` marker only after the confirmation

**The `cert-ready` marker is the guard condition of the DDNS script** —
the DNS record must not be switched over before the certificate is properly issued, otherwise the
domain would be pointed at an entry point that has no certificate.

### Pitfalls

- **acme.sh returns exit code 2 when "the certificate already exists and the renewal time has not
  come", that is not a failure.**
  Writing `|| exit 1` in the script misjudges it (pitfall 17).
- After replacing the certificate, reload nginx: `$DOCKER exec homelab-gateway nginx -s reload`.
- The certificate directory has to be mounted into the container. If you change the mount path, you
  must recreate the container.

### Renewal

acme.sh renews automatically before the certificate expires. After the renewal, nginx has to be
reloaded; write it in acme.sh's `--reloadcmd`:

```bash
--reloadcmd "$DOCKER exec homelab-gateway nginx -s reload"
```

**The absolute path of docker is mandatory**, under a cron/launchd environment `/usr/bin/docker`
cannot be found.

---

## DNS Records

### direct Mode: a DNS-only A Record

```
Type: A
Name: <DOMAIN>
Content: <PUBLIC_IP>
Proxy: DNS only (grey cloud)
```

**Why DNS-only is mandatory**: the Cloudflare edge **does not proxy 9443**,
and the orange cloud makes every request that goes through 9443 fail outright (pitfall 19).

### A Record Is a Type Replacement, Not an Addition

A CNAME with the same name (pointing at the tunnel) and an A record **cannot coexist**.
The switching order is: **delete the CNAME first → wait for the TTL to expire → write the A
record** (pitfall 18).

### tunnel Mode

Cloudflare Dashboard → Networking → Tunnels → select the tunnel → Routes →
"+ Add route" → "Published application" → fill in the subdomain + Service URL.

> In `--token` mode the local `config.yml` **does not take effect**, all routes must be managed in
> the Dashboard.
> The free version of Tunnel allows at most 2 connectors.

---

## DDNS

The public IP of home broadband changes. The DDNS script periodically compares the current public IP
with the DNS record, and updates the A record when they differ.

```bash
scripts/ddns-update.py          # run it manually once
```

Key points:

- **Protected by the `cert-ready` marker**, the record is not switched before the certificate is good.
- Looking up the public IP **must use a domestic service** (`myip.ipip.net` / `ip.3322.net`),
  overseas services show the address of the transparent proxy on this line (pitfall 6).
- The update uses **PUT/PATCH to overwrite the whole record**, instead of appending.
- Users who need the domain to resolve to the LAN IP go through split DNS, and are **not affected by
  DDNS** (the override table takes priority).

### A More Reliable IP Source

The script supports reading the IP from the WAN port information of the ISP ONT (more accurate than a
third-party IP lookup service).
Configure `ONT_IP` / `ONT_USER` / `ONT_PASS` in `homelab.env`.

---

## Verification

```bash
# public resolution
dig +short @<PUBLIC_DNS> <DOMAIN> A

# certificate chain (run it from outside the home)
openssl s_client -connect <DOMAIN>:<HTTPS_PORT> -servername <DOMAIN> </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

**Pass condition**:
- The resolution result == the current public IP
- The issuer is Let's Encrypt
- `notAfter` is in the future
- The certificate actually being served is the same one recorded in `cert-ready`
