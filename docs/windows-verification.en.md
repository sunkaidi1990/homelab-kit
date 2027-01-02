# Verifying on Windows

> This project ships 6 PowerShell scripts. Windows-specific behaviour (registering a
> scheduled task, binding port 53, firewall rules, PowerShell 5.1 encoding) **can only be
> verified on Windows**.
>
> This page splits the work into three layers: **which machine you run it on, what command
> you run, and what output counts as passing.**
>
> **Just want the result?** Run this one command on Windows:
>
> ```powershell
> powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
> ```
>
> It runs all six groups of checks, prints a "passed N / failed N / skipped N" summary at the
> end, and writes the full output to `verify-windows.log`. Paste that log into an issue.

---

## 1. Three layers

| Layer | Where it runs | What it proves | What it cannot prove |
|---|---|---|---|
| **L1 · Parse** | Any machine with Docker | The scripts parse cleanly; UTF-8 BOM present | Runtime behaviour |
| **L2 · Parity** | Any machine with Docker | The PowerShell and bash versions produce **byte-identical** output | Windows-only branches |
| **L3 · On the box** | Windows | The Windows branches actually work | — |

Both pipelines are in the repo, so anyone can reproduce them:

```bash
bash scripts/verify-ps-syntax.sh     # L1: parse + BOM check
bash scripts/verify-ps-parity.sh     # L2: diff the two renderers
```

L3 is in the repo too — run `scripts\verify-windows.ps1` on Windows (see section 4).

---

## 2. L1 · Parse check

### Without installing PowerShell (macOS / Linux / anything with Docker)

```bash
bash scripts/verify-ps-syntax.sh
```

It runs the parser inside the official PowerShell container and prints something like:

```
OK    deploy-app.ps1             BOM  token 2695
OK    prereq-check.ps1           BOM  token 2128
OK    probe-env.ps1              BOM  token 2252
OK    render-templates.ps1       BOM  token 2316
OK    verify-home-path.ps1       BOM  token 2156
OK    verify-windows.ps1         BOM  token 3685
OK    install-windows.ps1        BOM  token 508

Result: 7 files, 0 failed
```

**Every BOM column must say `BOM`.** PowerShell 5.1 decodes a BOM-less file as ANSI,
so every Chinese comment and prompt turns into mojibake — **without any error**.

### On Windows itself (nothing to install, 5.1 ships with the OS)

```powershell
Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
  $t = $null; $e = $null
  [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$t, [ref]$e) | Out-Null
  $b = [IO.File]::ReadAllBytes($_.FullName)
  $bom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
  if ($e.Count) { "FAIL  $($_.Name): $($e[0].Message)" }
  elseif (-not $bom) { "WARN  $($_.Name): no BOM, PS 5.1 will garble Chinese" }
  else { "OK    $($_.Name)" }
}
```

---

## 3. L2 · Cross-implementation parity

```bash
bash scripts/verify-ps-parity.sh
```

It runs the bash renderer and the PowerShell renderer on the same `homelab.env` +
`routes.tsv`, then compares the three generated files (`nginx-gateway.conf`,
`nginx-gateway-locations.conf`, `docker-compose.yml`); it then runs the `--dry-run`
of both release scripts against the same app and compares the release plans:

```
Byte-for-byte diff:
  the two outputs are identical

Release plan diff:
  the two release plans are identical
```

**Once this passes, the Windows version is not a second implementation — it is the same
logic in a different syntax.** It still proves nothing about Windows-only behaviour;
that needs the real machine.

---

## 4. L3 · On the box

### 4.0 One command

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

**No configuration needed**: the script builds its own throwaway `homelab.env` + `routes.tsv`
in a temp directory (and deletes it afterwards). It never touches your real config or
`C:\ProgramData\homelab`.

It runs six groups of checks:

| Group | What it checks | Verdict |
|---|---|---|
| 1 Parse + BOM | Every `.ps1` in the repo parses and carries a UTF-8 BOM | Parse error or missing BOM → FAIL |
| 2 probe-env | The environment probe actually runs | Non-zero exit → FAIL |
| 3 prereq-check | The prerequisite inventory actually runs | Non-zero exit → FAIL |
| 4 Rendered output | Renders with a throwaway config and asserts the result | see below |
| 5 Windows-only | Scheduled-task trigger/identity/restart, UDP 53, gateway ports, firewall | see below |
| 6 Docker | CLI, engine, shared network `homelab-net` | Engine not responding → FAIL |

What group 4 asserts (each one is a bug that only shows up after you hit it):

- All three artefacts were produced
- No `@@` placeholder left behind
- The artefacts are **UTF-8 without BOM and LF only** (both a BOM and CRLF make nginx error out)
- `server_name` is the configured domain
- `ssl_certificate` is the **in-container path** `/etc/letsencrypt/live/<domain>/fullchain.pem`,
  not a host path (a host path there means nginx cannot start)
- `location` and `proxy_pass` have their trailing slashes **paired** (a slash on one side only
  makes the backend receive `//api/hello`)
- The compose file has the container name, the 9443→443 port mapping, `external: true`, and the
  certificate mount

Group 5 is skipped wholesale on non-Windows, so the script also works as a smoke test on
Linux/macOS.

**How group 5 decides**: it first checks whether lan-dns is actually installed on this
machine (the scheduled task is registered, or a `lan-dns` process is running):

| Situation | Verdict |
|---|---|
| Nothing installed | everything is `SKIP`, plus a note to run `install-windows.ps1` and re-run |
| Installed, but the task is not registered / the trigger is wrong / UDP 53 is not bound | `FAIL` — that is a real problem |

**When a sub-script fails, its own error message is printed to the console** — you do not
have to dig through the log. Groups 2, 3 and 4 are decided by actually running the
sub-scripts, and their output is folded into this run's output, so the few indented lines
right after "prereq-check exit code 1" are the actual cause.

**How to read the result**:

```
  OK    all .ps1 parse and carry a BOM — 7 files
  FAIL  trigger is "at startup" — got MSFT_TaskLogonTrigger — after a reboot nobody logs in, so it never starts
  SKIP  scheduled task Homelab LanDns — not registered yet (run install-windows.ps1)

========================================
 Result: 14 passed, 1 failed, 5 skipped
========================================
```

- `OK` — passed
- `FAIL` — a real problem; the line tells you what to fix
- `SKIP` — the environment does not have it (Docker not installed, task not registered yet); not an error

A FAIL is usually followed by a few indented lines — those are the sub-script's own error
output. The "1 failed" count is not the useful part; read the lines under it.

The full output is written to `verify-windows.log` in the repo root (already in `.gitignore`).
**Paste that file into an issue/PR** — it is far more useful than a screenshot.

To put the log somewhere else:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1 -LogFile D:\out\verify.log
```

### 4.1 Which PowerShell?

| Version | Where it comes from | Watch out for |
|---|---|---|
| **5.1** | Ships with Windows (`powershell.exe`) | TLS 1.2 not enabled by default (the scripts set it explicitly); Chinese files need a BOM; default output encoding is ANSI |
| **7.x** | `winget install Microsoft.PowerShell` | UTF-8 without BOM by default; the binary is `pwsh`, not `powershell` |

**The scripts must work under both.** Run them with the built-in 5.1 first — that is what
other people's machines will have — then with 7 if you can:

```powershell
pwsh -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

### 4.2 Checking one thing at a time

`verify-windows.ps1` already covers everything below. Run a single script by hand only to
isolate which step broke.

#### `scripts\probe-env.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\probe-env.ps1
```

**Expected**: operating system / architecture / default interface and IP / public IP /
listening ports / disk and memory / reverse-proxy traces / power and sleep / autologin
state, followed by the list of decisions you still have to make.

- **Pass**: the exit IP matches what a browser shows; the interface IP is `192.168.x.x`,
  not `169.254.x.x` (the latter means no DHCP lease)
- **Common failure**: `Get-NetRoute` is missing on trimmed-down images →
  use `route print 0.0.0.0` instead
- **Side effect**: adding `-Write` writes the detected values back into `homelab.env`
  (the original is kept as `.bak`)

#### `scripts\render-templates.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\render-templates.ps1
```

**Expected**: three files under `C:\ProgramData\homelab\gateway\`.

- **Pass**: `server_name` in `nginx-gateway.conf` is your domain, and
  `ssl_certificate` is `/etc/letsencrypt/live/<domain>/fullchain.pem` —
  a **container path, not a host path**. A host path there means nginx cannot start.
- **Common failure**: the template was re-saved from Notepad → it became ANSI →
  the `@@DOMAIN@@` placeholders no longer match

#### `scripts\prereq-check.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1
```

**Expected**: a markdown document in three parts — the A-class self-check table, the
B-class items that need the user, the C-class fallbacks.

- **Pass**: the Docker row says ✅; nothing you already provided shows up in the B section
- **Common failure**: a stale file with the same name in the output directory → delete it first

#### `scripts\verify-home-path.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1
```

**Expected**: six sections (split-horizon DNS on the host / public DNS / port reachability /
whether LAN devices actually use this DNS / the gateway itself / what still has to be
checked from outside), one line each with `OK` or `FAIL` — plus a third status the script
prints in Chinese, `待验证`, meaning "needs a human to check" — and a summary at the end.

- **Pass**: no `FAIL` (the `待验证` items are normal — they cannot be tested from this
  machine, they have to be checked from outside the house)
- **Any FAIL**: look the symptom up in `docs/pitfalls.md` (the script prints the pitfall number)
- **Note**: the script prints with `Write-Host` (coloured). To save the output to a file
  you must redirect all streams:
  `powershell -File scripts\verify-home-path.ps1 *>&1 | Out-File verify.txt`
  (plain `> verify.txt` gives you an empty file on 5.1)
- **Prerequisite**: this script reads your real `homelab.env` (`DOMAIN` / `LAN_IP` and so
  on) and exits if they are empty. `verify-windows.ps1` does not run it — that one checks
  the deployment result, not the script itself.

#### `templates\lan-dns\install-windows.ps1`

**Requires administrator rights** (53 is a privileged port):

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1 `
  -HostsFile C:\ProgramData\homelab\config\lan-dns.hosts `
  -Upstream "223.5.5.5:53,119.29.29.29:53"
```

**Expected**: a task named `Homelab LanDns` in Task Scheduler, state "Running".

Run `verify-windows.ps1` again afterwards — group 5 checks these four for you:

- [ ] The trigger is "**At startup**", not "At log on" — the wrong one means the service
      does not come back after a reboot until somebody logs in
- [ ] "Run whether user is logged on or not" is ticked — otherwise it dies at logoff
- [ ] "If the task fails, restart every 1 minute" is ticked
- [ ] The log lives at `C:\ProgramData\homelab\logs\lan-dns.log`

**Functional check** (do this from **another** device on the LAN, not from the host):

```powershell
nslookup home.example.com 192.0.2.12     # should return your LAN IP
nslookup zzz-nonexistent-homelab-test.invalid 192.0.2.12   # should be NXDOMAIN
```

---

## 5. Three Windows-only pitfalls

None of these can be caught in a container or on macOS — they need the real machine:

### 1. The trigger type of the scheduled task

The installer registers "At startup". Open Task Scheduler and confirm it —
"At log on" shows up as "it works until the next reboot" from the outside.

### 2. Privilege and run-as identity for port 53

- Registering the task with "Run whether user is logged on or not" asks you to store
  credentials once
- With the wrong identity (runs only in a logged-on session that nobody opens) → LAN
  devices get **zero** DNS queries answered, and **nothing is logged as an error**
  (same family of bug as Docker not forwarding LAN-originated UDP)

### 3. Chinese text under PowerShell 5.1

- Every `.ps1` in this repo is UTF-8 **with BOM**
- Open it in Notepad and save → the BOM is lost → Chinese comments and prompts turn to
  mojibake
- After editing any `.ps1`, check the BOM is still there
  (`scripts/verify-ps-syntax.sh` checks it for you)

---

## 6. Filing the result

Paste the result into an issue or a PR. `verify-windows.ps1` already writes the PowerShell
version, the Windows version and every check into `verify-windows.log`, so **paste that file**.

```
$ bash scripts/verify-ps-syntax.sh
Result: 7 files, 0 failed

$ bash scripts/verify-ps-parity.sh
the two outputs are identical

$ powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
  OK    all .ps1 parse and carry a BOM — 7 files
  ...
  FAIL  ...
  SKIP  ...
Result: 14 passed, 1 failed, 5 skipped
```

When you ran something by hand, paste it like this:

```
$ powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1
  OK   ...
  FAIL ...
Result: 1 failed, 2 pending
```

Include the PowerShell version (`$PSVersionTable.PSVersion`) and the Windows version —
the same script behaving differently on 5.1 and 7 is normal.

### A Known On-the-box Record

These scripts have been run on a real Windows machine:

| Item | Result |
|---|---|
| Platform | Windows 10 22H2 (build 22621) / Windows PowerShell 5.1 / not elevated |
| L1 parse + BOM | 6 files, all parse, all carry a BOM (the repo only had 6 `.ps1` files back then) |
| L2 parity with the bash renderer | the two outputs are byte-for-byte identical (the release-plan parity did not exist yet) |
| L3 on the box | 14 passed, 0 failed, 7 skipped |

`deploy-app.ps1` was added later and has only been through L1/L2 in a container — it has
**never run on a real Windows machine**. Run `verify-windows.ps1` once yourself before
using it on Windows for the first time.

All 7 skips come from things that were not installed on that machine: lan-dns
(the task, the process, UDP 53 and the firewall rule), Docker (the CLI), and the gateway
(the two ports). Install lan-dns and Docker and run it again — those checks turn into
mandatory ones.

---

## See also

- [Verification methodology](verification.en.md) — the evidence chain and what L0–L5 mean
- [macOS / Windows item-by-item mapping](os-setup.en.md) — how to install and register services
- [Pitfall library](pitfalls.en.md) — look it up by symptom
