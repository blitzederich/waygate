# Waygate

A single macOS app `Waygate.app`: open the app → select a computer on the left (like a chat list) or "This Mac" → enable the devices you want (via the row toggle or "All Computers") → enter your admin password once → selected devices route their internet traffic through this Mac (and its VPN, if active). The device list starts empty: add your own devices via "Find on Network" or "Add by IP Address…". No permanent system daemon or sudoers rule is installed: routing through this Mac only runs while the app is open.

The window is split into two panes. On the left: a pinned "This Mac" row, followed by saved "My Computers" and discovered "Other Devices on Network", with "Find on Network" and "Add by IP Address…" at the bottom. On the right: details and controls for the selected item—for "This Mac": overall status, VPN, global toggles, log, and quit; for a computer: status, "Internet via Mac", public IP, setup/connect, "Restore Direct Internet", "Remove from List", and setup step details. The selected item is remembered across launches.

## How It Works
- When enabled, the app computes the SHA-256 of `Contents/Resources/gateway-core.sh` and runs a single wrapper command as root via the standard macOS admin prompt (`do shell script … with administrator privileges`). The wrapper copies the script to root-owned `/var/run/waygate/gateway-core.sh`, verifies the copy's SHA-256 (aborting on mismatch), and runs `gateway-core.sh launch <app PID> <ctl dir>`.
- `launch` creates a temporary launchd job `app.waygate.gateway` (plist in `/var/run/waygate/job.plist`, `RunAtLoad`, no `KeepAlive`, does not persist across reboots) running `gateway-core.sh run …`, detaching the gateway from the `osascript` authorization session.
- Launch output is written to root-owned `/var/run/waygate/launch.log` and `core.out`; on failure, the app displays the first lines directly in the window.
- Closing the window, Cmd+Q, Quit, Dock Quit, and logout all follow the same path: the app synchronously writes the `stop` file, waits up to 8s on the main thread (`Thread.sleep`, no `.terminateLater`), and exits. A background thread calls `_exit(0)` after 10s as a fallback. The root gateway exits, restores `pf` rules, `pf` token, `forwarding`, and `redirect`, and unloads its launchd job when:
  - you quit the app (`stop` file created in `~/Library/Application Support/Waygate/ctl`, no password needed);
  - the app crashes or is killed (the root watchdog checks both PID and process start time every second);
  - the process receives `SIGTERM`/`SIGINT`.
- From the control directory, root only reads `stop`, `killswitch-off`, and `clients`. `clients` format (addresses from subnets attached to this Mac): `IP` — enabled, follows Mac (NAT); `IP allow=if1,if2` — allowed only via those interfaces (up to 8, priority-ordered, evaluated every second with `route-to` + NAT); `IP via=iface` — pinned to a single interface (legacy format); `IP off` — managed but disabled (no NAT, outbound blocked). If no allowed interface is usable, the device is blocked (fail-closed). Parsing is strict: symlinks are ignored, capped at 4 KB, only valid local-subnet client IPs (last octet 1…254, max 16 unique IPs, Mac's own IPs excluded) are accepted; `IP off` overrides any enabled entry for the same IP. Root state lives in `/var/run/waygate` (root, 755); log in `/var/log/waygate.log`.
- **Trade-off**: any process running as your user can append an IP to `clients` (0600) to share internet or change its egress interface without a password. No other subnets, rules, or commands can be injected via `clients`, and toggling or adding/removing devices while running requires no password.
- **Public IP**: for each enabled computer, the app queries its external IP over SSH (`ssh <user>@<IP>` by key) using `curl`, `wget`, or `python3 urllib` (`ifconfig.me`, `api.ipify.org`, `icanhazip.com`), falling back to connectivity checks (`bash /dev/tcp`, `getent`, `ping`). No packages are installed on the device. Refreshes on mode changes, every 45s, and on manual refresh.
- **`pf` rules**: NAT applies only to **enabled** IPs in `clients` on active (`UP`, non-link-local) IPv4 tunnel interfaces (`utun*`, `ipsec*`, `ppp*`, `tun*`, `tap*`, `wg*`) and physical egress interfaces; local subnets are detected from Mac interfaces into `<dg_lan>`. When an egress tunnel has MTU < 1500 (e.g., Tailscale 1280 or WireGuard 1420), Waygate clamps TCP MSS (`scrub in on <lan> ... max-mss <mtu-40>`) for managed clients to avoid fragmentation across `en0 → utun`. Disabled devices (`IP off`) are blocked from reaching outside `<dg_lan>`. **Kill-switch** (on by default) activates when a VPN was seen (or `ctl/vpn-expected` exists) and the route to `1.1.1.1` leaves via a non-tunnel interface, blocking outbound traffic for follow-Mac devices. `net.inet.ip.forwarding` is only enabled when at least one client is actively routed (restored to its previous value when no clients are active or all are blocked). Changing a device's state flushes its active `pf` states in both directions (`pfctl -k <ip>` and `pfctl -k 0.0.0.0/0 -k <ip>`). Rules live in the `com.apple/waygate` sub-anchor without reloading or flushing the main `pf` ruleset (falling back to a `waygate` anchor only if `com.apple/*` is absent).

## Multiple Devices
On launch, the app scans the Mac's local subnet (or `/24` around the Mac's IP for wider subnets, without `sudo`): ARP table, ping sweep, second ARP pass, port 22 check (`nc -z`), mDNS/Bonjour, and router DNS (`dig`). "Find on Network" re-runs discovery; "Add by IP Address…" adds a host manually.

- **My Computers**: saved in `~/Library/Application Support/Waygate/devices.json` (name, IP, username, MAC, enabled flag, network policy — no passwords or keys). Every change atomically rewrites `ctl/clients` and is picked up within 1s **without password or restart**. Corrupted `devices.json` is moved to `devices.json.broken`.
- **Internet via Mac toggle**: disabling removes NAT and blocks outbound traffic (fail-closed) without removing the device or restoring router internet.
- **All Computers toggle**: toggles all listed devices at once without stopping the root gateway process.
- **Connect via This Mac**: configures Ubuntu/Linux devices running **NetworkManager** (devices without NetworkManager are left untouched).
  1. Tries SSH key auth + `sudo -n` first; otherwise prompts for credentials once in memory (`SSH_ASKPASS` via `askpass.sh` for SSH, stdin for `sudo -S`).
  2. `device-setup.sh preflight` inspects the device read-only and shows what will change before confirmation.
  3. Installs the Mac's public key, verifies key login, uploads and SHA-256 verifies `/usr/local/sbin/waygate-setup`, backs up original NM profiles once to `/var/backups/waygate`, arms a 180s auto-rollback timer (`systemd-run` or detached `sleep`), applies default route (`0.0.0.0/0` metric 100, falling back to `/1` pair, non-zero routes for `nmcli 1.10`, or `ipv4.gateway` for static IPs) + DNS `1.1.1.1 9.9.9.9` + IPv6 disabled, verifies connectivity, and runs `confirm`.
  4. If connectivity fails, it immediately rolls back or lets the 180s timer restore original settings.
- **Restore Direct Internet**: runs `waygate-setup rollback` to restore original NM profiles from `/var/backups/waygate`.

## Mac Networks & Per-Device Allowed Networks
- **Physical networks**: real macOS service names (`networksetup -listnetworkserviceorder`) and Wi-Fi SSIDs (`networksetup -getairportnetwork` / `ipconfig getsummary`).
- **VPNs**: `scutil --nc list` service names and `scutil --nc status` interfaces.
- **Unregistered tunnels**: matches `utun` sockets from `netstat -anv` (or `lsof`) against `ps`, `Info.plist`, LaunchDaemons, and Spotlight (cached), hiding Apple system processes. Diagnostics: `Waygate.app/Contents/MacOS/Waygate --list-networks`.
- **Per-device policy**: "Same as Mac" by default, or an ordered allowlist (`IP allow=if1,if2,…` in `ctl/clients`). Switching to a physical network while Mac is on VPN prompts for confirmation.

## System Paths & Identifiers
App bundle: `Waygate.app` (`app.waygate.Waygate`), launchd label `app.waygate.gateway`, pf anchor `com.apple/waygate` (fallback `waygate`), runtime dir `/var/run/waygate`, log `/var/log/waygate.log`, Linux helper `/usr/local/sbin/waygate-setup` and backups in `/var/backups/waygate`.

## Build & Test
- Build: `./build.sh` (`./build.sh --install` to copy to `~/Applications`).
- Full non-root test suite (297 checks, mocked `pfctl`/`sysctl`/`route`/`ifconfig`/`nmcli`/`ssh`): `./tests/run-tests.sh`.
- Print pf rules for all states without applying: `./Resources/gateway-core.sh rules [ip…]`.
- Emergency cleanup if killed with `kill -9`: `sudo bash ~/Applications/Waygate.app/Contents/Resources/gateway-core.sh cleanup`.
