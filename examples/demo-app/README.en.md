# demo: one command verifies the whole chain

> English · [中文](README.md)

This demo uses nginx as a stand-in for an application backend and runs the entire
chain for real:

```
curl
 │
 ├─ http://127.0.0.1:18082/demo-api/api/hello       → gateway (plaintext entry)
 │     └─ strip  mode → prefix stripped → demo-app:8080 receives /api/hello
 │
 ├─ http://127.0.0.1:18082/demo-prefix/api/hello    → gateway (plaintext entry)
 │     └─ prefix mode → prefix passed through → demo-app:8080 receives /demo-prefix/api/hello
 │
 └─ https://127.0.0.1:19443/demo-api/api/hello     → gateway (TLS entry)
       └─ same strip mode
```

What it verifies is the **gateway's behaviour**, not the backend's:
how the path prefix is stripped, whether TLS actually takes effect, whether the
backend ends up exposed directly.
Those three are exactly where "the config looks right but the path is dead" happens.

The demo backend echoes back the `$request_uri` it received for **any** path:

```json
{"ok":true,"service":"demo-app","path":"/api/hello"}
```

So "was the prefix stripped after all?" is answered by the **backend itself**,
not by the gateway reporting on itself — the evidence comes from the far end of the chain.

---

## Run it

```bash
bash examples/demo-app/run.sh up
```

The script does this by itself:

1. Generates `homelab.env` and `routes.tsv` in a temp directory (`$TMPDIR/homelab-kit-demo`)
2. Generates a self-signed certificate (demo-only, so `curl` needs `-k`)
3. Creates the shared network `homelab-net`
4. Starts the demo backend (**publishes no ports**)
5. Calls `scripts/render-templates.sh` to generate the gateway config
6. Runs `nginx -t` in a throwaway container as a pre-check
7. Starts the gateway and waits until it actually answers
8. Checks every acceptance item one by one

**It touches no file in the repository and none of your real configuration.**

It uses ports 18082 / 19443 and the container name `homelab-demo-gateway` —
deliberately **different from a real deployment**, so a homelab you are already
running is completely unaffected.

Clean up:

```bash
bash examples/demo-app/run.sh down
```

---

## Acceptance items and what each one proves

| Check | Proves |
|---|---|
| `HTTP /health -> ok` | the gateway is up and the `local` built-in location works |
| strip mode returns `"path":"/api/hello"` | **the prefix was stripped** (`proxy_pass` with a URI part + `location` with a trailing slash) |
| prefix mode returns `"path":"/demo-prefix/api/hello"` | **the prefix passed through unchanged** (`proxy_pass` without a URI part, the backend strips it) |
| the TLS entry answers too | certificate path, mounts and SNI are all right |
| `127.0.0.1:8080` refuses connections | the backend has **no externally reachable listener** — the gateway is the only way in |

---

## If you want to change it

| What to verify | Where to change it |
|---|---|
| Different ports | the `DEMO_HTTP_PORT` / `DEMO_HTTPS_PORT` environment variables |
| A different working directory | the `HOMELAB_DEMO_WORK` environment variable |
| One more route | the `routes.tsv` template inside `run.sh` |

After changing `routes.tsv` you have to regenerate the gateway config.
A single-file bind mount may still hold a half-updated copy inside the container
after the host file was rewritten in place — **recreate the container**
(`docker compose up -d --force-recreate`); a plain `reload` will apply the stale copy.
This is one of the entries in `docs/pitfalls.md`, not something specific to the demo.

---

## English summary

This demo runs the whole chain for real, using nginx as a stand-in application backend:

- `scripts/render-templates.sh` turns a demo `homelab.env` + `routes.tsv` into the real gateway config
- the backend joins the shared `homelab-net` network and **publishes no ports**
- the gateway terminates both a plaintext port (18082) and TLS (19443, self-signed cert)
- the backend echoes back the `$request_uri` it actually received, so the evidence for
  "was the prefix stripped?" comes from the far end of the chain

| Check | Proves |
|---|---|
| `/health -> ok` | the gateway is up |
| strip mode returns `"path":"/api/hello"` | prefix stripped |
| prefix mode returns `"path":"/demo-prefix/api/hello"` | prefix passed through |
| TLS port answers | certificates and mounts are right |
| backend port unreachable from the host | the backend is not directly exposed |

```bash
bash examples/demo-app/run.sh up    # start + verify
bash examples/demo-app/run.sh down  # clean up
```

Ports (18082 / 19443) and the container name are deliberately different from a real
deployment, so a running homelab gateway is never touched.
Everything happens in a temp directory; no repository file and no real configuration is touched.
