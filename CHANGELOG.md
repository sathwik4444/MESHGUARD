# Changelog

All notable changes to **MeshGuard** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [2.12.0] - 2026-12-31

### ✨ Added: Polite "Enable Auto?" Prompt & Boot-Readiness Guard
- **Polite Auto-Mode Suggestion While in `FORCED OFF` (`suggest_auto`)**:
  - When you manually set `server off` and your AdGuard server stays steadily online (`3` consecutive healthy probes, ~18s), `sathwik-dnsd` sends **one** non-spammy clickable notification: **`AdGuard Server is Online`** (`<ip> · <ms> ms · Switch to Auto?`) with **`[ Enable Auto ]`** and **`[ Stay Off ]`**.
  - Clicking **`Enable Auto`** opens your terminal cleanly and runs **`sudo server auto`**.
  - Clicking **`Stay Off`** snoozes the suggestion for **6 hours** (`meshguard_auto_snoozed_at`).
- **D-Bus Notification Readiness Guard on Boot (`has_notification_owner`)**:
  - Both `check_tailscale_after_boot()` and `suggest_auto_mode_if_allowed()` verify `org.freedesktop.Notifications` is owned on the user's session D-Bus before marking the notification sent — so fast SDDM→Hyprland logins never drop the `Tailscale is Off` boot alert.

---

## [2.11.0] - 2026-12-31

### 🐛 Critical Fix: QuickShell Dynamic Island Silent Replace-ID (`-r`) Bug
- **Fixed Popups Never Re-Appearing in the Dynamic Island**:
  - *Root Cause (proven via `qs -c ii log` & `notifications.json`):* In QuickShell `ii`, sending `notify-send -r <old_id>` mutates an already-settled notification card **silently** in the Notification Center with a **stale timestamp** and **never fires the Dynamic Island popup timer** (`Test Replace 70` → zero popup; `Test Fresh` → immediate popup & timer!).
  - *Fix:* On QuickShell `ii`, `notify_action.sh` cleanly dismisses the previous slot card via Freedesktop **`CloseNotification(old_id)`** (zero duplicates!) and emits a **fresh** clickable notification (no `-r`) so **every single** `Mode ON/OFF/AUTO`, `Shield Active`, `Server Offline`, `Tailscale is Off`, `Integrity OK`, `Healthy`, and `Update Ready` pops up immediately in the Dynamic Island with a `Just now` timestamp and hover-to-expand action buttons.
  - Kept standard `-r <old_id>` in-place replacement on GNOME/KDE/Dunst/Mako/SwayNC.
  - Skipped intermediate `pct < 100` CLI frames on QuickShell `ii` so commands emit one crisp, fresh clickable card instead of competing frames.

---

## [2.10.1] - 2026-12-31

### 🐛 Critical Fixes: Terminal Self-Kill Loop & Double-Notification Race
- **Fixed Clicked Terminal (`kgx`) Closing After ~1 Second**:
  - *Root Cause:* Clicking `[ Status ]` / `[ Doctor ]` / `[ Verify ]` / `[ Install ]` called `exec kgx ...`, which inherited the helper's PID inside `meshguard_notif_<slot>.pid`. When `server status` ran inside that new terminal, it spawned a new `notify_action.sh` which read the old PID and sent **`SIGTERM` directly to the user's open `kgx` terminal window!**
  - *Triple-Layer Fix:*
    1. Removes `$PID_FILE` **before** `exec`ing the terminal emulator.
    2. Checks `/proc/<pid>/cmdline` so `notify_action.sh` only ever kills an actual `notify_action.sh` / `notify-send` process (never a terminal!).
    3. Passes `MESHGUARD_NO_NOTIFY=1` to commands running inside the clicked terminal (no duplicate popups, leaves interactive shell normal afterward).
- **Fixed Double Notification Race on `server on | off | auto | ip`**:
  - Suppressed the redundant second notification from `show_status` after `set_mode` so each command emits exactly **one** clean, hover-expandable clickable card (no mid-morph cancellation inside QuickShell's Dynamic Island).

---

## [2.10.0] - 2026-12-31

### ✨ Unified: Every Notification Is Now a Hover-Expandable Clickable Card
- **Replaced Passive `osd.pill` with Unified Clickable Notification Cards**:
  - *Root Cause:* QuickShell's `osd.pill` truncates text (`Server Online · 14 m...`) and is **not clickable** (hovering opens QuickShell's dashboard instead of action pills).
  - *Fix:* Removed `mesh_qs_osd_pill` completely. All CLI final results (`Shield Active`, `Mode ON/OFF/AUTO`, `Healthy`, `Integrity OK`, `Up to Date`, errors) now dispatch through `notify_action.sh` using the **exact same sleek hover-expandable Material 3 card** as `Update Ready` — with directly clickable **`[ Status ] [ Doctor ]`**, **`[ Doctor ] [ Status ]`**, **`[ Verify ] [ Status ]`**, **`[ Connect ] [ Status ] [ Later ]`**, and **`[ Install ] [ Notes ] [ Later ]`** buttons!
  - Intermediate checks (`Verify 1/6..6/6`, `Probing...`) update silently in-place via `-r <id>` on the shared `meshguard_notif_<slot>.id` file so zero duplicate cards appear.

---

## [2.9.1] - 2026-12-31

### 🎨 Fixed: Duplicate Action Buttons in QuickShell Notification Cards
- **Removed Duplicate `default` + Named Action Pills in `notify_action.sh`**:
  - *Root Cause:* QuickShell displays the Freedesktop `default` action as a visible button pill alongside named actions, producing duplicates like `[ Status ] [ Status ] [ Doctor ]`.
  - *Fix:* Deduplicated every notification card so each action appears once:
    - Shield Active: `[ Status ] [ Doctor ]`
    - Offline / Unstable / Anomaly: `[ Doctor ] [ Status ]`
    - Tailscale is Off: `[ Connect ] [ Status ] [ Later ]`
    - Update Ready: `[ Install ] [ Notes ] [ Later ]` (`Install` launches `sudo server update` directly)
    - Integrity Failed: `[ Verify ] [ Status ]`

---

## [2.9.0] - 2026-12-30

### ✨ Refined: Real Live Telemetry (Zero Fake `%`), Clean Banner & Direct Terminal Actions
- **Removed Fake Percentage Animations (`mesh_step_pill`)**:
  - Replaced hardcoded `15% → 55% → 95%` placeholders with **100% real live telemetry**:
    - `server verify` streams each real file check (`Verify 1/6 · common.sh` … `Verify 6/6 · server` → `Integrity OK · 6/6 · root:root`).
    - `server doctor` reports real probe state & real RTT (`Probing 100.102.245.39` → `Healthy · 9-14ms` or exact fault verdict).
    - `server status` reports real RTT & IP (`Shield Active · 11 ms · 100.102.245.39`).
    - `server on | off | auto` & `server update` show real state transitions & `[1/4]…[4/4]` stages.
- **Minimal Terminal Banner & Direct Click-to-Command Routing**:
  - Streamlined the terminal launch banner (`MESHGUARD · Sathwik Server Mesh`) and echoed the exact command being executed (`$ server doctor`, `$ server verify`, `$ sudo tailscale up --accept-dns=false`, `$ server status`).
  - Wired every clickable notification card to launch its exact matching command automatically (`offline / unstable / anomaly` → `server doctor`, `Tailscale is Off` → `sudo tailscale up --accept-dns=false`, `Integrity Failed` → `server verify`, `Update Ready` → `sudo server update`).

---

## [2.8.0] - 2026-12-30

### ✨ Fixed: Mainstream Center Dynamic Island (`osd.pill`) — Zero Side-Pill Bugs
- **Replaced Detached `JobViewServer` Side Pill with Native QuickShell `osd.pill` IPC**:
  - *Root Cause:* QuickShell `ii` routes `org.kde.JobViewServer` jobs to a detached side bubble (`ProgressPill.qml`) which ignores `appIcon` (hardcoded `content_copy`), overlaps neighboring pills, and can get stuck at `50%` if a command aborts early.
  - *Fix:* `mesh_qs_osd_pill()` calls QuickShell's official **`qs -c ii ipc call osd pill <icon> "<label>" "<on|off|>"`** API with auto-discovered `WAYLAND_DISPLAY` (sudo-safe!). Renders cleanly inside the **center mainstream Dynamic Island** with native Material Symbols, `on` (green) / `off` (error) states, rolling `%` digits, zero overlap, and automatic dismissal.
- **Full Cross-Distro Fallback**:
  - GNOME, KDE, XFCE, Dunst, Mako, and SwayNC continue using clean Freedesktop `notify-send -r <id>` + `-symbolic` icons; headless/SSH Linux systems silently no-op.

---

## [2.7.0] - 2026-12-30

### 🚀 Added: Native `org.kde.JobViewServer` Animated Progress in Dynamic Island & KDE
- **Real Animated Wavy Progress Bar + Rotating Badge (`mesh_jobview_update`)**:
  - Uses **`org.kde.JobViewServer.UpdateProgress` / `TerminateProgress`** directly over D-Bus when active (supported natively by **Hyprland/QuickShell `ii` Dynamic Island** AND **KDE Plasma**!).
  - Displays the genuine Material 3 **wavy progress bar**, **rotating `SineCookie` badge**, **rolling percentage digits (`0% → 100%`)**, and **green completion checkmark** — zero static dots or text flicker!
  - Uses race-free per-slot token tracking so rapid back-to-back commands never terminate a newer progress bar early.
- **Zero-Regression Cross-Distro Fallback**:
  - Automatically falls back to Freedesktop `notify-send -r <id>` with clean progress meter on GNOME, XFCE, Dunst, Mako, and SwayNC, and silently no-ops on headless/SSH Linux systems.

---

## [2.6.1] - 2026-12-30

### 🎨 Fixed: Native Material Icons, Even Progress Meter & Zero Glyph Glitches
- **Fixed Green "Person" Fallback Icon in QuickShell (`ii`) Dynamic Island**:
  - *Root Cause:* QuickShell's `NotificationAppIcon.qml` falls back to `"person"` whenever a missing icon name contains hyphens (`view-refresh-symbolic`, `security-high-symbolic`).
  - *Fix:* Added `mesh_resolve_icon` (auto-detects QuickShell `ii` vs other Linux desktops). Sends pure zero-collision Material Symbols (`verified_user`, `check_circle`, `sync`, `speed`, `warning`, `cloud_off`, `wifi_off`, `system_update`) on QuickShell `ii` and standard Freedesktop `-symbolic` icons on GNOME/KDE/Dunst/Mako/SwayNC.
- **Fixed Ragged Progress Bar & Uneven Braille Spinner in `Google Sans Flex`**:
  - Replaced misaligned box-drawing chars (`━`/`─`) with an even 6-dot progress meter (`● ● ● ◦ ◦ ◦`) and removed uneven Braille spinners (`⠦`) for razor-sharp native Dynamic Island polish.

---

## [2.6.0] - 2026-12-30

### ✨ Added: Tailscale Boot Guard (18s) & Pixel-Perfect Dynamic Island Fit
- **Tailscale Off / Sign-In Auto-Detect After Boot (`check_tailscale_after_boot`)**:
  - `18s` after boot/daemon start, `sathwik-dnsd` inspects `tailscale status --json` (`BackendState`) and `tailscaled`.
  - If Tailscale is `Stopped`, `NeedsLogin`, or `DaemonDown`, it politely displays a **clickable desktop notification** (**`Tailscale is Off`** → **`Click to connect Sathwik Server`**) with **`Connect`**, **`Status`**, and **`Later`** buttons (reminds once per session / 6h snooze, and auto-resets when Tailscale reconnects).
  - Clicking the notification opens your terminal cleanly and runs **`sudo tailscale up --accept-dns=false`** (or `--qr` if sign-in is needed, and starts `tailscaled` if stopped) so you just enter your sudo password!
  - Suppresses duplicate generic `VPN / Wi-Fi Offline` alerts whenever Tailscale is off so you get one clean, actionable card.
- **Pixel-Perfect Dynamic Island Layout & Rolling Digit Animations (`mesh_animate_progress`)**:
  - Tuned every daemon & CLI notification to fit QuickShell `ii`'s exact **`380 × 60px`** contracted pill (`Title ≤ 26 chars`, single-line `Body ≤ 34 chars`, zero awkward wrapping or ellipsis!).
  - Upgraded progress bar to a sleek 8-segment monochrome bar (`━━━━━━──`) with **rolling percentage digits** animating silently in-place inside the Dynamic Island pill (`10% → 20% → ... → 100% → ✓`).

---

## [2.5.0] - 2026-12-30

### ✨ Added: Live Animated Dynamic Island Progress Notifications (Cross-Distro)
- **Shared Live Notification Engine (`mesh_live_notify` + `mesh_progress_bar` in `common.sh`)**:
  - Real-time, in-place morphing cards (`-r <id>`) with monochrome progress bars (`━━━━━───── 50%`), spinners (`⠋ ⠹ ⠼`), and completion ticks (`✓`) across:
    - `server verify` (SHA-256 scan → root ownership audit → `✓ Integrity Verified`)
    - `server status` (mesh probe → live latency/route status)
    - `server doctor` (diagnostics → root-cause verdict)
    - `server on | off | auto` (mode switch confirmation)
    - `server check-update` & `server update` (4-stage TLS 1.2 + SHA-256 progress)
  - Uses standard Freedesktop hints (`int:value`, `boolean:transient`, `boolean:suppress-sound`) so intermediate frames animate silently in Hyprland/QuickShell Dynamic Island, Dunst, Mako, SwayNC, GNOME, and KDE — with automatic graceful fallback to basic `notify-send` and silent no-op on headless/SSH Linux systems (`MESHGUARD_NO_NOTIFY=1` opt-out).
- **Fixed Literal `\n` in Daemon Notifications**:
  - Replaced double-quoted `\n` escapes with real ANSI-C newlines (`$'\n'`) across all `sathwik-dnsd` alert and update notifications.

---

## [2.4.4] - 2026-12-30

### 🐛 Fixed: Symmetric Failover/Recovery Notification State Machine & UI Typo
- **Single-Source-of-Truth Transition Gate (`should_notify_route`)**:
  - *Root Cause:* When `sathwik-dnsd` started and sent `AdGuard Shield Active` (`LAST_NOTIF_KIND="recover"`), a real `SERVER_OFFLINE` failover occurring within `180s` (e.g. `23:12:40` → `23:13:36`, 56s later) was silently suppressed by `NOTIF_COOLDOWN=180`.
  - *Fix:* Any real state transition (`recover → failover`, `failover → recover`, or initial transition) now notifies **immediately** and replaces the previous notification card in-place, while repeated same-kind alerts remain throttled by `180s`.
- **Fixed Missing `$` in `server status` Fault Diagnosis Line**:
  - Corrected trailing literal `{NC}` to `${NC}` so diagnostic output renders cleanly without raw escape artifacts.

---

## [2.4.3] - 2026-12-30

### 🎨 Refined: Clean Monochrome Notification Design (Dynamic Island Ready)
- **Replaced Loud Image Badge with Theme-Native Symbolic Icons**:
  - Removed the chunky gradient `meshguard-update.svg` badge from notification popups and switched all alerts to crisp monochrome Freedesktop symbolic icons (`security-high-symbolic`, `network-error-symbolic`, `dialog-warning-symbolic`, `software-update-available-symbolic`).
  - Simplified `meshguard-update.svg` itself to a minimal transparent-background line-art shield vector.
- **Executive-Grade Notification Copy**:
  - Removed redundant `"Sathwik Server Mesh • "` prefixes from alert titles (since the app name already displays in the card header) and tightened body text to two concise, scannable lines with clear action buttons (`Open Status`, `Status`, `Doctor`, `Review & Install`, `Later`).

---

## [2.4.2] - 2026-12-30

### 🔔 Fixed: Hyprland / QuickShell Dynamic Island Popups & Stale Recovery Card
- **Dynamic Island / Importance-Filter Visibility (`-c network.error` / `-c security`)**:
  - *Root Cause:* `notify_action.sh` previously sent bare `-c "network"`, which notification daemons with importance classifiers (such as QuickShell `ii`'s Dynamic Island) automatically mute into the **`silent`** section (no popup, no sound).
  - *Fix:* Switched to standards-compliant Freedesktop categories: `network.error` for offline/unstable/glitch/anomaly alerts and `security` for Shield Active & update alerts.
- **Immediate Recovery Card Replacement (`LAST_NOTIF_KIND`)**:
  - When AdGuard recovers inside the `180s` failover cooldown, `sathwik-dnsd` now replaces the previous **`Server Offline` / `Unstable Server Link`** card in-place with **`Shield Active`** immediately instead of leaving a stale warning on screen.

---

## [2.4.1] - 2026-12-30

### 🐛 Critical Fixes: Tailscale DNS Fight, High-Latency False Offline & Notification Cleanup
- **Auto-Heal Tailscale DNS Fight (`TAILSCALE_DNS_FIGHT`)**:
  - *Root Cause:* When Tailscale has `--accept-dns=true` (`CorpDNS: true`) and **Override DNS servers** is enabled in the Tailscale Admin console, `tailscaled` overwrites `/etc/resolv.conf` every ~9 seconds. `sathwik-dnsd` previously treated every overwrite as a fake `SWITCH | ENDPOINT_FAILOVER`, flooding `/var/lib/sathwik-mesh/events.log`.
  - *Fix:* `sathwik-dnsd` now detects `# resolv.conf(5) file generated by tailscale`, automatically runs `tailscale set --accept-dns=false` (with a 5-minute cooldown), logs `CONFLICT | TAILSCALE_DNS_FIGHT`, and only logs `SWITCH | ENDPOINT_FAILOVER` when the active AdGuard endpoint IP actually changes.
- **High-Latency `CLIENT_OFFLINE` False Positive Fix**:
  - Raised `check_client_uplink()` WAN DNS probe timeout from `1.2s` to `2.5s` so slow/high-latency links (`1.2s–2.4s` RTT with `0%` loss) are accurately reported as `CLIENT_WEAK_INTERNET` instead of `CLIENT_OFFLINE`.
- **Notification Watcher Cleanup & Explicit Update Snooze**:
  - Added idle `read -t` timeouts to `notify_action.sh` (`30m` for route/anomaly alerts, `4h` for update alerts) so stale transient `meshguard-notif-*` units no longer linger indefinitely in `systemd --user`.
  - Pressing **Remind Later** on update notifications now writes an explicit snooze timestamp (`meshguard_update_snoozed_at`) respected by the 6-hour reminder loop.

---

## [2.4.0] - 2026-12-11

### 🖱️ Added: Clickable Desktop Notifications & Smarter Update Reminders
- **Clickable Notification Actions (`notify_action.sh`)**:
  - Clicking **Update Available** notifications (or pressing **Update Now**) launches your terminal automatically and runs `sudo server update`.
  - Clicking route/status notifications (or pressing **Open Status Terminal** / **Run Doctor**) opens `fastfetch` followed by a clean **Sathwik** welcome banner and live `server status` (or `server doctor`) output.
  - Dispatched asynchronously inside the user's `systemd --user` session (`systemd-run --user` with `KillMode=process`), completely isolated from `sathwik-dnsd`'s cgroup limits and sandbox.
- **Faster Check Cadence & Polite 6-Hour Update Reminders**:
  - Reduced upstream `VERSION` polling interval from `6h` to **`1h` (`3600s`)**.
  - Keeps **1 alert per login session**, and adds a polite **6-hour (`21600s`) reminder** while an outdated version remains running continuously without rebooting.

---

## [2.3.0] - 2026-12-11

### 🐛 Critical Fix: Coprocess Pipe Desync & Slow DERP Timeouts
- **Sequence-Framed Coprocess Protocol (`REQ_SEQ`)**:
  - *Root Cause:* Over remote Tailscale DERP relays (`~900ms–1000ms` latency spikes), `diagnose_targets` sequential checks could exceed Bash's 10s read timeout, dropping back to generic error text and leaving stale output unread in `DNS_WORKER`'s stdout pipe (causing pipe desynchronization).
  - *Fix:* Framed all `PROBE` and `DIAG` exchanges with incrementing sequence IDs (`PROBE <seq>`, `DIAG <seq>`), added automatic worker respawn on timeout, parallelized diagnostic checks (`ThreadPoolExecutor`) so `DIAG` finishes in ~2–5s, and bumped UDP micro-probe timeout to `1.2s` to handle legitimate DERP relay latency.

### 🧠 Added: Weak Client Internet Detection & Structured Event/Anomaly Logs
- **`CLIENT_WEAK_INTERNET` Fault Classifier**:
  - Client uplink probe now sends 3 fast parallel WAN checks to `1.1.1.1:53` (measuring packet loss and average latency), separating **dead laptop Wi-Fi (`CLIENT_OFFLINE`)**, **weak/congested laptop internet (`CLIENT_WEAK_INTERNET`, >=33% WAN loss or >=350ms avg)**, and **server-side issues (`SERVER_*`)** with tailored notifications.
- **Bounded Event & Anomaly Logging (`/var/lib/sathwik-mesh/events.log`)**:
  - Logs structured `FAILOVER`, `RECOVER`, `SWITCH`, and `ANOMALY` entries cleanly (auto-trims at 600 lines to keep disk usage tiny).
  - Built-in sliding 15-minute anomaly detector (`FLAP_STORM` when `>= 4` failovers occur in 15m) pinpoints whether instability is caused by weak client Wi-Fi vs server/DERP drops.
  - Upgraded `server logs` to show lifetime fault breakdown counts, structured event history, and recent systemd journal entries (`server logs --raw` for full journal).

---

## [2.2.1] - 2026-11-27

### 🎨 UI & Notifications
- **Clean Monochrome Notification Style**: Removed oversized `-i` theme photo icons from `notify-send` so GNOME/Linux notifications display the minimal app badge cleanly without large colored icons.

---

## [2.2.0] - 2026-11-27

### 🧠 Intelligent Fault Diagnosis & Half-Loss Stress Resilience
- **Multi-Layer Root-Cause Fault Classifier (`server doctor` + daemon `DIAG`)**:
  - Instead of treating every failure as "Server Offline", MESHGUARD now runs a fast multi-layer probe (`CLIENT_OFFLINE`, `SERVER_HALF_LOSS`, `SERVER_DNS_GLITCH`, `SERVER_OFFLINE`) on failover and via `server doctor`.
  - Distinguishes **true offline servers** (Tailscale/mesh & ports unreachable) from **half-alive server glitches** (peer pingable / TCP/UI port open / invalid RFC 1035 `RCODE_2` / TXID errors while UDP DNS drops) and notifies users clearly when to contact the developer vs check local Wi-Fi.
- **"Half-Half" Packet Loss & Jitter Hardening**:
  - Expanded per-cycle verification to 5 independent UDP attempts (`probe_adguard 2.0 3` + 2 confirmatory bursts) while keeping recovery gated on 3 consecutive clean cycles (`CONSECUTIVE_HEALTHY >= 3`) to prevent flapping on 50% packet-loss Wi-Fi links.
  - Raised `live_dns_verify` retries to 3 so `server status` matches daemon health cleanly on jittery mobile nodes.
- **25s Boot Grace Period & Replace-ID Clean Notifications**:
  - Eliminated false "Server Offline" desktop alerts fired right during OS boot while Wi-Fi/Tailscale are still associating (`BOOT_GRACE_SEC=25`).
  - Added Freedesktop icons + `notify-send -p -r` replace-ID tracking per slot (`route`, `update`) so GNOME updates the notification card cleanly in-place instead of stacking duplicates.

---

## [2.1.0] - 2026-11-26

### 🔐 Security & Verified Updates
- **Pinned TLS 1.2 + SHA-256 Verified Upgrades (`server update` & `server check-update`)**:
  - Added upstream `VERSION` and `block.sh.sha256` release manifests enforced in GitHub Actions CI.
  - `sudo server update` checks the pinned `https://raw.githubusercontent.com/sathwik4444/MESHGUARD/main/` origin strictly over HTTPS TLS 1.2 with redirects disabled (`--max-redirs 0`), verifies the exact SHA-256 checksum of `block.sh`, runs `bash -n` syntax validation, and atomically replaces installed files via `exec` without clobbering bash offsets.
- **Non-Destructive In-Place Re-Install & IP/Account Preservation**:
  - Re-running the one-line installer or `sudo server update` now preserves existing custom `/var/lib/sathwik-mesh/server_ip`, operating mode, resolver snapshots, and Tailscale login unless a new IP argument is explicitly passed.
- **Once-Per-Login Update Notification Engine**:
  - Background daemon checks remote `VERSION` every 6 hours (after boot settles) and tracks active GUI D-Bus sessions (`uid >= 1000`, `stat /run/user/<uid>/bus`), sending **exactly one** desktop popup per login session when a new version exists. `server status` also surfaces update availability cleanly.
- **Local Tamper Integrity Check (`server verify`) & Tailscale Account Switching**:
  - Installer writes root-owned `/var/lib/sathwik-mesh/installed.sha256`; `server verify` checks SHA-256 digests and `root:root` ownership across all installed binaries.
  - Added `sudo server login --switch` (`tailscale up --force-reauth`) to switch Tailscale accounts anytime while retaining `--accept-dns=false`.

---

## [2.0.0] - 2026-11-26

### 🏗️ Architecture & Structure
- **Modular Shared Library Architecture (`/usr/local/lib/sathwik-mesh/`)**:
  - Eliminated duplicate resolver and DNS probe code between `sathwik-dnsd` and `/usr/local/bin/server`.
  - Extracted unified configuration & atomic resolver library into `/usr/local/lib/sathwik-mesh/common.sh`.
  - Extracted persistent & CLI RFC 1035 wire-format validator into `/usr/local/lib/sathwik-mesh/dns_probe.py` (supports `--daemon`, `--once`, and `--magicdns`).

### ⚡ Added & Improved
- **Multi-Server AdGuard Failover**:
  - Added support for comma-separated or dual AdGuard Tailscale endpoints via `sudo ./block.sh <primary_ip> [secondary_ip]` and `sudo server ip <primary_ip> [secondary_ip]`.
  - Daemon seamlessly fails over between configured AdGuard servers before dropping to unfiltered router/public DNS.
- **Arch Linux Broken Custom Repo Recovery**:
  - `install_tailscale_arch` falls back to `pacman -Sy` when local sync DBs are stale, and isolates official `[core]` / `[extra]` mirrors in a temporary config if a third-party repo in `/etc/pacman.conf` fails to sync (preventing broken custom repos from blocking installation).
- **Dynamic MagicDNS & AdGuard Resolver Stability**:
  - Dynamically discovers Tailscale `MagicDNSSuffix` via `tailscale status --json` (removing any hardcoded personal domains) and tunes AdGuard resolver options (`options timeout:2 attempts:2`) without leaking public resolvers (`1.1.1.1`) into AdGuard mode.
- **Wake-on-Packet UDP Retry & Adaptive Polling**:
  - `dns_probe.py` retries UDP probes once after a 150ms pause to absorb Android/mobile Wi-Fi DTIM radio wakeup drops, fixing false `OFFLINE` reports in `server status`.
  - `sathwik-dnsd` backs off steady-state probing from `3s` to `6s` once stable, cutting query log spam and server battery wakeups in half.
- **New CLI Command (`server logs`)**:
  - Added `server logs` to inspect recent daemon logs cleanly, plus live systemd daemon health inside `server status`.

### 🐛 Fixed
- **Systemd 16M Cgroup Memory Wall**: Raised `MemoryMax=16M` to `MemoryMax=64M` and `CPUQuota=5%` (preventing cgroup memory starvation & swapping when Python + notification helpers run).
- **Zero-PAM Notifications & UID Filtering**: Replaced `sudo` with `setpriv` (when available) and filtered `notify_desktop_users` strictly to human desktop UIDs (`1000..64999`) with active D-Bus sockets, eliminating `sddm` greeter notifications and PAM log spam. Raised notification cooldown to `180s`.
- **CLI Argument Forwarding**: Fixed `require_root_for_action` (`exec sudo -- "$0" "$@"`) so unprivileged `server ip <ip>` passes arguments cleanly through `sudo`.
- **Fallback Stub Detection**: `write_fallback_resolv` now checks `/run/systemd/resolve/resolv.conf` if `/run/NetworkManager/resolv.conf` only contains loopback stub entries (`127.x`).
- **Built-in Epoch Timestamp**: Replaced `$(date +%s)` forks with Bash builtin `printf -v now '%(%s)T' -1`.

---

## [1.2.1] - 2026-11-03

### 🐛 Fixed
- **Reboot Runtime Directory Persistence (`/run` tmpfs)**:
  - *Root Cause:* In Linux, `/run` is mounted as a volatile `tmpfs` RAM disk cleared on every system restart. When the system rebooted, `/run/sathwik-mesh` vanished, causing `server on`, `server off`, and status probes to fail with `/run/sathwik-mesh/active_route: No such file or directory`.
  - *Fix:* Integrated `RuntimeDirectory=sathwik-mesh` and `RuntimeDirectoryMode=0755` into the systemd service definition. systemd (PID 1) now guarantees the runtime directory is provisioned before service execution. Additionally added defensive directory creation (`mkdir -p "$RUN_DIR"`) across all CLI and daemon file write entry points.
- **Fatal Bash Floating-Point Arithmetic Crash**:
  - *Root Cause:* Bash's `$(( ... ))` arithmetic expansion engine exclusively accepts integer operands. When stage timeouts passed decimal values (such as `2.5`s or `1.5`s), Bash aborted with `arithmetic syntax error: invalid arithmetic operator (error token is ".5")`, placing the daemon into an unrecoverable restart loop.
  - *Fix:* Added string-prefix decimal truncation (`${timeout_sec%.*}`) to sanitize timeout parameters before evaluation, preventing arithmetic errors while preserving sub-second socket timeouts.
- **Route Flapping & Desktop Notification Storms**:
  - *Root Cause:* Battery-operated server nodes (e.g. mobile/Android devices in Termux) intermittently enter 802.11 power-saving DTIM sleep, introducing transient 30-50% UDP packet loss and 100-330ms latency spikes. The previous failover threshold triggered on a single failed cycle, causing rapid bouncing between AdGuard Shield and Fallback routes.
  - *Fix:* 
    - Debounced failover: Requires **2 consecutive failed verification cycles** (~10–12 seconds of sustained outage) before demoting to fallback DNS.
    - Debounced recovery: Requires **3 consecutive healthy cycles** (~12–15 seconds of sustained stability) before restoring AdGuard DNS.
    - Added a **45-second notification cooldown** (`LAST_NOTIF_TIME`) to suppress repetitive desktop popup alerts.

---

## [1.2.0] - 2026-11-02

### ⚡ Added
- **Instant Synchronous CLI Route Switching**:
  - `server on`, `server off`, and `server auto` now execute atomic resolver file writes directly when invoked with `sudo`, rather than asynchronously awaiting the background daemon's FIFO wake cycle. Eliminates route-switch race conditions.
- **Dynamic & Multi-Device Target IP Support**:
  - Added persistent configuration storage in `/var/lib/sathwik-mesh/server_ip`.
  - Added `server ip <new_ip>` CLI subcommand to update target server endpoints dynamically without modifying script sources.
  - Enabled installer command-line arguments: `sudo ./block.sh <target_tailscale_ip>`.
- **Search Domain Preservation**:
  - Fallback resolver generation now extracts and preserves `search` and `domain` entries from NetworkManager and systemd-resolved to maintain local LAN hostname resolution.

---

## [1.1.0] - 2026-11-02

### 🔒 Security & Hardening
- **Systemd Sandbox /etc Mount Restrictions**:
  - *Root Cause:* `ProtectSystem=full` mounts `/etc` as read-only (`EROFS`). This prevented the background daemon from updating `/etc/resolv.conf`.
  - *Fix:* Replaced with `ProtectSystem=true` and explicit write grants via `ReadWritePaths=/etc /var/lib/sathwik-mesh /run/sathwik-mesh`.
- **POSIX-Compliant Atomic Inode Replacement**:
  - *Root Cause:* Creating temporary files in `/run` (`tmpfs`) and moving them to `/etc` (root filesystem) violates `EXDEV` boundaries, forcing `mv` to fall back to non-atomic copy-and-unlink.
  - *Fix:* Relocated temporary staging files to `/etc/.resolv.tmp.XXXXXXXXXX`, ensuring `mv` triggers an atomic single-inode swap via the Linux `rename(2)` syscall.
- **Legacy Service & Firewall Cleanup**:
  - Automated detection and removal of obsolete units (`dns-adblock-watchdog.service`, `dns-failover-guard.service`), residual binaries, and flushed orphaned `DNS_BLOCK` iptables chains.
- **Bash Fallback `printf` Escape Syntax**:
  - Corrected raw byte query construction from `"\\x%02x"` to `"\\\\x%02x"`, silencing hex escape syntax warnings on newer Bash releases.

---

## [1.0.0] - 2026-11-02

### 🚀 Initial Core Release
- **Zero-Fork DNS Probing**: Persistent Python 3 RFC 1035 wire-format validator coprocess worker.
- **Two-Stage Adaptive Verification**: Initial generous timeout followed by 3 rapid burst probes on packet loss.
- **Global `server` CLI**:
  - `server status`: Unprivileged inspection of mesh presence, socket latency, and active resolver.
  - `server on`: Strict server routing.
  - `server off`: Router DHCP and public DNS bypass.
  - `server auto`: Real-time adaptive failover.
  - `server login`: Interactive Tailscale browser authentication.
  - `server uninstall`: Full restoration of initial resolver symlinks/files and configuration cleanup.
- **Cross-Distribution Installer**: Dynamic package manager integration for Arch, Debian/Ubuntu, Fedora/RHEL, and openSUSE.

