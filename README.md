# MESHGUARD

**Automated Linux DNS Routing & Resilient AdGuard Failover over Tailscale**  
*Authored and maintained by [Sathwik Inteti](https://github.com/sathwik4444) ([@sathwik4444](https://github.com/sathwik4444))*

## ⚡ Quick install

Copy and paste this single command into your terminal:

~~~bash
curl -fsSLO https://raw.githubusercontent.com/sathwik4444/MESHGUARD/main/block.sh && chmod +x block.sh && sudo ./block.sh
~~~

> **The installer is named `block.sh`.** This repository does not contain a `sathwik-mesh-installer.sh` file.

The installer runs with administrator privileges and changes system DNS configuration. Review the script and back up any custom resolver or NetworkManager configuration before running it.

[![Author](https://img.shields.io/badge/Author-Sathwik%20Inteti-blue?style=flat&logo=github)](https://github.com/sathwik4444)
[![GitHub](https://img.shields.io/badge/GitHub-sathwik4444-181717?style=flat&logo=github)](https://github.com/sathwik4444/MESHGUARD)
[![ShellCheck](https://github.com/sathwik4444/MESHGUARD/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/sathwik4444/MESHGUARD/actions/workflows/shellcheck.yml)
[![Linux](https://img.shields.io/badge/platform-Linux-1793D1?logo=linux&logoColor=white)](https://kernel.org/)
[![Tailscale](https://img.shields.io/badge/network-Tailscale-242424?logo=tailscale&logoColor=white)](https://tailscale.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Changelog](https://img.shields.io/badge/changelog-Keep%20a%20Changelog-E05735?logo=keepachangelog&logoColor=white)](CHANGELOG.md)

---

## Contents

- [Overview](#-overview)
- [How it works](#-how-it-works)
- [Requirements](#-requirements)
- [Installation](#-installation)
- [Command reference](#-command-reference)
- [Tailscale sharing and access](#-tailscale-sharing-and-access)
- [Installed files](#-installed-files)
- [Monitoring and troubleshooting](#-monitoring-and-troubleshooting)
- [Security considerations](#-security-considerations)
- [Current implementation caveats](#-current-implementation-caveats)
- [Uninstallation](#-uninstallation)
- [Development and CI](#-development-and-ci)
- [Changelog](CHANGELOG.md)
- [Author and Maintainer](#-author-and-maintainer)
- [Keywords and Topics](#-keywords-and-search-topics)
- [License](#-license)

## 🛡️ Overview

**MESHGUARD** (formerly *Sathwik Server Mesh*) is an open-source Linux DNS routing, health monitoring, and adaptive failover automation system engineered by **Sathwik Inteti** ([@sathwik4444](https://github.com/sathwik4444)). It establishes seamless, zero-maintenance DNS integration between local Linux machines (Arch Linux, Ubuntu/Debian, Fedora) and self-hosted AdGuard Home or Pi-hole instances running on mobile nodes or remote servers across a private [Tailscale](https://tailscale.com) WireGuard mesh.

The current installer, `block.sh`, installs and configures:

- **DNS health monitoring** — periodically probes the configured AdGuard endpoint.
- **Automatic failover** — in `auto` mode, switches to the fallback resolver route when the endpoint is unavailable and attempts to return when it recovers.
- **Manual routing modes** — `on`, `off`, and `auto` modes.
- **Tailscale integration** — installs or uses Tailscale and configures the client with `--accept-dns=false`.
- **systemd integration** — installs a background daemon and enables it at boot.
- **CLI control** — provides the `server` command for status, mode changes, login, and uninstall.
- **Resolver snapshot** — records the original resolver type/target and DNS-manager active state for restoration.

MESHGUARD manages DNS routing on the Linux client. **AdGuard performs the DNS filtering**; MESHGUARD is not itself a DNS filtering engine.

## 🧭 How it works

~~~mermaid
flowchart TD
    apps["Applications"] --> resolver["Linux system resolver"]
    resolver --> resolv["/etc/resolv.conf"]
    resolv -->|AdGuard route| tailscale["Tailscale network"]
    tailscale --> adguard["AdGuard DNS endpoint"]
    daemon["sathwik-dnsd daemon"] -->|DNS health probes| adguard
    daemon -->|updates resolver route| resolv
    daemon -->|when endpoint is unreachable| fallback["Fallback DNS route"]
    fallback --> resolver
~~~

The daemon monitors the configured endpoint and updates the resolver route according to the selected mode. The AdGuard server must be reachable over Tailscale and must accept DNS requests from the client.

## 📋 Requirements

- A Linux distribution using **systemd**.
- Bash and `curl`.
- A user account with `sudo` privileges.
- Internet connectivity during installation.
- A reachable Tailscale-connected AdGuard DNS server.
- Python 3 is recommended for the daemon's persistent DNS response-validation worker. The installer also includes a Bash fallback path.
- NetworkManager is optional; its drop-in is written only when the relevant configuration directory exists.

The installer includes package-manager handling for common Arch-based, Debian-based, Fedora/RHEL-based, and openSUSE systems. Other distributions may use Tailscale's generic installation script. Verify compatibility with your distribution before deploying.

## 🚀 Installation

### 1. Download and install

Run the following command:

~~~bash
curl -fsSLO https://raw.githubusercontent.com/sathwik4444/MESHGUARD/main/block.sh && chmod +x block.sh && sudo ./block.sh
~~~

### 2. Complete Tailscale authentication

During first-time setup, Tailscale may print a login URL. Open it in a browser and authenticate the device using an account that has access to the AdGuard server.

The installer configures Tailscale with:

~~~bash
tailscale up --accept-dns=false
~~~

This prevents the client from accepting DNS configuration from the tailnet, allowing MESHGUARD to manage the local resolver route.

### 3. Verify the installation

After installation and authentication, check the client:

~~~bash
server status
~~~

Confirm that Tailscale is connected and that the configured AdGuard endpoint is visible and reachable.

## 🎛️ Command reference

The installer creates the `server` command.

| Command | Description |
|---|---|
| `server status` | Display installed version, update notice, daemon state, Tailscale status, DNS probe, fault hint, and resolver. |
| `server doctor` | Run multi-layer fault diagnosis (`Server Offline` vs `Server DNS Glitch` vs `Half-Loss` vs `Client VPN`). |
| `sudo server on` | Force DNS routing to the configured AdGuard endpoint(s). |
| `sudo server off` | Force the fallback / normal DNS route. |
| `sudo server auto` | Enable automatic failover and recovery. |
| `sudo server ip <ip> [ip2]` | Configure primary (and optional backup) Tailscale AdGuard server IP(s). |
| `server check-update` | Check pinned GitHub repo (`sathwik4444/MESHGUARD`) for newer version. |
| `sudo server update` | Download, verify SHA-256 checksum, and safely upgrade in-place (preserves custom IP & Tailscale login). |
| `server verify` | Verify local binaries against `/var/lib/sathwik-mesh/installed.sha256` and root ownership. |
| `server logs [--raw]` | Show lifetime fault summary, `/var/lib/sathwik-mesh/events.log`, and recent daemon logs (`--raw` for full journal). |
| `sudo server login [--switch]` | Authenticate Tailscale (use `--switch` to switch Tailscale accounts). |
| `sudo server uninstall` | Remove the MESHGUARD daemon and CLI and attempt to restore the saved resolver configuration. |

The status command is designed to work without `sudo`. State-changing commands require administrator privileges.

<details>
<summary><strong>Which mode should I use?</strong></summary>

- **Auto** — the normal recommended mode. It monitors the AdGuard endpoint and changes to the fallback route when the health check fails.
- **On** — forces the AdGuard route. The endpoint must be online and reachable; forcing this mode while it is offline can interrupt DNS resolution.
- **Off** — bypasses the AdGuard endpoint and uses the fallback resolver route.

The installer selects `auto` during its final setup step.

</details>

## 🌐 Tailscale sharing and access

The AdGuard machine must be reachable from the client over Tailscale. To give someone outside the server owner's tailnet access, share the **server device** with that person's Tailscale account.

### Share the server device

1. Open the Tailscale admin console and go to **Machines**.
2. Find the machine running AdGuard DNS.
3. Use the machine's **Share** option to invite the recipient by email or share link.
4. The recipient accepts the invitation and signs in to Tailscale.
5. On the client, verify that the shared machine is visible:

   ~~~bash
   tailscale status
   tailscale ping 100.102.245.39
   ~~~

6. Confirm the AdGuard service listens on the Tailscale interface (or an appropriate interface) and that the host firewall allows DNS traffic on port 53.

A shared machine is visible only to the invited recipient, not automatically to every user in the recipient's tailnet. Tailscale sharing also observes the sharing tailnet's access-control policy.

### Example access rule: DNS only

Tailscale recommends **Grants** for new policy configurations; ACLs remain supported. For a tailnet that still uses the ACL section, the following is an example rule to allow shared users to reach DNS on the MESHGUARD server:

~~~json
{
  "acls": [
    {
      "action": "accept",
      "src": ["autogroup:shared"],
      "dst": ["100.102.245.39:53"]
    }
  ]
}
~~~

Merge this entry into the existing policy. Do **not** replace the entire policy file with this fragment.

The rule is intentionally limited to port 53 on the server address. Keep the host firewall and AdGuard listener restricted to the intended clients and interfaces. Do not add broad access rules or expose SSH and administrative services just to make DNS work.

> **Address note:** The current installer uses `100.102.245.39` as its default AdGuard endpoint. Update the example if the server's Tailscale address changes.

For the latest details, see the [Tailscale device-sharing guide](https://tailscale.com/docs/features/sharing), [policy syntax reference](https://tailscale.com/docs/reference/syntax/policy-file), and [access-control overview](https://tailscale.com/docs/features/access-control).

## 🗂️ Installed files

The current installer creates or uses these paths:

| Path | Purpose |
|---|---|
| `/usr/local/lib/sathwik-mesh/common.sh` | Shared configuration, validation, and atomic resolver helper library. |
| `/usr/local/lib/sathwik-mesh/dns_probe.py` | Persistent & single-shot RFC 1035 DNS wire-format validator and MagicDNS detector. |
| `/usr/local/lib/sathwik-mesh/notify_action.sh` | Clickable desktop notification action handler (launches status, doctor, or `sudo server update`). |
| `/usr/local/lib/sathwik-mesh/sathwik-dnsd` | Background DNS monitoring and adaptive failover daemon. |
| `/usr/local/bin/server` | User-facing CLI controller. |
| `/etc/systemd/system/sathwik-dnsd.service` | systemd service definition (`ProtectSystem=true`, `ReadWritePaths`, `MemoryMax=64M`). |
| `/etc/NetworkManager/conf.d/99-sathwik-dns.conf` | NetworkManager drop-in written when the relevant directory exists. |
| `/var/lib/sathwik-mesh/` | Persistent mode, server IP list, and resolver-backup state. |
| `/var/lib/sathwik-mesh/resolver-backup/` | Initial resolver and DNS-manager snapshot. |
| `/run/sathwik-mesh/` | Runtime state, active server, probe status, and daemon control FIFO. |

The default AdGuard endpoint in the current installer is `100.102.245.39`.

## 🔎 Monitoring and troubleshooting

### Check the daemon

~~~bash
systemctl status sathwik-dnsd.service
journalctl -u sathwik-dnsd.service -f
~~~

### Check Tailscale connectivity

~~~bash
tailscale status
tailscale ip -4
tailscale ping 100.102.245.39
~~~

### Check the active resolver

~~~bash
server status
cat /etc/resolv.conf
~~~

### Common symptoms

| Symptom | What to check |
|---|---|
| Server is not visible in `server status` | Check the signed-in Tailscale account, accepted device invitation, and server availability. |
| DNS probe reports offline | Check Tailscale connectivity, AdGuard service health, port 53, and host firewall rules. |
| `server on` interrupts name resolution | The forced mode requires the AdGuard endpoint to be reachable. Switch to `sudo server auto` or `sudo server off`. |
| Route does not change | Inspect the daemon journal and verify that the service can update `/etc/resolv.conf` on your system. |
| Tailscale DNS settings conflict with MESHGUARD | Verify that the client is configured with `--accept-dns=false`. |

## 🔐 Security considerations

- DNS traffic is intended to travel over Tailscale, not through a publicly exposed DNS service.
- Share only the AdGuard server device with the intended users.
- Restrict access to the DNS service. Do not expose SSH or administrative interfaces as part of DNS sharing.
- `server on` is a forced route, not a health-aware mode. Use `server auto` when automatic recovery is desired.
- Review `block.sh` before executing it with `sudo`. It installs software, writes system configuration, and enables services.
- Back up custom DNS and NetworkManager configuration before installation.

## ⚠️ Current implementation caveats

The following items are important to validate before using the current installer on a machine with a customized DNS setup:

1. **systemd write access:** the generated service sets `ProtectSystem=true` paired with explicit `ReadWritePaths=/etc /var/lib/sathwik-mesh /run/sathwik-mesh` and `RuntimeDirectory=sathwik-mesh` so `/etc/resolv.conf` updates succeed across reboots. See the [systemd.exec documentation](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html#ProtectSystem=).
2. **NetworkManager drop-in:** the installer writes `99-sathwik-dns.conf`, and the current uninstall routine removes that path. Back up any pre-existing file with that exact name before installing.
3. **Forced-mode authentication handling:** the CLI currently tolerates a failed Tailscale authentication helper when entering `on` or `auto`. Verify Tailscale connectivity before relying on the forced route.
4. **Bash DNS fallback:** the Python worker performs the more complete DNS response checks. The Bash fallback is less comprehensive and should not be treated as equivalent packet validation.

These caveats are included to make deployment expectations clear. They are not claims that every Linux resolver configuration has been integration-tested.

## 🧹 Uninstallation

Run:

~~~bash
sudo server uninstall
~~~

The uninstall routine stops and disables the MESHGUARD service, removes the installed daemon and CLI, removes the MESHGUARD NetworkManager drop-in, and attempts to restore the original resolver configuration recorded during installation.

Tailscale itself is **not** uninstalled. Review the restored DNS configuration after uninstalling.

## 🧪 Development and CI

The repository keeps the installer in one file:

~~~text
MESHGUARD/
├── .github/
│   └── workflows/
│       └── shellcheck.yml
├── CHANGELOG.md
├── CITATION.cff
├── LICENSE
├── README.md
├── VERSION
├── block.sh
└── block.sh.sha256
~~~

GitHub Actions runs ShellCheck against `block.sh` on pushes and pull requests targeting `main`. The workflow can also be started manually from the **Actions** tab.

Run the same check locally:

~~~bash
shellcheck --shell=bash --severity=error block.sh
~~~

This workflow provides static analysis. It does not replace end-to-end testing of DNS routing, Tailscale connectivity, systemd sandbox permissions, or resolver restoration.

## 👨‍💻 Author and Maintainer

**Sathwik Inteti**
- **GitHub:** [@sathwik4444](https://github.com/sathwik4444)
- **Repository:** [https://github.com/sathwik4444/MESHGUARD](https://github.com/sathwik4444/MESHGUARD)
- **Email:** [sathwikinteti@gmail.com](mailto:sathwikinteti@gmail.com)
- **Project:** Creator of MESHGUARD and Sathwik Server Mesh automation tools.

## 🏷️ Keywords and Search Topics

For search engine indexing (Google, GitHub, Bing) and semantic discovery:

`Sathwik` · `Sathwik Inteti` · `sathwik4444` · `Sathwik Server Mesh` · `sathwik meshguard` · `Sathwik Tailscale DNS` · `Tailscale AdGuard DNS Failover` · `Linux DNS Routing Automation` · `Arch Linux Tailscale DNS` · `RFC 1035 Wire Format DNS Prober` · `Zero-Fork Python DNS Coprocess` · `AdGuard Home Failover Watchdog` · `NetworkManager DNS Dispatcher` · `systemd-resolved Bypass` · `Tailscale Mesh AdBlocker`

## 📄 License

This project is licensed under the [MIT License](LICENSE) - see the [LICENSE](LICENSE) file for details.  
Copyright (c) 2026 **Sathwik Inteti** ([@sathwik4444](https://github.com/sathwik4444)).
