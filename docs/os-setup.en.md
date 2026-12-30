# macOS / Windows Item-by-item Mapping

> The architecture-level parts are OS-independent; this page only lists **the parts that must
> be swapped per platform**.
> All commands assume `homelab.env` is already filled in and has been `source`d.

---

## Quick Reference Table

| Item | macOS | Windows |
|---|---|---|
| Docker CLI path | `/Applications/Docker.app/Contents/Resources/bin/docker` | `"C:/Program Files/Docker/Docker/resources/bin/docker.exe"` |
| Docker orchestration | `docker compose` (v2 plugin) | `docker compose` (v2 plugin) |
| Host reaching a service inside a container | `host.docker.internal` | `host.docker.internal` |
| Disable sleep | `sudo pmset -a sleep 0` | `powercfg /change standby-timeout-ac 0` |
| Auto power-on after power loss | `sudo pmset -a autorestart 1` | Set *Restore on AC Power Loss* in the BIOS |
| Automatic login | `defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string <username>` | Tick it in `netplwiz`, or set the registry key `AutoAdminLogon` |
| Full-disk encryption | FileVault | BitLocker |
| Register a system service | launchd (plist) | Task Scheduler / Windows service |
| Bind port 53 | root LaunchDaemon | Scheduled task running as administrator |
| Native MySQL install | Official tar package + LaunchAgent | Official zip package + `mysqld --install` |
| Path separator | `/` | `\` or `/` (both Node and PowerShell accept `/`) |
| Path case sensitivity | Insensitive by default | Insensitive by default, but Linux inside containers is sensitive |

---

## 1. Docker

### macOS

The Docker Desktop CLI **is not in the system PATH**, so scripts must use an absolute path:

```bash
DOCKER_BIN=/Applications/Docker.app/Contents/Resources/bin/docker
```

### Windows

```powershell
$DOCKER_BIN = "C:/Program Files/Docker/Docker/resources/bin/docker.exe"
```

### Pitfalls on Both Sides

- **Desktop Docker is a GUI application**: without a login session it does not start.
  The first layer of "autostart on boot" is automatic login, not a Docker setting.
- **`host.docker.internal` works natively** (the same on Docker Desktop for macOS / Windows).
  Only Linux Docker Engine needs `extra_hosts: ["host.docker.internal:host-gateway"]`.
- **A single-file bind mount may not pick up the change**: after an in-place rewrite on the
  host side, the container may still be holding a half-written old copy.
  How to confirm: compare the line counts; the only reliable fix is to **recreate the container**:

  ```bash
  $DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
  wc -l ./nginx-gateway.conf     # the two numbers disagree = the container sees the broken copy
  $DOCKER compose up -d --force-recreate gateway
  ```

  Before changing the config, pre-validate the syntax with `nginx -t` in a throwaway container,
  so that syntax errors are caught before the recreation.

---

## 2. Power and Sleep

A server that gets put to sleep is the most common kind of "the whole house is unavailable at
midnight".

### macOS

```bash
sudo pmset -a sleep 0 displaysleep 10 disksleep 0
sudo pmset -a autorestart 1
```

Check whether another process is holding off sleep (IDEs and remote-control software often hold
`NoIdleSleepAssertion`):

```bash
pmset -g assertions
```

### Windows

```powershell
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
powercfg /change monitor-timeout-ac 10
```

Check who is holding it:

```powershell
powercfg /requests
```

> As soon as the process holding the sleep assertion exits, the machine sleeps and the public
> ingress is cut.
> This is the prime suspect for "everything is down after midnight".

---

## 3. Automatic Login

**It is not an option, it is a precondition**: Docker Desktop is a GUI application and does not
start without a login; the user-level autostart items (DDNS, port self-healing, certificate
renewal, object storage) are likewise "user-level LaunchAgent" items on macOS and are not
loaded without a login.

**But automatic login ≠ unattended operation.** With full-disk encryption (FileVault /
BitLocker) on, the machine stops at the disk unlock screen at boot: the OS has not even
started, there is no network, and neither SSH nor remote control can connect — someone has to
be at the machine to type the password.
After unlocking, the login password usually still has to be entered once more.

| | Full-disk encryption off | Full-disk encryption on |
|---|---|---|
| Recovery after a power cut | Automatic once the automatic login happens | **Impossible**, the password has to be typed on site |
| Cost | Plaintext disk, credentials are readable if the machine is taken | Someone has to be on site |

State this honestly in documentation and reports; do not treat "automatic login + auto
power-on after power loss" as an unattended solution.

### macOS

```bash
sudo defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string <username>
```

### Windows

In `netplwiz`, untick "must enter a password" and fill in both password fields; or write the
registry:

```
HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon
  AutoAdminLogon = 1
  DefaultUserName = <username>
  DefaultPassword = <password>      ← the password is stored in the registry in plaintext
```

---

## 4. Registering a System Service

### macOS: launchd

User-level (not loaded without a login) goes in `~/Library/LaunchAgents/`,
system-level (loaded at boot, needs root) goes in `/Library/LaunchDaemons/`.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.example.homelab.mydaemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>/absolute/path/to/daemon</string>
        <string>--flag</string>
        <string>value</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardOutPath</key><string>/var/log/example.log</string>
    <key>StandardErrorPath</key><string>/var/log/example.err</string>
</dict>
</plist>
```

Loading and inspection:

```bash
plutil -lint ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl list | grep com.example.homelab.mydaemon   # the first column is the PID; it only counts as up if it is not -
launchctl kickstart -k gui/$(id -u)/com.example.homelab.mydaemon
```

Pitfalls:

- `launchctl list` showing `-` = the plist is written but **not bootstrapped**.
- The semantics of `KeepAlive.SuccessfulExit=false`: restart automatically after a crash,
  but a normal exit (0) **does not silently resurrect**, which is convenient for maintenance.
- Do not add `--daemonize` to the service: launchd wants a foreground process; daemonizing it
  makes launchd think it exited immediately and relaunch it over and over.
- **A process you started by hand cannot simply be bootstrapped** — the second instance will
  fight over the same port and the error log will be full of noise. The correct order is: shut
  the old process down properly first, then bootstrap.

### Windows: Task Scheduler

Importing an XML template is the easiest way (see `templates/services/`):

```powershell
Register-ScheduledTask -Xml (Get-Content .\mydaemon.xml) -TaskName "Homelab MyDaemon"
```

Key settings:

- Trigger: **at computer startup** (not at logon)
- Tick "Run whether user is logged on or not"; ticking it requires storing credentials
- Tick "If the task fails, restart every 1 minute"

You can also register it as a Windows service (better suited to long-running backends):

```powershell
sc.exe create HomelabMyDaemon binPath= "C:\ProgramData\homelab\mydaemon.exe --flag" start= auto
```

There is no equivalent of `launchctl kickstart` on Windows, use:

```powershell
Restart-ScheduledTask -TaskName "Homelab MyDaemon"
```

---

## 5. Split-horizon DNS (needs port 53)

53 is a privileged port, both platforms need elevation.

### macOS

Install it as a root LaunchDaemon:

```bash
sudo sh ./install-macos.sh
```

### Windows

Run the scheduled task as administrator, or register the binary as a service with NSSM:

```powershell
nssm install HomelabLanDns "C:\ProgramData\homelab\lan-dns.exe" -listen :53 -hosts "C:\ProgramData\homelab\config\lan-dns.hosts"
nssm set HomelabLanDns AppExit Default Restart
nssm start HomelabLanDns
```

> The Go source is cross-platform, `GOOS=windows GOARCH=amd64 go build` is enough,
> not a single line of the business logic has to change.

---

## 6. MySQL

### macOS

The official tar package has no installer, so install and supervise it yourself:

```bash
mysqld --initialize-insecure --basedir=$MYSQL_HOME --datadir=$HOMELAB_ROOT/data/mysql
```

Then write a LaunchAgent to bring it up (template see `templates/services/`).
Mind `KeepAlive.SuccessfulExit=false`, and **do not** add `--daemonize`.

### Windows

The official zip build can be registered directly as a system service (autostart on boot, for
free):

```powershell
& "$env:MYSQL_HOME\bin\mysqld.exe" --install MySQL --defaults-file="$env:HOMELAB_ROOT\config\my.ini"
Start-Service MySQL
```

---

## 7. Certificate Issuance

`acme.sh` is a shell script; run it directly on macOS / Linux;
**on Windows it has to run inside WSL or Git Bash**, and the issued result is then copied back
to Windows for nginx to use.

```bash
# DNS-01 (the only viable option when 80/443 are unreachable)
export CF_Token="xxxx"
export CF_Account_ID="yyyy"
acme.sh --issue --dns dns_cf -d "$DOMAIN" --keylength ec-256
```

Other DNS providers are in `acme.sh/dnsapi/`: `dns_ali`, `dns_dp`, `dns_gandi`,
`dns_tencent`, `dns_namesilo` and so on.

Pitfalls:

- **acme.sh returns exit code 2 when "the certificate already exists and the renewal time has
  not come"** — that is not a failure. Writing `|| exit 1` in the script misreads it as an
  issuance failure.
- After replacing the certificate, reload nginx: `$DOCKER exec homelab-gateway nginx -s reload`.

---

## 8. Firewall

### macOS

The application firewall does not block inbound traffic by default, but Docker inserts rules
into the firewall on its own.
If you find that a port is unreachable from the LAN, check this first:

```bash
/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate
```

### Windows

Docker Desktop will ask for "a firewall exception is required"; just accept it.
To add a rule manually:

```powershell
New-NetFirewallRule -DisplayName "homelab gateway https" -Direction Inbound -Protocol TCP -LocalPort 9443 -Action Allow
```

> **Allow only the gateway's one port.** Do not publish the backend containers to `0.0.0.0`,
> otherwise every device on the LAN (including guest phones and IoT) can connect to the
> backends directly and bypass every rule on the gateway.

---

## 9. Paths and Case

- **Use forward slashes `/` on Windows**: Node, PowerShell and Python all accept them, and
  they save a layer of escaping compared with `\`. Be especially careful with `\` in volume
  paths written into compose.
- **Inside a container it is Linux, so paths are case-sensitive**. On the host `App/` and
  `app/` are the same directory, but after mounting they are two. The mounted path must
  match the one in the image.
- **`C:/ProgramData/homelab`** is a good choice on Windows: readable by all users, not inside
  a user directory (so it is not lost when an account is recreated), and not synced by OneDrive.

---

## 10. Quick Reference: Platform-specific Pitfalls

### macOS

- Leftover interface alias addresses (left over from `ifconfig en0 -alias`) are not cleared by
  a DHCP renewal; the system prefers it, cannot find the matching gateway, and the menu bar
  icon turns into an error state.
  Clean up: `sudo ifconfig en0 -alias <staleIP>`, then `sudo ipconfig set en0 DHCP` if needed.
- `networksetup -getairportnetwork` masks the SSID when the "Location" permission is missing
  and wrongly reports "not connected to a wireless network". Use
  `system_profiler SPAirPortDataType` to see the real state.
- Processes started from the GUI have **no `TERM`** in their environment. Some CLIs (the macOS
  build of Tailscale is one of them) do not connect to the local daemon when `TERM` is
  missing, and instead try to bring up the GUI and fail — the caller then sees "the service is
  not running". Just set `TERM=xterm-256color` explicitly in the child process environment.
- When calling an external command from Swift `Process`: **reading stdout to EOF first and
  then calling `waitUntilExit()` with no timeout** hangs forever; stdout and stderr must be
  read **concurrently**, otherwise a pipe that fills up to 64KB deadlocks the other side.

### Windows

- In Docker Desktop's Linux container mode, `127.0.0.1` inside the container is the container
  itself; reaching a host service requires `host.docker.internal`.
- A relative-path script in a scheduled task does not run in the script's directory. Write
  absolute paths on the command line.
- File names cannot contain `: * ? " < > |`; container names and volume names have to avoid
  them too.
- WSL's `localhost` forwarding and Hyper-V's dynamic IP behave differently across versions,
  so do not assume a specific IP in the verification script.
