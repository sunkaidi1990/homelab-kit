# Contributing

The value of this repository is "someone else can follow it and get the same result",
so the bar for a contribution is:
**after your change, can another person run the same commands and get the same outcome?**

> 中文版：[CONTRIBUTING.md](CONTRIBUTING.md)

---

## Three hard rules

### 1. Never commit real environment details

This repository is meant to be published publicly. The following **must never** enter version control:

| Category | Examples |
|---|---|
| Domains | your own public hostname |
| IPs | public IP, LAN IP, statically bound IP |
| Credentials | Cloudflare token, database password, S3 secret, JWT secret, SSH key paths |
| Identity | usernames, home directory paths, Wi-Fi SSID, device models |
| Topology | your real routing table, port mappings, DDNS records |

`.gitignore` covers most of it, but scan once more before committing:

```bash
grep -rniE '([0-9]{1,3}\.){3}[0-9]{1,3}' --exclude-dir=.git .   # IPs
grep -rniE 'token|password|secret|passwd|api[_-]?key' --exclude-dir=.git .
grep -rniE '/Users/|/home/[a-z]+/|C:\\\\Users' --exclude-dir=.git .  # home dirs
```

Example domains are fine (`example.com`, `home.example.com`).
Real domains must be removed.

### 2. Docs must stay bilingual

The Chinese doc is `docs/xxx.md`, the English one is `docs/xxx.en.md`.
Skill files follow the same rule: `skills/setup-local-homelab/SKILL.md` ↔ `SKILL.en.md`,
`references/xxx.md` ↔ `references/xxx.en.md`.
**Change one, change the other.** A stale English doc is worse than no English doc.
Internal links in the English versions must point at the English files (`docs/xxx.en.md`);
script paths stay exactly as they are.

When translating, do not edit the content while you are at it: code blocks, commands,
config key names and pitfall numbers must correspond character for character with the
Chinese version — `坑 47` becomes `pitfall 47`, `坑号` becomes `Pitfall #`.

Comments inside scripts and templates should be bilingual too (one Chinese line,
one English line), because whoever reads the script often knows only one of them.

### 3. New pitfalls must be reproducible entries

`docs/pitfalls.md` (and `docs/pitfalls.en.md`) is the most valuable part of this repo.
Every new entry uses a fixed four-part format:

```
### N. Title (one line describing the symptom)

- **Symptom**: what the user actually sees
- **Root cause**: the real cause, not the surface symptom
- **Diagnosis**: the single command that proves it is this pitfall and not another
- **Fix**: the concrete command or change
```

The "Diagnosis" part is the one people get wrong.
It must be an **executable command** whose output distinguishes this pitfall from
other look-alikes. If you cannot write that command, you have not finished
diagnosing the pitfall — do not submit it yet.

---

## The configuration contract

Only two files are meant to be edited per environment:

- `homelab.env` — every environment-specific value (domain, ports, paths, credentials)
- `routes.tsv` — the path-prefix routing table

When you change anything in this space, update together:

- `templates/homelab.env.example` — one explanatory line per field
- `templates/routes.tsv.example` — the difference between `prefix` and `strip` modes
- `docs/architecture.md` — if the config structure or routing semantics changed

**Do not** hardcode environment-specific values in scripts.
If a value has to be hardcoded, first check whether it is simply missing from
`homelab.env`.

---

## Script conventions

- POSIX shell scripts target macOS's bundled bash 3.2 plus common `brew` tools.
  Avoid bash 4+ only syntax (`mapfile`, associative arrays) — it fails outright on macOS.
- For path separators, follow `scripts/render-templates.sh`: macOS and Windows use
  different separators, so the templates use `|` as the sed delimiter.
- The Windows scripts (`.ps1`) and the shell scripts **must be functionally equivalent**.
  Changing only one side is a bug on one platform.
- Every script must **tell the user what to do next on failure**.
  Printing an error and exiting is not enough — "exit 1" means nothing to a user.

---

## Commit messages

```
<type>: <one-line description>

types: feat / fix / docs / refactor / test / chore
```

Example:

```
fix: split-horizon DNS reply must clear ARCOUNT or EDNS clients reject it as malformed
```

---

## Submission flow

1. `git checkout -b feature/xxx`
2. Make the change, **and update both language versions of the docs**
3. Run the de-scrub grep
4. If you touched scripts, run them once on macOS and once on Windows
5. Open a PR describing: **what it looked like before, what it looks like after, how to verify**

If your change involves one specific machine's environment,
include **only symptoms and commands** in the PR — never real domains, IPs, or passwords.
