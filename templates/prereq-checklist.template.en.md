# Prerequisites Checklist

> Filled in by the Agent at the end of Phase 0 and handed to the user.
> The goal: the user sees at a glance **what is already done and what still needs one step from them**.
>
> The rules for filling it in are in `skills/setup-local-homelab/references/00-prerequisites.en.md`.

- Inventory taken at: `<YYYY-MM-DD HH:MM>`
- Machine: `<macos / windows / linux> · <arch>`
- Deployment target: `<domain>:<port>`, entry scheme `<direct / tunnel>`

---

## 1. What the Agent already handled

| Item | Status | How it was done | Verification result |
|---|---|---|---|
| Docker runtime | ✅ / ⏭️already there | `<brew install --cask docker-desktop>` | `docker info` → `<output>` |
| Daemon started | ✅ | `<open -a Docker>` | `docker info` → `<output>` |
| Go (to build lan-dns) | ✅ / ⏭️already there | `<brew install go>` | `go version` → `<output>` |
| MySQL instance | ✅ / ⏭️already there | `<official tarball + LaunchAgent>` | `select 1` → `<output>` |
| Application database and account | ✅ | `<create db and user, password in the xxx file>` | `show databases` → `<output>` |
| acme.sh | ✅ / ⏭️already there | `<get.acme.sh>` | `acme.sh --version` → `<output>` |
| Runtime directory layout | ✅ | `<mkdir -p $HOMELAB_ROOT/...>` | `<directory listing>` |
| Shared network homelab-net | ✅ | `docker network create homelab-net` | `docker network ls` → `<output>` |
| Firewall rule (Windows) | ✅ / N/A | `<New-NetFirewallRule port 9443>` | `<rule listing>` |

> Status notation: `✅` done in this run, `⏭️already there` it existed before, `➖` this scheme does not need it.

---

## 2. What I need from you (N items)

### 1. `<item name>`

- **Why it has to be you**: `<the part only you can do>`
- **Please do**:
  1. `<exact step>`
  2. `<exact step>`
- **How I will verify it is done**: `<command or observable sign>`
- **Where to put it**: `<file path / UI location>`

### 2. `<item name>`

(same structure)

> Please work through the items above in one go — I will keep going on the parts that do not depend on them.

---

## 3. Fallback options (if you would rather not do some of the above)

| What is missing | Fallback | What it costs | Your choice |
|---|---|---|---|
| `<item>` | `<fallback>` | `<cost>` | `<use the fallback / I will do it / neither>` |

---

## 4. What I do next

1. `<Phase 2: generate the gateway config and pre-check it>`
2. `<Phase 3: public entry>`
3. `<Phase 7: staged acceptance, including one probe from outside the home network>`

**When something is blocked**: if a step fails its pass condition, I will list
"symptom → command to diagnose → likely causes" before changing anything —
I will not guess a config and apply it.
