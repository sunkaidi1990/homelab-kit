# 00 · Prerequisites Inventory and Completion

> English · [中文](00-prerequisites.md)

> The most common reason a deployment stalls halfway is not that the technology is hard, but that **something is missing**:
> Docker isn't installed, there is no domain, the router password is unknown, the DNS API token was never created, the machine is behind CGNAT.
>
> This page defines what the Agent does when it hits a gap:
> **Finish everything you can do yourself; for everything that needs the user, say it all at once — "why / what you do / how we know it is done".**
>
> The deliverable of this procedure is a **prerequisites checklist** (English template
> `templates/prereq-checklist.template.en.md`, Chinese template
> `templates/prereq-checklist.template.md`; pick the one matching the user's language),
> shown to the user at the end of Phase 0: what has already been filled in automatically, and what still needs one step from them.

Run the inventory script once to get the pass/fail results, don't guess:

```bash
bash scripts/prereq-check.sh              # print
bash scripts/prereq-check.sh --write      # write to prereq-checklist.md
# Windows: powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1 [-Write]
```

---

## 1. Three Kinds of Gaps, Three Kinds of Actions

| Class | Definition | What the Agent does |
|---|---|---|
| **A · Fill it yourself** | The solution is certain and the user is not needed | **Just do it and self-check afterwards**, don't ask the user |
| **B · Needs the user** | Only the user has it: accounts, passwords, payment, hands-on operation | List them all at once, with steps, with acceptance criteria |
| **C · Degrade around it** | The missing thing has an alternative | Explain the cost, give the alternative, **let the user choose** |

**The most common mistake is treating A as B.**
When the user says "I didn't install Docker", that is not a reason to make the user install it — that is a reason for the Agent to install it.
When the user says "I don't know the router password", that is something the user has to do (look it up / reset it), not something the Agent can guess.

---

## 2. Class A: Completed by the Agent Itself

**Premise**: installing software and changing system configuration are "actions that affect the user's machine",
so by rule 3 you first read out what is going to be installed and get the user's confirmation. A batch install can be read out in one go; there is no need to ask item by item.

| Item | How to install | Pass condition |
|---|---|---|
| Docker Desktop (macOS / Windows) | `brew install --cask docker-desktop`; on Windows use the official installer | `docker info` prints output |
| Docker Engine + compose plugin (Linux) | The distribution's package manager | `docker compose version` |
| Starting the Docker daemon | macOS: `open -a Docker`; Linux: `systemctl enable --now docker` | `docker info` works |
| Go 1.21+ (for building lan-dns) | `brew install go` / the official tarball | `go version` |
| Native MySQL instance | The official tar/zip package, `--initialize-insecure`, then register a system service | `mysql -e 'select 1'` works |
| Application database + account + random password | The Agent generates the password, creates the database and the user | `mysql -e 'show databases'` shows the database |
| acme.sh | `curl https://get.acme.sh \| sh -s email=<your-email>` | `acme.sh --version` |
| Runtime directory structure | `mkdir -p $HOMELAB_ROOT/{gateway,apps,config,data,logs,scripts}` | The directories exist |
| Shared Docker network `homelab-net` | `docker network create homelab-net` (create it only once) | `docker network ls \| grep homelab-net` |
| Random password / token | `openssl rand -base64 24` | Written into a file with 600 permissions |
| Opening a port in the Windows firewall | `New-NetFirewallRule`, **open only the one gateway port**; **this needs administrator rights**, so do it in a PowerShell running as administrator | It is visible in the rule list |
| python3 (the DDNS script needs it) | `brew install python3` / the official installer | `python3 --version` |
| cloudflared (only for the tunnel entry) | `brew install cloudflared` / the official installer; after that `cloudflared tunnel login` authorises in the browser | `cloudflared --version` |
| Scheduled task / launchd registration | See `references/06-autostart.en.md` | The process PID is not `-` |

### Rules

1. **Run the pass condition right after each install.** If it does not pass, stop and investigate; don't stack installs on top of each other.
2. **Prefer domestic mirrors for downloads.** Official sources timing out is the norm,
   so try the Alibaba Cloud / Huawei Cloud / gitee mirrors first, then fall back to the official source.
3. **Generate any credential the Agent can generate** (database password, S3 key, random token),
   write it into a file with `chmod 600`, and tell the user "which file, which field" the password is in —
   tell them the **location**, and don't print the password itself to the terminal, to the logs, or into the conversation.
4. **Do not mix installation with application deployment.** Install the runtime, verify it, pass the check, and only then move on to the next phase.

---

## 3. Class B: Must Come from the User

The way you ask has hard requirements; leave out one and it turns into drip-feeding:

1. **Ask everything at once**, in batches of 3–5, not one question per solved item.
2. **Every item must state three things**: why it is needed → what exactly you do → how to verify when it is done.
3. **Do not make the user paste passwords into the conversation.** Have the user fill them into the designated file; the Agent reads but never prints.
4. **As soon as the user answers, write it into the configuration and keep moving**; don't sit and wait for the next trigger.

| Item | Why only the user can do it | Concrete steps for the user | Acceptance |
|---|---|---|---|
| Domain | It has to be paid for and registered | Buying criteria (cheap, supports DNS API, can change NS) + the first thing to do after registering | `dig NS <domain>` finds something |
| Cloudflare account + NS change | It requires an email registration and possibly 2FA | Add the site in the Dashboard → copy the two NS records → change the NS at the registrar | `dig NS` returns Cloudflare's NS |
| DNS API token | The key has to be created in the backend | Create a token that may only "edit DNS" and "read the zone" (`Zone:DNS:Edit` + `Zone:Zone:Read`), **scoped to this one domain**, not Global | `acme.sh --issue` succeeds |
| Router / ISP ONT admin password | Only the user knows it | Try the default password on the device label first → after logging in, **change the default password** and remember it separately | Can log in and save one rule |
| Administrator rights | Binding port 53, registering services / scheduled tasks and opening firewall rules all need elevation, and only the user has the password | macOS uses `sudo`, Windows uses a PowerShell running as administrator; you type the password, the agent does not | The elevated command runs |
| Whether the public IP is real | You have to see whether the carrier gave you a public address | The ISP ONT's WAN port address vs. an IP lookup service; if the two differ, it is usually CGNAT | The mapped port can be connected to from the internet |
| Whether 80 / 443 are blocked | It has to be tested **from outside** | Use phone cellular data or an external speed-test node to reach `http://<domain>` / `https://<domain>` | The conclusion is written into `TLS_MODE` |
| Credentials for the backup target | The user's own NAS / server | Create a least-privilege account and add the Agent's public key to `authorized_keys` | `ssh <user>@<host>` connects without a password |
| Auto-login / BIOS autostart after power loss | It has to be clicked in the local UI / in the BIOS | Step-by-step guidance (see `references/06-autostart.en.md`) | The service comes up on its own after a reboot |
| One access from outside the home | Acceptance has to be done from outside; a test over your own Wi-Fi does not count | Turn Wi-Fi off on the phone and open it once over cellular; or use a registration-free multi-location speed-test service | The external access returns 200 |

> Note the token permission scope in row 3: **do not give a Global API Key**.
> DNS edit rights for one domain are enough; scoped to that zone, the blast radius stays under control when something goes wrong.

---

## 4. Class C: Fallback Plans When Something Is Missing

A fallback plan must **state its cost clearly** and let the user choose; you cannot decide for them — especially when the exposure surface is involved.

| What is missing | Fallback | Cost | How to choose |
|---|---|---|---|
| Domain | The temporary domain of a Cloudflare Tunnel / a self-signed certificate + access by IP | The temporary domain changes on every restart; clients have to manually trust a self-signed certificate | If you are going to use it long-term, get a domain |
| No Cloudflare account | Alibaba Cloud / Tencent Cloud DNS API (`dns_ali` / `dns_tencent`); or HTTP-01 | You have to open an account with another provider; HTTP-01 requires port 80 to be reachable from outside | If 80 is blocked, use another provider's DNS API |
| Public IP (CGNAT) | Only a Cloudflare Tunnel will work | Traffic goes through a third-party edge; if the Tunnel goes down, everything goes down | Ask the carrier whether they can give you a public IP |
| Router admin password | The user configures it themselves; or switch to a tunnel (**no port mapping required**) | The tunnel approach gives no certainty about port mapping | See which one the user would rather do |
| One access from outside the home | Phone cellular data (turn Wi-Fi off); or a registration-free multi-location speed test | Data usage | The phone is the least effort |

---

## 5. How Credentials Are Handed Over

1. **Not into the repository**: put the credential files in `$HOMELAB_ROOT/config/`, `chmod 600`,
   and make sure `.gitignore` covers them (see `docs/security.en.md`).
2. **Not into the conversation, not into the logs**: the Agent does not `echo` passwords; the scripts do not write passwords into log files.
3. **Generate what you can generate**: for things like database passwords and S3 keys, the Agent generates them and writes them into a 600 file,
   and tells the user only the "file path + field name".
4. **What only the user knows** (router password, account login password): have the user fill it into the designated file,
   or use it on the spot without persisting it. **Do not make the user paste the password into the conversation.**
5. **One credential per purpose**: do not reuse the router password, the database password, and the Cloudflare token.
   Password reuse means that a single credential leak compromises everything.

---

## 6. How to Use the Inventory Checklist

At the end of Phase 0, the Agent produces a filled-in checklist (templates:
`templates/prereq-checklist.template.en.md` / `.md` — pick the one matching the user's
language), with three sections:

```
1. Filled in automatically by the Agent  —— each item with "how it was done" and "pass result"
2. Needs your help (N items)              —— each item with "why / what you do / how to verify / where to fill it in"
3. Fallback plan                          —— the alternative and the cost for what is missing, waiting for the user's choice
```

After handing over the checklist, **immediately keep doing the parts that can be done**; don't let the whole process stall while waiting for the user's answers.

---

## 7. The Phase 0 Pass Condition

- Every Class A item in the checklist is "done + self-check passed"
- Every Class B item is either "obtained", or "the user explicitly said no + the fallback plan is recorded"
- There is no state of "stuck waiting for the user but not yet asked"
- There is no TODO in `homelab.env`
