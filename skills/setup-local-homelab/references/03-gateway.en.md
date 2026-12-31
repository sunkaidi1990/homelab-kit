# 03 · Gateway

> English · [中文](03-gateway.md)

> The gateway is the hub of the whole architecture: a single domain + path prefix dispatch.
> Adding an application requires no new domain and no new port mapping — only an edit to `routes.tsv`.

---

## Why a Single Domain + Path Prefix

The problem with the multi-domain approach (one subdomain per application):
the number of DNS records explodes, every subdomain needs its own certificate, the CDN/cache rules
have to be configured N times, and the client configuration has to remember N domains.

A single domain + path prefix needs only one certificate, one DNS record and one port mapping.
The price is that the client has to remember the prefix — so **the prefix name must carry meaning**
(`/api/` rather than `/tool/`), and **once it is decided, do not change it**
(pitfall: old clients silently point at the wrong path).

---

## Generated Artifacts

`scripts/render-templates.sh` generates the following from `homelab.env` + `routes.tsv`:

```
$HOMELAB_ROOT/gateway/
├── nginx-gateway.conf            # http level: map, upstream, two server blocks
├── nginx-gateway-locations.conf  # location fragments shared by the two server blocks
└── docker-compose.yml            # nginx container + certificate mounts + port publishing
```

### The Two Server Blocks

```nginx
# LAN plaintext
server {
    listen 80;
    server_name _;
    include /etc/nginx/gateway-locations.conf;
}

# Public TLS
server {
    listen 443 ssl;
    server_name <DOMAIN>;
    ssl_certificate     /etc/letsencrypt/live/<DOMAIN>/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/<DOMAIN>/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_session_cache   shared:SSL:10m;
    include /etc/nginx/gateway-locations.conf;
}
```

### Port Publishing

**Only the public port is mapped, and only to the TLS one. The LAN plaintext port is not mapped to the public internet.**

```yaml
ports:
  - "127.0.0.1:8082:80"    # LAN plaintext: bound to the local machine only, used by the gateway itself
  - "9443:443"             # Public TLS: bound to all interfaces, the router maps to here
```

### How the Gateway Reaches the Backend

**Preferred: the backend container joins the same `homelab-net` network, and the gateway reaches it by container name.**
The backend then has no listening point on the LAN at all, which is the cleanest isolation.

```yaml
# gateway
networks:
  - homelab-net
networks:
  homelab-net:
    external: true

# backend (another compose project)
networks:
  - homelab-net
networks:
  homelab-net:
    external: true
```

`homelab-net` is created once by `docker network create homelab-net` and shared by all compose projects.
**Both sides write `external: true`** — if the gateway instead lets compose manage the network
(`driver: bridge`), the network name gets a project-name prefix and the backend's `external: true`
can no longer find it; conversely, a manually created network carries the labels compose expects,
and letting compose manage it fails as well.

Write the target in `routes.tsv` as `container-name:port`.

**Exception: native services running on the host machine** (not containers).
The gateway can only reach such a service via `host.docker.internal:<port>`,
and that address is **only reachable when the service listens on `0.0.0.0`** —
such a service must additionally have its source restricted by the host firewall.

> When the backend container **really does need to be reached from the host machine**, bind
> `127.0.0.1:<port>:<port>`.
> Never use `"<port>:<port>"` (that binds `0.0.0.0`) —
> any device on the LAN (including guest phones and IoT) can connect to the backend directly and
> bypass every rule on the gateway.
> See section 1 of `docs/security.en.md`.

---

## location Fragments

### Reverse Proxy

Two modes, **either both have the trailing slash or neither has it**:

```nginx
# prefix mode: the backend ships its own context-path, the prefix is passed through as-is
location /<prefix> {
    proxy_pass http://<upstream>;
    ...
}

# strip mode: the backend has no context-path, the prefix is stripped
location /<prefix>/ {
    proxy_pass http://<upstream>/;
    ...
}
```

When `proxy_pass` carries a URI part, nginx uses it to replace the matched location prefix;
adding the trailing slash only to `proxy_pass` makes the backend receive `//api/hello`
(see pitfall 12).

```nginx
location /<prefix> {
    proxy_pass http://<upstream>;          # prefix mode: no trailing slash
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
    proxy_read_timeout 3600s;
    proxy_send_timeout 60s;
    client_max_body_size 200M;
}
```

### Streaming (SSE / Token by Token)

**The default `proxy_buffering on` holds the answer back until the end**, so the client looks frozen.

```nginx
proxy_buffering off;
proxy_cache off;
chunked_transfer_encoding off;
proxy_read_timeout 300s;
proxy_send_timeout 300s;
```

**Acceptance cannot look only at the status code, it must look at the time to first byte**: a true
stream should deliver its first byte in tens of milliseconds, then keep arriving incrementally, with
the total duration equal to the model generation time.
Time to first byte equal to the total duration = it is still buffering.

### WebSocket

**Do not use `proxy_set_header Connection "upgrade"`** — that would treat ordinary requests as
upgrades too.
You must use an http-level map:

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
```

### Static Directory

```nginx
location /downloads/ {
    alias /opt/static/;
    autoindex off;
    add_header Content-Disposition "attachment";
}
```

> **Do not put `.env`, database files or backup directories into the static directory.**

### Path Normalization

The canonical URL of frameworks like Next.js **does not carry a trailing slash**
(`trailingSlash` defaults to false).
Write both `location = /prefix` and `location /prefix/`,
and **do not 301 to the version with the slash** — nginx's absolute redirect drops non-standard
ports, and the browser jumps to port 443 where nothing is serving (pitfall 13).

Paths related to the login session must also have caching explicitly disabled (pitfall 14):

```nginx
proxy_hide_header Cache-Control;
add_header Cache-Control "no-store" always;
```

---

## Pre-validation

**The gateway must not go down while you change the configuration.** Validate the syntax in a
throwaway container first:

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER run --rm --network none \
  -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
  -v "$CERT_DIR:/etc/letsencrypt:ro" \
  nginx:alpine nginx -t
```

Only recreate the real container after it passes.

---

## Recreation and Self-healing

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER compose up -d --force-recreate gateway
$DOCKER exec homelab-gateway nginx -t
```

**Pass condition: the container sees the complete file** (pitfall 11):

```bash
$DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
wc -l $HOMELAB_ROOT/gateway/nginx-gateway.conf
```

The two numbers differ = the container is seeing a broken file, recreate it.

---

## Troubleshooting

| Symptom | What to check |
|---|---|
| 502 | Is the backend container running? Is the port right? `docker exec homelab-gateway nc -z host.docker.internal <port>` |
| 404 | Do the `proxy_pass` trailing slash and the context-path line up? (pitfall 12) |
| Duplicated path | Same as above, the two modes have been mixed |
| Certificate error | Was `CERT_DIR` mounted? Is the certificate issued for this domain? |
| Config change did not take effect | Compare the line counts, recreate the container (pitfall 11) |
| Time to first byte equals the total duration | SSE buffering was not turned off (pitfall 15) |
| WebSocket will not connect | The map is not defined, or a fixed `Connection "upgrade"` is used (pitfall 16) |
| The container log has `no live upstreams` | The service name inside the upstream cannot be resolved, or the host service is not running |
