# 06 · Autostart and Power

> English · [中文](06-autostart.md)

> Autostart has four layers of dependency. **Miss one and everything goes down**, and each layer fails in a different way.

---

## The Four-Layer Model

```
① Automatic login (GUI session)
   └─ ② Runtime autostart (Docker Desktop / Docker Engine)
        └─ ③ Container restart policy (unless-stopped)
             └─ ④ Non-container host services (MySQL / split DNS / DDNS / certificate renewal)
```

**Fixing only ②③④ and not ① still leaves the whole house down after a power-loss reboot.**

Docker Desktop is a GUI application, **it does not start without a login session**.
On macOS the user-level items in `~/Library/LaunchAgents/` (DDNS, port self-healing, certificate
renewal, object storage, Tailscale) **are not loaded without a login**.

Windows is the same: Docker Desktop needs a login, and only the "Run whether user is logged on or
not" option in the scheduled task lets it come up with nobody logged in.

---

## Health Check (Check First, Do Not Guess)

```bash
# ① Automatic login
defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>&1 | head -2
ls /etc/kcpassword 2>&1 | head -1          # this file exists means automatic login was set

# Whether it powers on automatically after a power loss
pmset -g custom | grep -E "autorestart"     # 0 = it will not power on automatically

# Precondition for ①: full-disk encryption
fdesetup status | head -1                  # FileVault Enabled = On

# Whether the default route goes over Ethernet or Wi-Fi
route -n get default | grep interface

# ② Docker autostart (note it is settings-store.json, not settings.json)
grep -o '"AutoStart": *[a-z]*' \
  ~/Library/"Group Containers/group.com.docker/settings-store.json"

# ③ Any containers that slipped through
DOCKER=/Applications/Docker.app/Contents/Resources/bin/docker
for c in $($DOCKER ps -aq); do
  $DOCKER inspect -f '{{.Name}} {{.HostConfig.RestartPolicy.Name}}' "$c" |
    awk '$2 !~ /unless-stopped|always/'
done

# ④ Who manages the host processes: not in launchctl = started by hand, lost on reboot
launchctl list | grep -iE "homelab|docker|tailscale|cloudflared"
lsof -nP -iTCP:3306 -sTCP:LISTEN | head -3

# Sleep
pmset -g custom | grep sleep                # not 0 means something will put it to sleep
pmset -g assertions                         # who is holding NoIdleSleepAssertion
```

The Windows equivalent:

```powershell
Get-NetTCPConnection -State Listen | Where-Object LocalPort -eq 3306
powercfg /requests                           # who is blocking sleep
Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' |
  Select-Object AutoAdminLogon, DefaultUserName
```

---

## How to Fix Each Layer

### ① Automatic Login

**State the cost first**: anyone who physically touches this machine's screen can go straight into
the desktop — the credentials, `.ssh`, tokens and browser sessions are all in there.

**More important is the boundary that full-disk encryption draws**:

| | Full-disk encryption off | Full-disk encryption on |
|---|---|---|
| Recovery after a power loss | Possible | **Impossible** |
| The disk is taken away | Credentials are readable | Credentials are not readable |

With FileVault / BitLocker on, the machine stops at the disk unlock screen at boot:
**the operating system has not even started and there is no network**, so neither SSH nor remote
control can connect — someone has to be at the machine to type the password.
After unlocking, the login password usually still has to be entered once more.

> **This is a trade-off, not simply "better".**
> Unattended operation means turning full-disk encryption off (plaintext disk); data safety means accepting that someone must unlock it on site.
> Report it honestly, **do not describe "automatic login + auto power-on after a power loss" as an unattended solution**.

macOS:
```bash
sudo defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string <username>
```

Windows: in `netplwiz`, untick "must enter a password"; or set the registry
`HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon`
values `AutoAdminLogon=1`, `DefaultUserName`, `DefaultPassword`
(**the password is stored in the registry in plaintext**).

### ② Runtime Autostart

- macOS: Docker Desktop → Settings → General → *Start Docker Desktop when you sign in*
- Windows: Docker Desktop → General → the toggle with the same name

**Watch out for the write-back on exit**: when Docker Desktop exits it writes the in-memory
configuration back into `settings-store.json`, so **the GUI checkbox is the source of truth**,
and afterwards you should confirm that `AutoStart` is still `true`.

### ③ Container Restart Policy

Add this to every service in the compose file:

```yaml
restart: unless-stopped
```

Containers with `no` / `never` do not come back up by themselves after a restart.

### ④ Host Services

Every non-container service needs an entry in the service manager.

**macOS**: user-level entries go in `~/Library/LaunchAgents/`, the ones that need root (split DNS)
go in `/Library/LaunchDaemons/`.

```bash
plutil -lint ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl list | grep com.example.homelab.mydaemon   # the first column is the PID, it only counts as up if it is not -
launchctl kickstart -k gui/$(id -u)/com.example.homelab.mydaemon
```

**Windows**: Task Scheduler, trigger "At startup",
tick "Run whether user is logged on or not", and retry every 1 minute after a failure.

```powershell
Register-ScheduledTask -Xml (Get-Content .\mydaemon.xml) -TaskName "Homelab MyDaemon"
Restart-ScheduledTask -TaskName "Homelab MyDaemon"
```

---

## Common Pitfalls

### The Service Manager Shows `-`

The plist / scheduled task was written but **the load command was never executed** (pitfall 34).

### The Database Starts and Exits, and the Log Repeatedly Reports the Port in Use

**The instance you started by hand is still alive**, the manager started another one, and the two
fight over the same port.

The correct order (about 10 seconds of downtime):

```bash
# shut the old process down properly first
mysqladmin --socket=<socket> -uroot shutdown
# then let the manager take over
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.homelab.mysql.plist
```

Doing it the other way round leaves an orphan instance holding the port, and the log fills up with
bind failures (pitfall 33).

### Sleep Policy

**Disable sleep**: macOS `sudo pmset -a sleep 0`;
Windows `powercfg /change standby-timeout-ac 0`.

**But watch the sleep assertions**: IDEs and remote-control software often hold
`NoIdleSleepAssertion`, and **the machine sleeps as soon as that process exits**, which cuts off
the public ingress (pitfall 35).
It is the prime suspect for "everything is down on the internet after midnight".

### The Docker UI Will Not Open, but All Containers Are Running

**The GUI is hung**, this is not an outage. First confirm layer by layer that the services are
alive, then decide about the dashboard:

```bash
pgrep -f "Helper (Renderer)"     # empty = the page process is gone = the GUI is hung
```

For the fixes from the smallest cost to the largest, see pitfall 36 in `docs/pitfalls.en.md`.

---

## Real Verification

**Correct configuration does not mean it works after a reboot.**

Pick a time that does not affect anyone else and **really reboot once**, do not touch the keyboard
the whole time, and 10 minutes later hit the public ingress from **outside the home**.

If it does not come up, work down the four layers from the top:

```bash
launchctl print gui/$(id -u)/com.homelab.mysql
docker logs <container>
tail -50 $HOMELAB_ROOT/logs/mysqld.err
```

Windows:

```powershell
Get-ScheduledTaskInfo -TaskName "Homelab MyDaemon"
Get-WinEvent -LogName System -MaxEvents 50
```
