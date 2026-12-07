<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Waygate icon" />
</p>

<h1 align="center">Waygate</h1>

<p align="center">
  <strong>Turn your Mac into a smart LAN &amp; VPN gateway for any device on your network.</strong>
</p>

<p align="center">
  <a href="https://github.com/blitzederich/waygate/actions/workflows/ci.yml"><img src="https://github.com/blitzederich/waygate/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
  <img src="https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-34C759?style=flat-square" alt="Universal Binary" />
  <img src="https://img.shields.io/badge/Swift-Zero%20Dependencies-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
  <img src="https://img.shields.io/badge/Languages-EN%20%7C%20RU%20%7C%20%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87%20%7C%20%E6%97%A5%E6%9C%AC%E8%AA%9E-5856D6?style=flat-square" alt="4 Languages" />
  <img src="https://img.shields.io/badge/License-MIT-gray?style=flat-square" alt="MIT License" />
</p>

<p align="center">
  <strong>English</strong> · <a href="docs/README.zh-CN.md">简体中文</a> · <a href="docs/README.ja.md">日本語</a> · <a href="docs/README.ru.md">Русский</a>
</p>

---

**Waygate** is a lightweight native macOS app that shares your Mac's internet connection — including active VPNs and tunnels — with other devices on your local network using macOS's built-in `pf` firewall and NAT.

Route an **iPhone, iPad, Apple TV, PS5, Xbox, Android, Windows PC, or Linux machine** through your Mac's VPN in seconds — without installing VPN apps on every device or flashing custom router firmware.

<p align="center">
  <img src="docs/images/overview-dark.png" width="840" alt="Waygate main window — active VPN gateway and Mac networks" />
</p>

## Why Waygate?

I use a Mac alongside several Linux machines at home, with multiple VPNs running on the Mac. I didn't want to install, configure, or leave VPN clients scattered across every Linux box — keeping the VPNs on the Mac and routing the other machines through it is much cleaner. And while traveling across East Asia, I kept running into the same need: quickly sharing my Mac's VPN with a phone, tablet, TV, or another device on the same Wi-Fi without touching the router or installing extra apps. Waygate solves both in one native macOS app.

## Features

- **Works with any LAN device** — iPhone, iPad, Android, Windows, Apple TV, PS5, Xbox, and Linux. Built-in copyable settings and an interactive step-by-step guide per platform.
- **Per-device network routing** — let a device follow your Mac's active route (*Same as Mac*), or pin it to specific VPNs, tunnels, or physical interfaces with priority fallback (`pf route-to` + NAT).
- **Fail-closed kill-switch** — if your VPN drops, managed devices are immediately cut off from leaking traffic over your ISP (with explicit confirmation before allowing VPN bypass).
- **1-click Linux setup & rollback** — automatically configures NetworkManager on Linux computers over SSH with a 180-second auto-rollback failsafe, plus a toolbar button to open an SSH terminal in one click.
- **Menu Bar background mode** — close the window and keep Waygate running quietly in your menu bar with a custom status icon and instant per-device toggles.
- **Zero permanent system footprint** — no background daemon persists across reboots, no `sudoers` edits, and `/etc/pf.conf` is never modified. Quitting restores `pf` and `sysctl` automatically.
- **Native macOS UI in 4 languages** — built in pure SwiftUI with macOS Liquid Glass support, zero external dependencies, and live restart-free switching between **English**, **Русский**, **简体中文**, and **日本語**.

## Screenshots

<table>
  <tr>
    <td align="center" width="66%">
      <img src="docs/images/device-routing-dark.png" alt="Per-device network routing and fail-closed kill-switch" />
      <br />
      <sub><strong>Per-device routing &amp; kill-switch</strong> — pick allowed VPNs per device, view external IP, and launch SSH in one click</sub>
    </td>
    <td align="center" width="34%">
      <img src="docs/images/menubar-dark.png" width="260" alt="Waygate menu bar popover" />
      <br />
      <sub><strong>Menu Bar mode</strong> — quiet background gateway with instant toggles</sub>
    </td>
  </tr>
</table>

## Download & Install

### Option 1: Prebuilt DMG (Universal — Apple Silicon & Intel)

1. Download the latest `Waygate-*.dmg` from [**Releases**](https://github.com/blitzederich/waygate/releases).
2. Drag **Waygate.app** into **Applications**.
3. **First launch (unsigned beta build):** because beta builds are ad-hoc signed (not yet notarized with an Apple Developer ID), macOS Gatekeeper may show *"Waygate is damaged"* or block opening it. Remove the quarantine attribute once in Terminal:

   ```bash
   xattr -cr /Applications/Waygate.app
   ```

   Then open **Waygate** normally.

### Option 2: Build from Source

Requires Xcode / Swift Command Line Tools on macOS 13+:

```bash
git clone https://github.com/blitzederich/waygate.git
cd waygate
./build.sh --install
open ~/Applications/Waygate.app
```

## Connecting Devices

### iPhone, iPad, Android, Windows, PS5, Apple TV
1. Select the discovered device under **Other Network Devices** (or click **Add Computer by IP** and leave the SSH username blank).
2. Click **Add & Open Guide…** — Waygate shows ready-to-copy values (`IP Address`, `Subnet Mask`, `Router`, `DNS`) and platform-specific steps.
3. Turn on **Via This Mac** — traffic immediately routes through your Mac (and its VPN).

### Linux Computers (Automatic SSH Setup)
1. Select the Linux host under **Other Network Devices** and click **Connect via This Mac**.
2. Waygate inspects NetworkManager read-only first, shows every planned change, backs up your original network config to `/var/backups/waygate`, and arms a 180s auto-rollback timer in case connectivity is lost.
3. Click **Restore Direct Internet…** anytime to revert cleanly to your router.

## Security & Privacy

Waygate handles network routing on your Mac, so transparency matters:

- **100% local & zero telemetry** — no accounts, no analytics, no outbound calls except optional public-IP checks (`ifconfig.me` / `api.ipify.org` / `icanhazip.com`).
- **Ephemeral root helper** — when turned on, Waygate verifies the SHA-256 hash of its bundled `gateway-core.sh` before starting a temporary `launchd` job (`app.waygate.gateway`, `KeepAlive=false`) that watches the app PID and automatically tears down its `waygate` pf anchor and restores `net.inet.ip.forwarding` on quit or crash.
- **No stored passwords** — SSH/sudo passwords during Linux onboarding stay strictly in memory (never written to disk, logs, or process arguments).
- **Strict input validation** — the root core only reads validated private LAN IPv4 addresses and interface names from `ctl/clients` (`0600`) and never executes data from user-writable paths.

For full implementation details, pf rules, and threat-model notes, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Building & Testing

```bash
# Native release build
./build.sh

# Build & install to ~/Applications
./build.sh --install

# Universal binary (arm64 + x86_64) + compressed .dmg + SHA256SUMS.txt
./build.sh --universal --dmg

# Full non-root test suite (297 tests with mocked pfctl/sysctl/route/nmcli/ssh)
./tests/run-tests.sh

# Preview pf rules for all gateway states without applying anything
./Resources/gateway-core.sh rules
```

## Feedback & Contributions

If you run into a bug, an edge case with your VPN or device, an unnatural translation, or simply have an idea to share — please feel free to [open an issue](https://github.com/blitzederich/waygate/issues) or submit a pull request. Every piece of feedback and every translation fix is deeply appreciated — together we can make Waygate genuinely helpful and enjoyable for everyone.

## License

[MIT](LICENSE)
