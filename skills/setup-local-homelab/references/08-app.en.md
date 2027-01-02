# 08 · Onboarding an Application

> English · [中文](08-app.md)

> The complete steps that take an application from zero to being reachable from the public internet.
>
> **The application is already running and you only changed the code**: do not walk through
> this page — read [09 · Redeploy](09-redeploy.en.md) instead.

---

## 0. Settle Three Things First

| Item | Rule | Example |
|---|---|---|
| Local port | Pick an unused one from 3000–3099 / 4000–4099 / 5000+ | 3004 |
| Public path prefix | In the form `/<app>-api/`, **do not use a generic name like `/tool/`** | `/tool-api/` |
| Database name + user | `<app>_app` / `<app>` | `tool_app` / `tool` |

**Once the prefix is decided, do not change it.** The base URL is compiled into the installer,
and old versions will silently point at the wrong path.

```bash
# check whether the port is already taken
$DOCKER ps --format "table {{.Names}}\t{{.Ports}}"
lsof -nP -iTCP:<port> -sTCP:LISTEN
```

---

## 1. Create the Directory and the Database

```bash
mkdir -p $HOMELAB_ROOT/apps/<app>/{data,logs,backup}

MYSQL=$MYSQL_HOME/bin/mysql
$MYSQL -uroot <<SQL
CREATE DATABASE IF NOT EXISTS <app>_app CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '<app>'@'localhost' IDENTIFIED BY '<strong_password>';
GRANT ALL PRIVILEGES ON <app>_app.* TO '<app>'@'localhost';
FLUSH PRIVILEGES;
SQL
```

> A connection coming in from a container shows up as `localhost` on the MySQL side
> (Docker Desktop's host gateway is 127.0.0.1),
> so the single `'user'@'localhost'` grant is enough; there is no need to open up a subnet.

---

## 2. Write the .env

```bash
cat > $HOMELAB_ROOT/apps/<app>/.env <<'ENV'
SPRING_PROFILES_ACTIVE=prod
TZ=Asia/Shanghai

DB_HOST=host.docker.internal
DB_PORT=3306
DB_NAME=<app>_app
DB_USER=<app>
DB_PASSWORD=<strong_password>

JWT_SECRET=<random_long_string>
ENV
chmod 600 $HOMELAB_ROOT/apps/<app>/.env
```

**Rules**:
- The variable names must match the actual keys in the application code (a typo is silently
  ignored, and the application then connects to localhost or falls back to the default)
- **The port must be included**: `https://domain:9443/prefix`; writing `https://domain` connects
  to 443
- Do not put `!` in the password (it is the start of a YAML tag); wrap it in quotes
- `chmod 600`

---

## 3. Write the Compose File

```yaml
services:
  <app>-backend:
    image: eclipse-temurin:17-jre
    container_name: <app>-backend
    restart: unless-stopped
    env_file: .env
    ports:
      # preferred: do not publish a port, the gateway reaches it by container name over homelab-net
      # uncomment only when a direct connection from the host machine is really needed, and bind 127.0.0.1 only
      # - "127.0.0.1:<port>:8080"
    volumes:
      - ./<app>-app.jar:/opt/app.jar:ro
      - ./data/uploads:/app/uploads
      - ./logs:/app/logs
    command: ["java", "-jar", "/opt/app.jar"]
    extra_hosts:
      - "host.docker.internal:host-gateway"   # only the Linux version of Docker needs this
    networks:
      - homelab-net

networks:
  homelab-net:
    external: true
```

**Key points**:
- **Not publishing a port** is the preferred option. The gateway and the backend talk to each
  other by container name over `homelab-net`, and the backend has no listening point on the LAN
  at all.
- If you really do publish it, bind `127.0.0.1`, **never bind `0.0.0.0`**.
- `host.docker.internal` works natively on Docker Desktop (macOS/Windows), so **no extra_hosts is needed**;
  only the Linux version of Docker Engine needs it. Note that it is reachable only
  when the host service listens on `0.0.0.0`, and such a service needs a firewall rule.
- Mount the data and the logs into a host directory, so recreating the container does not lose
  them.
- `restart: unless-stopped`.

---

## 4. Start the Service

```bash
cd $HOMELAB_ROOT/apps/<app>
$DOCKER compose up -d
$DOCKER logs -f <app>-backend
```

**Pass condition**: no startup exception in the log, and the health endpoint responds.

```bash
$DOCKER exec <app>-backend sh -c 'nc -z host.docker.internal 3306 && echo DB_OK'
```

---

## 5. Hook It up to the Gateway

Add a line to `routes.tsv`:

```
/<app>-api/	<app>_backend	<app>-backend:<port>	prefix
```

The target is **container name:port inside the container** (the container is on `homelab-net`
and does not publish ports).
Write `host.docker.internal:<port>` only when the backend is a native service running on the host
machine.

**Choosing the mode** (the only reliable criterion is whether the backend has a context-path):

```bash
grep -rn 'context-path' $HOMELAB_ROOT/apps/<app>/
```

| Backend | Mode | nginx effect |
|---|---|---|
| Has its own context-path | `prefix` | The prefix is passed through as-is |
| Has no context-path | `strip` | The prefix is stripped |

**No context-path, but the backend endpoints carry `/api/` themselves** (for example the endpoint
is `/api/parse`): the public side should be configured as `/<app>-api/` + `strip`, so that
`/<app>-api/api/parse` → the backend `/api/parse`.

---

## 6. Re-render and Recreate the Gateway

```bash
bash scripts/render-templates.sh

cd $HOMELAB_ROOT/gateway
$DOCKER exec homelab-gateway nginx -t          # first check the syntax in the existing container
$DOCKER compose up -d --force-recreate gateway  # then recreate it
$DOCKER exec homelab-gateway nginx -t
```

**You must recreate it, `nginx -s reload` alone is not enough** (pitfall 11):
after a single-file bind mount is rewritten in place on the host side, the container may still be
holding a half-written old copy.

**Pass condition: the container sees the complete file**:

```bash
$DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
wc -l $HOMELAB_ROOT/gateway/nginx-gateway.conf
```

The two numbers differ = recreate it.

---

## 7. Client Address

```
https://<DOMAIN>:<GATEWAY_HTTPS_PORT>/<app>-api
```

Flutter packaging:

```bash
flutter build apk --dart-define=API_BASE=https://<DOMAIN>:9443/<app>-api
```

> **The variable name must match the key in the source code.** Writing `API_BASE_URL` when the source reads
> `API_BASE` still compiles, but at runtime it is silently ignored and the client connects to localhost.
> Each application uses a different variable name (some use `API_BASE`, some use `API_BASE_URL`),
> so **do not copy the style of another application** — check the source code.

---

## 8. Wrap Up

- [ ] There is an upload directory → add it to the backup script's list, otherwise the files are
      not backed up
- [ ] The off-site NAS sleeps automatically → the backup must be able to retry
- [ ] Add a monitoring item
- [ ] Update the port table and this document
- [ ] Repackage and redistribute the client
- [ ] Run the acceptance checks: L2 + L4 + L5

---

## Storage Choice

**First work out what form of URL the application returns**:

| The application returns | Which layer to use | Does the client need to change |
|---|---|---|
| A relative path (`/api/files/xxx`) | Local disk | No change needed |
| An absolute OSS pre-signed URL | S3-compatible storage | It has to be changed to go through the application's own file endpoint |

See "Decision Tree 3" in `docs/architecture.en.md`.
