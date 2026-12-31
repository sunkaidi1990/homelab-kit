# 02 · Configuration Contract

> English · [中文](02-config.md)

> Only two files need to be modified per environment: `homelab.env` and `routes.tsv`.
> Every other piece of configuration is generated from them.

---

## homelab.env

The full comments are in `templates/homelab.env.example`. This section explains **what each field affects**
and **what happens when it is filled in wrong**.

| Field | Affects | What happens when it is filled in wrong |
|---|---|---|
| `OS` | Which script branch is selected | A `.sh` script runs on Windows |
| `HOMELAB_ROOT` | Where all the data is persisted | The data ends up scattered everywhere |
| `DOCKER_BIN` | Every docker invocation | command not found |
| `LAN_IP` | The split DNS override table, the acceptance checks, the router mapping | Home devices resolve to a different machine |
| `GATEWAY_HTTP_PORT` | The plaintext LAN entry | LAN access to 8082 times out |
| `GATEWAY_HTTPS_PORT` | The public TLS entry | Access from the internet times out |
| `ENTRY_MODE` | How DDNS / port mapping is done | The wrong branch is taken |
| `PUBLIC_IP` | The initial value for DDNS | The record points at an old IP |
| `DOMAIN` | The certificate, the nginx server_name, the DNS record | Certificate mismatch / 502 |
| `TLS_MODE` | The issuance method | HTTP-01 never succeeds |
| `CF_Token` / `CF_Account_ID` | DNS-01 validation | Issuance times out or a permission error |
| `CERT_DIR` | The path where nginx mounts the certificate | nginx cannot find the certificate and will not come up |
| `SPLIT_DNS_ENABLED` | Whether split DNS is installed | A superfluous root service / the one that was needed is missing |
| `DNS_LISTEN` | The split DNS listen address | Port conflict |
| `DNS_HOSTS_FILE` | The path of the override table | The override table can't be read and the service won't start |
| `DNS_UPSTREAM` | The upstream that is passed through | Domains outside the override table can't be resolved |
| `MYSQL_HOME` | The path of the mysql client | The database creation script can't find it |
| `MYSQL_DATABASES` | Creating databases and users | The application can't connect to the database |
| `STORAGE_MODE` | Local disk or S3 | The application can't store files |
| `AUTOLOGIN_ENABLED` | The first autostart layer | Everything breaks after a power loss |
| `SLEEP_DISABLED` | The power policy | Everything drops at midnight |

### A few filling rules

1. **Paths must be absolute.** Use `$HOME/homelab` for `HOMELAB_ROOT`,
   and an absolute path for `MYSQL_HOME`. The scripts `cd` in several places, so a relative path points at different things.
2. **Don't put spaces in the values** unless they are wrapped in quotes. Compose's environment variable parsing is sensitive to spaces.
3. **Don't put `!` in passwords.** In yml, `!` is the start of a tag, and parsing fails.
   Wrap it in quotes, or generate a password with no special characters.
4. **`PUBLIC_IP` is only the initial value**; the DDNS script overwrites it.

---

## routes.tsv

Four columns, separated by tabs or by multiple spaces:

```
prefix      upstream name    target                        mode
```

| Column | Rule |
|---|---|
| Prefix | Starts with `/` and ends with `/`. **Once it is set, don't change it.** |
| upstream name | The name of the nginx upstream block; only letters, digits, and underscores |
| Target | `container-name:port` or `host.docker.internal:port` |
| Mode | `prefix` or `strip` |

### How to decide between the two modes

**The only reliable criterion is whether the backend itself has a context-path.**

```bash
# Spring Boot
grep -n 'context-path' $HOMELAB_ROOT/apps/<app>/application.yml

# or look directly in the backend startup log for "context path"
```

| Backend | Mode | What it looks like in nginx |
|---|---|---|
| Ships its own context-path (such as `/api`) | `prefix` | `location /app` (no trailing slash) + `proxy_pass http://upstream;` (**no trailing slash**) |
| Has no context-path | `strip` | `location /app/` (**with a trailing slash**) + `proxy_pass http://upstream/;` (**with a trailing slash**) |

**Both slashes must be present or both must be absent.**
When `proxy_pass` has a URI part, nginx uses it to replace the matched location prefix;
if only `proxy_pass` gets a trailing slash and the location does not, the backend receives a double-slash path like `//api/hello`.

**Mixing them causes 404s or duplicated paths.** If you are not sure, try `strip` first;
if it returns 404, look in the backend log at the path it actually received.

### Special prefixes

- `/healthz` is returned directly by the gateway with 200 and does not go to the backend. It is the probe of the acceptance script.
- `/downloads/` is usually configured as a static directory (`alias`), not `proxy_pass`.

---

## After changing the configuration

```bash
bash scripts/render-templates.sh
```

**Then you must recreate the gateway container**; `nginx -s reload` alone is not enough:

```bash
cd $HOMELAB_ROOT/gateway && $DOCKER compose up -d --force-recreate gateway
```

The reason is in pitfall 11: after a single-file bind mount is rewritten in place on the host side,
the container may still hold a half-old copy, and `reload` applies that broken one.

After the change, run the acceptance check: `bash scripts/verify-home-path.sh`.
