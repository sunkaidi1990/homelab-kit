# Redeploying After a Code Change

> [中文](09-redeploy.md) · English

## When to use this

The application is **already running** locally. You changed the code, rebuilt it,
and want to put the new artifact in place.

Onboarding the application for the first time (database, compose file, gateway route)
goes through `08-app.md`, not this file.

## The flow

```bash
bash scripts/deploy-app.sh <app> <new-artifact-path> --dry-run   # print the plan, change nothing
bash scripts/deploy-app.sh <app> <new-artifact-path>              # deploy for real
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <new-artifact-path> -DryRun
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <new-artifact-path>
```

How to spell `<app>`: find the line in `routes.tsv` whose upstream name is
`<app>_backend`, or whose prefix is `/<app>-api/`. Both scripts behave the same
and print the same output.

If the container takes a while to come up, add `--timeout 120` (PowerShell: `-Timeout 120`),
in seconds.

## What the script does for you

1. Finds this application's row in `routes.tsv`
2. Reads column 5 for where the artifact goes and column 6 for the health endpoint
3. Backs up the current artifact to `<app-dir>/.deploy/previous-<file-name>`
4. Copies the new artifact into place
5. Runs `docker compose up -d --force-recreate <service>`
6. Polls `http://127.0.0.1:<GATEWAY_HTTP_PORT><health-path>` until it returns 2xx
7. If the deadline passes, it copies the old artifact back, recreates the container,
   and exits with code 1

Everything is written to `$HOMELAB_ROOT/logs/deploy-<app>-<timestamp>.log`.

## The last two columns of routes.tsv

| Column | What to put there | Example |
|---|---|---|
| 5 | Artifact path, relative to `$HOMELAB_ROOT` or absolute | `apps/demo/demo.jar` |
| 6 | Health endpoint, **the full path as accessed through the gateway** | `/demo-api/healthz` |

An application without these two columns cannot be deployed automatically —
the script stops and tells you to finish the onboarding in `08-app.md` first.
The gateway renderer only reads the first four columns, so the extra two do not
change what it generates.

Column 6 must be the path **through the gateway**, not the backend's own path.
The backend's health endpoint might be `/actuator/health`, but the check goes
through the gateway, so write `/demo-api/actuator/health`.

Paths must not contain spaces — the route table is split on whitespace.

## When not to use this script

- **You changed the gateway config** (prefix, target, mode) → re-render and
  **recreate the gateway container**, see `03-gateway.md`
- **You changed the database schema** → run the migration first, then deploy
- **The application is not started by compose** (it runs on the host) → the script
  cannot manage it; restart it by hand and run `07-verify.md`

## Do clients need a rebuild after a code change?

**Not if the public prefix stayed the same.**

The client's base URL is compiled into the installer. As long as the public path
prefix did not move, old clients still reach the same address — only the server
behind it changed. A new package is needed only when the client's own features
change.

Once the prefix changes, old clients **silently point at the wrong path**
(they see a 404, not "the address changed"), so decide the prefix once and stick
to it.

## What to check when it fails

The script prints the order to work through:

1. `docker logs --tail 100 <container>` — why the container will not start
2. Self-check inside the container — database unreachable, wrong port, wrong
   configuration key name
3. The mode in `routes.tsv` — mixing `prefix` and `strip` gives 404s
4. Whether the gateway was recreated — the route changed but was only reloaded

Read the log file first: `$HOMELAB_ROOT/logs/deploy-<app>-<timestamp>.log`.

## The limits of the rollback

| Situation | What happens |
|---|---|
| A backup exists (`.deploy/previous-<file-name>`) | Automatic rollback: the previous artifact is restored and the container recreated |
| The new artifact and the deployment location are the same file | There is no older version to roll back to; the rollback uses the backup left by the **previous** deployment |
| First deployment (no backup at all yet) | There is nothing to roll back to; the script says so and you have to handle it yourself |

The automatic rollback only covers the **artifact**. Database migrations that
already ran are not undone — for applications that change table structure, work
out whether the migration can be reversed before you roll back.
