#!/usr/bin/env bash
# ==============================================================================
# MESHGUARD: SATHWIK SERVER MESH - HARDENED DNS DAEMON & CLI INSTALLER (v2.12.0)
# Author: Sathwik (@sathwik4444)
# Repository: https://github.com/sathwik4444/MESHGUARD
# License: MIT
# ==============================================================================
# Default AdGuard Server : 100.102.245.39 (Preserves custom IP on upgrades)
# Optional Multi-Server  : sudo ./block.sh <primary_ip> [secondary_ip]
# Terminal Commands      : server [on | off | auto | status | doctor | ip | update | check-update | verify | logs | login | uninstall]
# Security & Architecture:
#   - Root-Cause Fault Classifier (distinguishes Server Offline vs Server DNS Glitch
#     vs Half-Loss Jitter vs Client VPN Offline) + 25s boot grace window
#   - Pinned HTTPS TLS 1.2 + SHA-256 verified updates (sathwik4444/MESHGUARD only)
#   - Once-per-login update alerts & replace-ID clean GNOME notifications
#   - Shared library architecture (common.sh + dns_probe.py) with zero duplication
#   - Complete RFC 1035 DNS wire-format validation + Wake-on-Packet UDP retries
#   - Dynamic MagicDNS suffix discovery (zero hardcoded tailnet domains or DNS leaks)
#   - Atomic file swaps + /etc/.resolv.tmp rename(2) + MemoryMax=64M + setpriv notify
# ==============================================================================

set -euo pipefail

EXPLICIT_IP_SUPPLIED=0
if [ -n "${1:-}" ] || [ -n "${SATHWIK_ADGUARD_IP:-}" ]; then
    EXPLICIT_IP_SUPPLIED=1
fi
PRIMARY_ARG="${1:-${SATHWIK_ADGUARD_IP:-100.102.245.39}}"
SECONDARY_ARG="${2:-}"
if [ -n "$SECONDARY_ARG" ]; then
    ADGUARD_IPS_RAW="${PRIMARY_ARG},${SECONDARY_ARG}"
else
    ADGUARD_IPS_RAW="${PRIMARY_ARG}"
fi

INSTALL_DIR="/usr/local/lib/sathwik-mesh"
COMMON_LIB="$INSTALL_DIR/common.sh"
PROBE_PY="$INSTALL_DIR/dns_probe.py"
NOTIFY_ACTION_BIN="$INSTALL_DIR/notify_action.sh"
UPDATE_ICON_SVG="$INSTALL_DIR/meshguard-update.svg"
DAEMON_BIN="$INSTALL_DIR/sathwik-dnsd"
CLI_BIN="/usr/local/bin/server"
SERVICE_FILE="/etc/systemd/system/sathwik-dnsd.service"
NM_CONF_FILE="/etc/NetworkManager/conf.d/99-sathwik-dns.conf"
STATE_DIR="/var/lib/sathwik-mesh"
BACKUP_DIR="$STATE_DIR/resolver-backup"
RUN_DIR="/run/sathwik-mesh"
SERVER_IP_FILE="$STATE_DIR/server_ip"
INSTALLED_MANIFEST="$STATE_DIR/installed.sha256"

LEGACY_SUDOERS="/etc/sudoers.d/sathwik-server-cli"
LEGACY_SERVICES=("dns-failover-guard.service" "dns-adblock-watchdog.service")
LEGACY_BINS=("/usr/local/bin/dns-failover-guard.sh" "/usr/local/bin/dns-adblock-watchdog.sh")

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'
BOLD='\033[1m'

validate_ipv4() {
    local ip="$1"
    local -a octets=()
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -ra octets <<< "$ip"
    [ "${#octets[@]}" -eq 4 ] || return 1
    local o
    for o in "${octets[@]}"; do
        [ "$((10#$o))" -le 255 ] || return 1
    done
    return 0
}

normalize_ip_list() {
    local raw="$1"
    local clean=""
    local token
    local -a tokens=()
    raw="${raw// /,}"
    IFS=',' read -ra tokens <<< "$raw"
    for token in "${tokens[@]}"; do
        [ -z "$token" ] && continue
        if ! validate_ipv4 "$token"; then
            echo -e "${RED}❌ Invalid IPv4 address supplied: '$token'${NC}" >&2
            exit 1
        fi
        clean="${clean:+${clean},}${token}"
    done
    if [ -z "$clean" ]; then
        echo -e "${RED}❌ At least one valid AdGuard server IP is required.${NC}" >&2
        exit 1
    fi
    printf "%s" "$clean"
}

ADGUARD_IPS=$(normalize_ip_list "$ADGUARD_IPS_RAW")

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo -e "${CYAN}🔒 Elevating privileges via sudo for installation...${NC}"
    exec sudo -- "$0" "$@"
fi

# Clean up legacy insecure sudoers or older service units if present
rm -f "$LEGACY_SUDOERS"
for s in "${LEGACY_SERVICES[@]}"; do
    systemctl stop "$s" 2>/dev/null || true
    systemctl disable "$s" 2>/dev/null || true
    rm -f "/etc/systemd/system/$s"
done
for b in "${LEGACY_BINS[@]}"; do
    rm -f "$b"
done
if command -v iptables >/dev/null 2>&1; then
    iptables -D OUTPUT -j DNS_BLOCK 2>/dev/null || true
    iptables -F DNS_BLOCK 2>/dev/null || true
    iptables -X DNS_BLOCK 2>/dev/null || true
fi

install -d -m 0755 -o root -g root "$INSTALL_DIR" "$STATE_DIR" "$BACKUP_DIR" "$RUN_DIR"
if [ "$EXPLICIT_IP_SUPPLIED" -eq 1 ] || [ ! -s "$SERVER_IP_FILE" ]; then
    printf "%s\n" "$ADGUARD_IPS" > "$SERVER_IP_FILE"
    chmod 0644 "$SERVER_IP_FILE"
else
    EXISTING_IPS=$(head -n 1 "$SERVER_IP_FILE" 2>/dev/null || true)
    if [ -n "$EXISTING_IPS" ]; then
        echo -e "${GREEN}✓ Preserving existing configured AdGuard IP(s): $EXISTING_IPS${NC}"
    else
        printf "%s\n" "$ADGUARD_IPS" > "$SERVER_IP_FILE"
        chmod 0644 "$SERVER_IP_FILE"
    fi
fi

# ------------------------------------------------------------------------------
# 1. SNAPSHOT ORIGINAL RESOLVER & DNS MANAGER STATE (NON-DESTRUCTIVE)
# ------------------------------------------------------------------------------
snapshot_original_resolver() {
    if [ -f "$BACKUP_DIR/snapshot_complete" ]; then
        echo -e "${GREEN}✓ Original DNS resolver backup already preserved in $BACKUP_DIR${NC}"
        return 0
    fi

    echo -e "${CYAN}💾 Backing up original /etc/resolv.conf and DNS manager state...${NC}"

    if systemctl is-active --quiet systemd-resolved.service 2>/dev/null; then
        printf "active\n" > "$BACKUP_DIR/systemd_resolved_state"
    else
        printf "inactive\n" > "$BACKUP_DIR/systemd_resolved_state"
    fi

    if systemctl is-active --quiet NetworkManager.service 2>/dev/null; then
        printf "active\n" > "$BACKUP_DIR/networkmanager_state"
    else
        printf "inactive\n" > "$BACKUP_DIR/networkmanager_state"
    fi

    if [ -L /etc/resolv.conf ]; then
        local link_target
        link_target=$(readlink /etc/resolv.conf)
        printf "symlink\n" > "$BACKUP_DIR/resolv_type"
        printf "%s\n" "$link_target" > "$BACKUP_DIR/symlink_target"
        if [ -e /etc/resolv.conf ]; then
            cp -Lf /etc/resolv.conf "$BACKUP_DIR/resolv.conf.deref" 2>/dev/null || true
        fi
        echo -e "${GREEN}✓ Saved original symlink target: /etc/resolv.conf -> $link_target${NC}"
    elif [ -f /etc/resolv.conf ]; then
        printf "file\n" > "$BACKUP_DIR/resolv_type"
        cp -pf /etc/resolv.conf "$BACKUP_DIR/resolv.conf.orig"
        echo -e "${GREEN}✓ Saved original regular file: /etc/resolv.conf${NC}"
    else
        printf "none\n" > "$BACKUP_DIR/resolv_type"
    fi

    chmod 0644 "$BACKUP_DIR"/* 2>/dev/null || true
    printf "1\n" > "$BACKUP_DIR/snapshot_complete"
}

# ------------------------------------------------------------------------------
# 2. INSTALL TAILSCALE SAFELY ACROSS DISTROS (WITH ARCH CUSTOM-REPO RECOVERY)
# ------------------------------------------------------------------------------
install_tailscale_arch() {
    if pacman -S --needed --noconfirm tailscale; then
        return 0
    fi

    echo -e "${YELLOW}⚠️ Local pacman DB outdated or failed; trying database sync (-Sy)...${NC}"
    if pacman -Sy --needed --noconfirm tailscale; then
        return 0
    fi

    echo -e "${YELLOW}⚠️ pacman failed (likely a broken custom third-party repo in /etc/pacman.conf).${NC}"
    echo -e "${CYAN}🛡️ Retrying installation using an isolated official Arch repo config...${NC}"

    if [ -f /etc/pacman.d/mirrorlist ]; then
        local tmp_pac
        umask 077
        tmp_pac=$(mktemp /tmp/sathwik-pacman.XXXXXXXXXX)
        cat << 'EOF_PAC' > "$tmp_pac"
[options]
HoldPkg     = pacman glibc
Architecture = auto
CheckSpace
SigLevel    = Required DatabaseOptional
LocalFileSigLevel = Optional

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist
EOF_PAC
        if pacman --config "$tmp_pac" -Sy --needed --noconfirm tailscale; then
            rm -f "$tmp_pac"
            echo -e "${YELLOW}ℹ️ Tailscale installed via isolated official repos. Inspect /etc/pacman.conf for stale custom repos.${NC}"
            return 0
        fi
        rm -f "$tmp_pac"
    fi

    echo -e "${RED}❌ Could not install Tailscale via pacman.${NC}"
    echo -e "${YELLOW}   Check broken custom repos in /etc/pacman.conf or install Tailscale manually, then re-run.${NC}"
    return 1
}

install_tailscale_if_needed() {
    if command -v tailscale >/dev/null 2>&1 && command -v tailscaled >/dev/null 2>&1; then
        echo -e "${GREEN}✓ Tailscale is installed ($(tailscale version | head -n 1))${NC}"
        return 0
    fi

    echo -e "${CYAN}📦 Installing Tailscale...${NC}"
    local distro_id="unknown"
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        distro_id="${ID:-unknown}"
    fi

    case "$distro_id" in
        arch|manjaro|endeavouros|cachyos|garuda)
            install_tailscale_arch
            ;;
        ubuntu|debian|linuxmint|pop)
            curl -fsSL https://tailscale.com/install.sh | sh
            ;;
        fedora|rhel|centos|almalinux|rocky)
            dnf install -y tailscale || curl -fsSL https://tailscale.com/install.sh | sh
            ;;
        opensuse*|suse)
            zypper install -y tailscale || curl -fsSL https://tailscale.com/install.sh | sh
            ;;
        *)
            curl -fsSL https://tailscale.com/install.sh | sh
            ;;
    esac
    echo -e "${GREEN}✓ Tailscale installed successfully.${NC}"
}

# ------------------------------------------------------------------------------
# 3. WRITE UNIFIED PYTHON RFC 1035 PROBER (/usr/local/lib/sathwik-mesh/dns_probe.py)
# ------------------------------------------------------------------------------
cat << 'EOF_PROBE_PY' > "${PROBE_PY}.tmp.$$"
#!/usr/bin/env python3
"""
MESHGUARD RFC 1035 DNS Wire-Format Validator, Fault Classifier & Tailscale Helper.
Supports:
  --daemon                     Persistent coprocess worker on stdin/stdout
  --once <ips_csv> [t] [r]     Single-shot check for CLI / synchronous switches
  --diagnose <ips_csv>         Multi-layer fault diagnosis (client vs server vs DNS glitch)
  --magicdns                   Safely emit local tailnet MagicDNS suffix
"""

import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

DNS_PORT = int(os.environ.get("MESHGUARD_DNS_PORT", "53"))
UI_PORT = int(os.environ.get("MESHGUARD_UI_PORT", "8084"))
INTERNET_HOST = os.environ.get("MESHGUARD_INTERNET_HOST", "1.1.1.1")
INTERNET_PORT = int(os.environ.get("MESHGUARD_INTERNET_PORT", "53"))


def build_query(txid: int, domain: str = "example.com") -> bytes:
    header = struct.pack("!HHHHHH", txid, 0x0100, 1, 0, 0, 0)
    qname = b"".join(bytes([len(p)]) + p.encode("ascii") for p in domain.split(".")) + b"\x00"
    return header + qname + struct.pack("!HH", 1, 1)


def skip_name(buf: bytes, offset: int) -> int:
    length = len(buf)
    jumps = 0
    while offset < length:
        label_len = buf[offset]
        if label_len == 0:
            return offset + 1
        if (label_len & 0xC0) == 0xC0:
            return offset + 2 if offset + 2 <= length else -1
        offset += 1 + label_len
        jumps += 1
        if jumps > 64:
            return -1
    return -1


def validate_response(data: bytes, expected_txid: int):
    if len(data) < 12:
        return False, 0, "SHORT_HEADER"
    txid, flags, qdcount, ancount, _, _ = struct.unpack("!HHHHHH", data[:12])
    if txid != expected_txid:
        return False, 0, "TXID_MISMATCH"
    qr = (flags >> 15) & 1
    opcode = (flags >> 11) & 0x0F
    rcode = flags & 0x0F
    if qr != 1 or opcode != 0:
        return False, ancount, "INVALID_FLAGS"
    if rcode != 0:
        return False, ancount, f"RCODE_{rcode}"
    if qdcount < 1 or ancount < 1:
        return False, ancount, "NO_ANSWERS"

    offset = 12
    for _ in range(qdcount):
        offset = skip_name(data, offset)
        if offset < 0 or offset + 4 > len(data):
            return False, ancount, "BAD_QUESTION"
        offset += 4

    valid_ipv4 = False
    for _ in range(ancount):
        offset = skip_name(data, offset)
        if offset < 0 or offset + 10 > len(data):
            return False, ancount, "BAD_ANSWER_HDR"
        rtype, rclass, _, rdlen = struct.unpack("!HHIH", data[offset:offset + 10])
        offset += 10
        if offset + rdlen > len(data):
            return False, ancount, "TRUNCATED_RDATA"
        if rtype == 1 and rclass == 1 and rdlen == 4:
            if data[offset:offset + 4] != b"\x00\x00\x00\x00":
                valid_ipv4 = True
        offset += rdlen

    if not valid_ipv4:
        return False, ancount, "NO_VALID_A_RECORD"
    return True, ancount, "NOERROR"


def udp_probe_once(target_ip: str, timeout_s: float = 2.0, port: int = DNS_PORT):
    txid = int.from_bytes(os.urandom(2), "big")
    pkt = build_query(txid, "example.com")
    t0 = time.monotonic()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout_s)
    try:
        sock.sendto(pkt, (target_ip, port))
        data, _ = sock.recvfrom(512)
        ms = int((time.monotonic() - t0) * 1000)
        ok, ancount, reason = validate_response(data, txid)
        return ok, ms, ancount, reason
    except Exception as e:
        return False, int((time.monotonic() - t0) * 1000), 0, type(e).__name__
    finally:
        sock.close()


def tcp_dns_probe(target_ip: str, timeout_s: float = 1.5, port: int = DNS_PORT) -> bool:
    txid = int.from_bytes(os.urandom(2), "big")
    pkt = build_query(txid, "example.com")
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout_s)
    try:
        sock.connect((target_ip, port))
        sock.sendall(struct.pack("!H", len(pkt)) + pkt)
        len_hdr = sock.recv(2)
        if len(len_hdr) < 2:
            return False
        resp_len = struct.unpack("!H", len_hdr)[0]
        data = b""
        while len(data) < resp_len:
            chunk = sock.recv(resp_len - len(data))
            if not chunk:
                break
            data += chunk
        ok, _, _ = validate_response(data, txid)
        return ok
    except Exception:
        return False
    finally:
        sock.close()


def tcp_port_open(target_ip: str, port: int, timeout_s: float = 1.0) -> bool:
    if port <= 0:
        return False
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout_s)
    try:
        sock.connect((target_ip, port))
        return True
    except Exception:
        return False
    finally:
        sock.close()


def probe_single_ip(target_ip: str, timeout_s: float = 2.0, retries: int = 2):
    last_reason = "TimeoutError"
    attempts = max(1, retries)
    for attempt in range(attempts):
        cur_timeout = timeout_s if attempt == 0 else max(1.2, timeout_s * 0.8)
        ok, ms, ancount, reason = udp_probe_once(target_ip, cur_timeout, DNS_PORT)
        if ok:
            return True, ms, ancount, reason
        last_reason = reason
        if attempt + 1 < attempts:
            time.sleep(0.15)
    return False, 0, 0, last_reason


def probe_targets(ips_csv: str, timeout_s: float = 2.0, retries: int = 2):
    ips = [ip.strip() for ip in ips_csv.split(",") if ip.strip()]
    if not ips:
        return False, "0.0.0.0", 0, 0, "NO_TARGET_IP"

    last_ip = ips[0]
    last_reason = "TimeoutError"
    for ip in ips:
        last_ip = ip
        ok, ms, ancount, reason = probe_single_ip(ip, timeout_s, retries)
        if ok:
            return True, ip, ms, ancount, reason
        last_reason = reason
    return False, last_ip, 0, 0, last_reason


def check_client_uplink() -> tuple[str, str]:
    # Skip Tailscale CLI requirement cleanly in non-Tailscale loopback test harnesses
    ts_bin = shutil.which("tailscale")
    if ts_bin and os.environ.get("MESHGUARD_SKIP_TS_CLI", "0") != "1":
        try:
            out = subprocess.check_output(
                [ts_bin, "ip", "-4"], stderr=subprocess.DEVNULL, timeout=1.5
            ).decode("utf-8", errors="replace").strip()
            if not out:
                return "CLIENT_OFFLINE", "Tailscale VPN is logged out or disconnected on this laptop."
        except Exception:
            return "CLIENT_OFFLINE", "Tailscale daemon (tailscaled) is not responding on this laptop."

    if INTERNET_PORT > 0:
        # Measure 3 fast parallel WAN DNS probes (2.5s timeout) so high-latency links
        # (~1.2s-2.4s RTT) classify as CLIENT_WEAK_INTERNET instead of false CLIENT_OFFLINE.
        with ThreadPoolExecutor(max_workers=3) as ex:
            futs = [ex.submit(udp_probe_once, INTERNET_HOST, 2.5, INTERNET_PORT) for _ in range(3)]
            results = [f.result() for f in futs]

        ok_times = [ms for ok, ms, _, _ in results if ok]
        if not ok_times:
            # Try secondary public DNS only when checking real internet
            if INTERNET_HOST == "1.1.1.1":
                ok_fb, fb_ms, _, _ = udp_probe_once("8.8.8.8", 2.5, 53)
                if ok_fb:
                    return (
                        "CLIENT_WEAK_INTERNET",
                        f"Your laptop internet is unstable (1.1.1.1 timed out; 8.8.8.8 responded in {fb_ms}ms).",
                    )
            return "CLIENT_OFFLINE", "Laptop has no internet uplink (Wi-Fi/router offline)."

        ok_cnt = len(ok_times)
        avg_ms = int(sum(ok_times) / ok_cnt)
        if ok_cnt < 3:
            loss_pct = int(((3 - ok_cnt) / 3) * 100)
            return (
                "CLIENT_WEAK_INTERNET",
                f"Your laptop internet is weak/unstable ({ok_cnt}/3 WAN replies, {loss_pct}% packet loss to {INTERNET_HOST}).",
            )
        if avg_ms >= 350:
            return (
                "CLIENT_WEAK_INTERNET",
                f"Your laptop internet has severe latency ({avg_ms}ms avg to {INTERNET_HOST}), slowing Tailscale.",
            )
    return "OK", "ok"


def check_tailscale_peer_ping(target_ip: str) -> bool:
    ts_bin = shutil.which("tailscale")
    if not ts_bin or os.environ.get("MESHGUARD_SKIP_TS_CLI", "0") == "1":
        return False
    try:
        res = subprocess.run(
            [ts_bin, "ping", "--c", "1", "--timeout", "1.8s", target_ip],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2.3,
        )
        return res.returncode == 0
    except Exception:
        return False


def diagnose_targets(ips_csv: str):
    ips = [ip.strip() for ip in ips_csv.split(",") if ip.strip()]
    if not ips:
        return "CLIENT_OFFLINE", "No target AdGuard IP configured."

    uplink_status, uplink_msg = check_client_uplink()
    if uplink_status != "OK":
        return uplink_status, uplink_msg

    target_ip = ips[0]
    ok_times = []
    reasons = []
    proto_glitch_reasons = {
        "TXID_MISMATCH", "INVALID_FLAGS", "NO_ANSWERS", "NO_VALID_A_RECORD",
        "SHORT_HEADER", "BAD_QUESTION", "BAD_ANSWER_HDR", "TRUNCATED_RDATA",
    }

    # 1.2s timeout accommodates legitimate ~900-1000ms DERP relay RTTs
    for i in range(4):
        ok, ms, _, reason = udp_probe_once(target_ip, 1.2, DNS_PORT)
        if ok:
            ok_times.append(ms)
        else:
            reasons.append(reason)
        if i < 3:
            time.sleep(0.05)

    ok_cnt = len(ok_times)
    last_reason = reasons[-1] if reasons else "NOERROR"

    if ok_cnt == 4:
        max_ms = max(ok_times)
        if max_ms > 1500:
            return "SERVER_HALF_LOSS", f"Server {target_ip} replied 4/4 but extreme jitter spiked to {max_ms}ms."
        return "HEALTHY", f"Server {target_ip} passed 4/4 probes ({min(ok_times)}-{max_ms}ms)."

    if 1 <= ok_cnt <= 3:
        loss_pct = int(((4 - ok_cnt) / 4) * 100)
        return (
            "SERVER_HALF_LOSS",
            f"Half-alive link on {target_ip}: {ok_cnt}/4 UDP DNS replies ({loss_pct}% packet loss, max {max(ok_times)}ms).",
        )

    # 0/4 UDP replies — separate genuine offline vs half-alive server/DNS bug!
    if last_reason.startswith("RCODE_") or last_reason in proto_glitch_reasons:
        return (
            "SERVER_DNS_GLITCH",
            f"Server {target_ip} replied with invalid DNS ({last_reason}) — server-side AdGuard/upstream fault.",
        )

    # Run TCP:53, UI:8084, and Tailscale ping IN PARALLEL (~2.3s worst case, well inside daemon timeout)
    with ThreadPoolExecutor(max_workers=3) as ex:
        fut_tcp = ex.submit(tcp_dns_probe, target_ip, 1.5, DNS_PORT)
        fut_ui = ex.submit(tcp_port_open, target_ip, UI_PORT, 1.2)
        fut_ts = ex.submit(check_tailscale_peer_ping, target_ip)
        tcp_ok = fut_tcp.result()
        ui_ok = fut_ui.result()
        ts_ok = fut_ts.result()

    proofs = []
    if tcp_ok:
        proofs.append(f"TCP:{DNS_PORT} OK")
    if ui_ok:
        proofs.append(f"UI:{UI_PORT} OPEN")
    if ts_ok:
        proofs.append("Tailscale pong OK")

    if proofs:
        proof_str = ", ".join(proofs)
        return (
            "SERVER_DNS_GLITCH",
            f"Server {target_ip} is reachable ({proof_str}), but UDP:{DNS_PORT} DNS failed ({last_reason}).",
        )

    return (
        "SERVER_OFFLINE",
        f"Server {target_ip} unreachable across Tailscale mesh and port {DNS_PORT} ({last_reason}).",
    )


def get_magicdns_suffix():
    try:
        out = subprocess.check_output(
            ["tailscale", "status", "--json"],
            stderr=subprocess.DEVNULL,
            timeout=1.5,
        )
        data = json.loads(out.decode("utf-8", errors="replace"))
        suffix = data.get("MagicDNSSuffix") or data.get("CurrentTailnet", {}).get("MagicDNSSuffix") or ""
        suffix = suffix.strip().strip(".").lower()
        if suffix and re.fullmatch(r"[a-z0-9.-]+", suffix):
            print(suffix)
    except Exception:
        pass


def run_daemon():
    for line in sys.stdin:
        parts = line.strip().split()
        if not parts:
            continue
        cmd = parts[0]
        if cmd == "DIAG":
            # Framed: DIAG <seq> <ips_csv> | Legacy: DIAG <ips_csv>
            if len(parts) >= 3 and parts[1].isdigit():
                seq, ips_csv = parts[1], parts[2]
                prefix = f"DIAG {seq} "
            else:
                ips_csv = parts[1] if len(parts) > 1 else "100.102.245.39"
                prefix = "DIAG "
            fclass, fmsg = diagnose_targets(ips_csv)
            clean_msg = fmsg.replace("|", "/").replace("\n", " ")
            print(f"{prefix}{fclass}|{clean_msg}", flush=True)
            continue

        if cmd == "PROBE":
            # Framed: PROBE <seq> <ips_csv> <timeout_s> <retries>
            seq = parts[1] if len(parts) > 1 else "0"
            ips_csv = parts[2] if len(parts) > 2 else "100.102.245.39"
            timeout_s = float(parts[3]) if len(parts) > 3 else 2.0
            retries = int(parts[4]) if len(parts) > 4 else 2
            prefix = f"PROBE {seq} "
        else:
            ips_csv = parts[0]
            timeout_s = float(parts[1]) if len(parts) > 1 else 2.0
            retries = int(parts[2]) if len(parts) > 2 else 2
            prefix = ""

        ok, ip, ms, _, reason = probe_targets(ips_csv, timeout_s, retries)
        if ok:
            print(f"{prefix}OK {ip} {ms} {reason}", flush=True)
        else:
            print(f"{prefix}FAIL {ip} 0 {reason}", flush=True)


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "--once"
    if mode == "--daemon":
        run_daemon()
    elif mode == "--magicdns":
        get_magicdns_suffix()
    elif mode == "--diagnose":
        ips_arg = sys.argv[2] if len(sys.argv) > 2 else "100.102.245.39"
        fclass, fmsg = diagnose_targets(ips_arg)
        print(f"{fclass}|{fmsg}")
        sys.exit(0 if fclass == "HEALTHY" else 1)
    elif mode == "--once":
        ips_arg = sys.argv[2] if len(sys.argv) > 2 else "100.102.245.39"
        t_arg = float(sys.argv[3]) if len(sys.argv) > 3 else 2.0
        r_arg = int(sys.argv[4]) if len(sys.argv) > 4 else 3
        ok, ip, ms, an, reason = probe_targets(ips_arg, t_arg, r_arg)
        if ok:
            print(f"ONLINE ({ms} ms via {ip}, {reason}, {an} Answer RR)")
            sys.exit(0)
        else:
            print(f"OFFLINE ({reason} via {ip})")
            sys.exit(1)
    else:
        sys.exit(2)
EOF_PROBE_PY
chmod 0755 "${PROBE_PY}.tmp.$$"
chown root:root "${PROBE_PY}.tmp.$$" 2>/dev/null || true
mv -f "${PROBE_PY}.tmp.$$" "$PROBE_PY"

# ------------------------------------------------------------------------------
# 4. WRITE SHARED MESH LIBRARY (/usr/local/lib/sathwik-mesh/common.sh)
# ------------------------------------------------------------------------------
cat << 'EOF_COMMON' > "${COMMON_LIB}.tmp.$$"
#!/usr/bin/env bash
# Shared MESHGUARD configuration & atomic resolver library
# Sourced by both sathwik-dnsd and /usr/local/bin/server

# shellcheck disable=SC2034
MESHGUARD_VERSION="2.12.0"
# Pinned trusted GitHub repository origin (updates strictly verified over TLS + SHA-256)
# shellcheck disable=SC2034
UPDATE_REPO_BASE="https://raw.githubusercontent.com/sathwik4444/MESHGUARD/main"

STATE_DIR="/var/lib/sathwik-mesh"
SERVER_IP_FILE="$STATE_DIR/server_ip"
MODE_FILE="$STATE_DIR/mode"
BACKUP_DIR="$STATE_DIR/resolver-backup"
# shellcheck disable=SC2034
INSTALLED_MANIFEST="$STATE_DIR/installed.sha256"
# shellcheck disable=SC2034
EVENTS_LOG_FILE="$STATE_DIR/events.log"
INSTALL_DIR="/usr/local/lib/sathwik-mesh"
PROBE_PY="$INSTALL_DIR/dns_probe.py"
# shellcheck disable=SC2034
NOTIFY_ACTION_BIN="$INSTALL_DIR/notify_action.sh"
# shellcheck disable=SC2034
UPDATE_ICON_SVG="$INSTALL_DIR/meshguard-update.svg"
NM_CONF_FILE="/etc/NetworkManager/conf.d/99-sathwik-dns.conf"
SERVICE_NAME="sathwik-dnsd.service"

RUN_DIR="/run/sathwik-mesh"
ACTIVE_ROUTE_FILE="$RUN_DIR/active_route"
ACTIVE_SERVER_FILE="$RUN_DIR/active_server"
LAST_STATUS_FILE="$RUN_DIR/last_probe_status"
# shellcheck disable=SC2034
LAST_DIAG_FILE="$RUN_DIR/last_fault_diag"
FIFO_FILE="$RUN_DIR/control.fifo"
# shellcheck disable=SC2034
AVAILABLE_UPDATE_FILE="$RUN_DIR/available_update"
# shellcheck disable=SC2034
LAST_UPDATE_CHECK_FILE="$RUN_DIR/last_update_check"
RESOLV_FILE="/etc/resolv.conf"

NM_RESOLV="/run/NetworkManager/resolv.conf"
SYSTEMD_RESOLV="/run/systemd/resolve/resolv.conf"

# shellcheck disable=SC2034
ADGUARD_TAG="# SATHWIK-MESH:ADGUARD-STRICT"
# shellcheck disable=SC2034
FALLBACK_TAG="# SATHWIK-MESH:NATURAL-FALLBACK"
# shellcheck disable=SC2034
FORCED_ON_TAG="# SATHWIK-MESH:FORCED-ON"
# shellcheck disable=SC2034
FORCED_OFF_TAG="# SATHWIK-MESH:FORCED-OFF"

ensure_run_dir() {
    install -d -m 0755 -o root -g root "$RUN_DIR" 2>/dev/null || mkdir -p "$RUN_DIR" 2>/dev/null || true
}

log_mesh_event() {
    # Bounded persistent event log (auto-trims at 600 lines -> keeps latest 450)
    local kind="$1"
    local fault_class="$2"
    local target_ip="$3"
    local ms="${4:-0}"
    local detail="${5:-}"
    local ts=""
    printf -v ts '%(%Y-%m-%dT%H:%M:%S%z)T' -1
    detail="${detail//|//}"
    install -d -m 0755 -o root -g root "$STATE_DIR" 2>/dev/null || mkdir -p "$STATE_DIR" 2>/dev/null || true
    printf "%s | %s | %s | %s | %sms | %s\n" \
        "$ts" "$kind" "$fault_class" "$target_ip" "$ms" "$detail" >> "$EVENTS_LOG_FILE" 2>/dev/null || return 0
    chmod 0644 "$EVENTS_LOG_FILE" 2>/dev/null || true

    local lines_cnt=0
    if [ -f "$EVENTS_LOG_FILE" ]; then
        lines_cnt=$(wc -l < "$EVENTS_LOG_FILE" 2>/dev/null || echo 0)
        if [ "$lines_cnt" -gt 600 ]; then
            local tmp_log
            umask 022
            tmp_log=$(mktemp "${STATE_DIR}/.events.tmp.XXXXXXXXXX" 2>/dev/null || true)
            if [ -n "$tmp_log" ]; then
                tail -n 450 "$EVENTS_LOG_FILE" > "$tmp_log" 2>/dev/null && mv -f "$tmp_log" "$EVENTS_LOG_FILE"
                chmod 0644 "$EVENTS_LOG_FILE" 2>/dev/null || true
            fi
        fi
    fi
}

version_gt() {
    # Returns 0 if semver $1 > $2, else 1
    local v1="$1" v2="$2"
    local -a a=() b=()
    IFS='.' read -ra a <<< "$v1"
    IFS='.' read -ra b <<< "$v2"
    local i va vb
    for i in 0 1 2; do
        va="${a[$i]:-0}"
        vb="${b[$i]:-0}"
        if [ "$((10#$va))" -gt "$((10#$vb))" ]; then
            return 0
        elif [ "$((10#$va))" -lt "$((10#$vb))" ]; then
            return 1
        fi
    done
    return 1
}

fetch_remote_version() {
    command -v curl >/dev/null 2>&1 || return 1
    local ver
    ver=$(curl -fsSL --proto '=https' --tlsv1.2 --max-redirs 0 --connect-timeout 4 --max-time 10 \
        "${UPDATE_REPO_BASE}/VERSION" 2>/dev/null | tr -d '\r\n ' || true)
    [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf "%s" "$ver"
}

validate_ipv4() {
    local ip="$1"
    local -a octets=()
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -ra octets <<< "$ip"
    [ "${#octets[@]}" -eq 4 ] || return 1
    local o
    for o in "${octets[@]}"; do
        [ "$((10#$o))" -le 255 ] || return 1
    done
    return 0
}

load_mesh_config() {
    local raw=""
    if [ -f "$SERVER_IP_FILE" ]; then
        IFS= read -r raw < "$SERVER_IP_FILE" 2>/dev/null || true
    fi
    if [ -z "$raw" ]; then
        raw="${SATHWIK_ADGUARD_IP:-100.102.245.39}"
    fi
    raw="${raw// /,}"
    ADGUARD_IPS="$raw"
    PRIMARY_ADGUARD_IP="${ADGUARD_IPS%%,*}"
}

get_magicdns_suffix() {
    if [ -x "$PROBE_PY" ] && command -v python3 >/dev/null 2>&1 && command -v tailscale >/dev/null 2>&1; then
        python3 "$PROBE_PY" --magicdns 2>/dev/null || true
    fi
}

get_first_line() {
    local line=""
    if [ -f "$RESOLV_FILE" ]; then
        IFS= read -r line < "$RESOLV_FILE" 2>/dev/null || true
    fi
    printf "%s" "$line"
}

atomic_write_resolv() {
    local content="$1"
    local route_name="$2"
    local active_ip="${3:-}"
    local tmp_file

    if command -v chattr >/dev/null 2>&1 && [ -e "$RESOLV_FILE" ] && [ ! -L "$RESOLV_FILE" ]; then
        chattr -i "$RESOLV_FILE" 2>/dev/null || true
    fi
    if [ -L "$RESOLV_FILE" ]; then
        rm -f "$RESOLV_FILE"
    fi

    umask 077
    tmp_file=$(mktemp "/etc/.resolv.tmp.XXXXXXXXXX")
    printf "%s\n" "$content" > "$tmp_file"
    chmod 0644 "$tmp_file"
    mv -f "$tmp_file" "$RESOLV_FILE"

    ensure_run_dir
    printf "%s\n" "$route_name" > "$ACTIVE_ROUTE_FILE"
    chmod 0644 "$ACTIVE_ROUTE_FILE" 2>/dev/null || true
    if [ -n "$active_ip" ]; then
        printf "%s\n" "$active_ip" > "$ACTIVE_SERVER_FILE"
        chmod 0644 "$ACTIVE_SERVER_FILE" 2>/dev/null || true
    else
        rm -f "$ACTIVE_SERVER_FILE" 2>/dev/null || true
    fi
}

write_adguard_resolv() {
    local header_tag="$1"
    local mode_label="$2"
    local chosen_ip="${3:-$PRIMARY_ADGUARD_IP}"

    local ns_lines="nameserver ${chosen_ip}"$'\n'
    local ip
    local -a ips_arr=()
    IFS=',' read -ra ips_arr <<< "$ADGUARD_IPS"
    for ip in "${ips_arr[@]}"; do
        [ -z "$ip" ] && continue
        [ "$ip" = "$chosen_ip" ] && continue
        ns_lines="${ns_lines}nameserver ${ip}"$'\n'
    done

    local suffix search_line=""
    suffix=$(get_magicdns_suffix)
    if [ -n "$suffix" ]; then
        search_line="search ${suffix}"$'\n'
    fi

    # Never add public DNS (1.1.1.1 / 8.8.8.8) here — prevents AdGuard bypass leaks.
    # timeout:2 attempts:2 accommodates mobile/Tailscale Wi-Fi radio wakeup latency.
    local content
    content=$(cat << EOF
$header_tag
# Managed by Sathwik Server Mesh ($mode_label)
${ns_lines}${search_line}options timeout:2 attempts:2
EOF
)
    atomic_write_resolv "$content" "adguard" "$chosen_ip"
}

write_fallback_resolv() {
    local header_tag="$1"
    local mode_label="$2"
    local dhcp_lines=""
    local has_real_ns=0
    local src_file line skip ip

    for src_file in "$NM_RESOLV" "$SYSTEMD_RESOLV"; do
        if [ -f "$src_file" ]; then
            local file_lines=""
            local file_has_ns=0
            while IFS= read -r line; do
                skip=0
                case "$line" in
                    "nameserver 100.100.100.100"*|"nameserver 127."*)
                        skip=1
                        ;;
                    nameserver*)
                        local -a ips_arr=()
                        IFS=',' read -ra ips_arr <<< "$ADGUARD_IPS"
                        for ip in "${ips_arr[@]}"; do
                            [ -z "$ip" ] && continue
                            case "$line" in
                                "nameserver $ip"*) skip=1; break ;;
                            esac
                        done
                        if [ "$skip" -eq 0 ]; then
                            file_has_ns=1
                        fi
                        ;;
                    search*|domain*)
                        ;;
                    *)
                        skip=1
                        ;;
                esac
                if [ "$skip" -eq 0 ]; then
                    file_lines="${file_lines}${line}"$'\n'
                fi
            done < "$src_file"

            if [ "$file_has_ns" -eq 1 ]; then
                dhcp_lines="$file_lines"
                has_real_ns=1
                break
            elif [ -z "$dhcp_lines" ] && [ -n "$file_lines" ]; then
                dhcp_lines="$file_lines"
            fi
        fi
    done

    if [ "$has_real_ns" -eq 0 ] && [ -z "$dhcp_lines" ]; then
        dhcp_lines=""
    fi

    local content
    content=$(cat << EOF
$header_tag
# Managed by Sathwik Server Mesh ($mode_label)
${dhcp_lines}nameserver 1.1.1.1
nameserver 8.8.8.8
options timeout:1 attempts:1
EOF
)
    atomic_write_resolv "$content" "fallback" ""
}

# Detect QuickShell (ii) Dynamic Island for the target desktop user so we pass
# pure Material Symbol glyphs (avoiding hyphenated icon-name fallback to "person"),
# while keeping standard Freedesktop "-symbolic" icons on GNOME/KDE/Dunst/Mako/SwayNC.
mesh_is_quickshell_ii() {
    local target_home="${1:-${HOME:-}}"
    if [ -n "$target_home" ] && [ -d "${target_home}/.config/quickshell/ii" ]; then
        return 0
    fi
    return 1
}

# Resolve a logical icon role to the cleanest native icon name for the user's shell
mesh_resolve_icon() {
    local role="$1"
    local target_home="${2:-${HOME:-}}"
    if mesh_is_quickshell_ii "$target_home"; then
        case "$role" in
            shield)  printf "verified_user" ;;
            ok)      printf "check_circle" ;;
            sync)    printf "sync" ;;
            probe)   printf "speed" ;;
            warn)    printf "warning" ;;
            offline) printf "cloud_off" ;;
            vpn_off) printf "wifi_off" ;;
            update)  printf "system_update" ;;
            *)       printf "shield" ;;
        esac
    else
        case "$role" in
            shield)  printf "security-high-symbolic" ;;
            ok)      printf "object-select-symbolic" ;;
            sync)    printf "view-refresh-symbolic" ;;
            probe)   printf "network-transmit-receive-symbolic" ;;
            warn)    printf "dialog-warning-symbolic" ;;
            offline) printf "network-error-symbolic" ;;
            vpn_off) printf "network-error-symbolic" ;;
            update)  printf "software-update-available-symbolic" ;;
            *)       printf "security-high-symbolic" ;;
        esac
    fi
}

# Build a minimal fallback line for non-QuickShell notify-send daemons
mesh_progress_bar() {
    local pct="${1:-0}"
    printf "%d%%" "$pct"
}

# Send a real-value live step update via the unified clickable Dynamic Island card engine.
# Zero fake percentages, zero passive truncated osd.pill!
mesh_step_pill() {
    local slot="${1:-cli}"
    local category="${2:-security}"
    local icon_role="${3:-sync}"
    local urgency="${4:-normal}"
    local state="${5:-}"
    local title="${6:-MESHGUARD}"
    local body="${7:-}"
    local pct=-1
    case "$state" in
        on|off) pct=100 ;;
    esac
    mesh_live_notify "$slot" "$category" "$icon_role" "$urgency" "$pct" 1 "$title" "$body" 4500
}

# Cross-distro unified live-updating notification helper for interactive CLI actions.
# - Uses the exact same hover-expandable clickable card template across Hyprland/QuickShell ii,
#   GNOME, KDE, Dunst, Mako, and SwayNC (no truncated passive osd.pill!).
# - Intermediate steps update in-place silently via -r <id> using shared slot ID file.
# - Final result cards dispatch notify_action.sh asynchronously so hovering expands directly
#   into clickable terminal action pills ([ Status ] [ Doctor ], [ Verify ] [ Status ], etc.).
# - Silently no-ops on headless servers, SSH, TTYs, or when MESHGUARD_NO_NOTIFY=1.
mesh_live_notify() {
    [ "${MESHGUARD_NO_NOTIFY:-0}" = "1" ] && return 0

    local slot="${1:-cli}"
    local category="${2:-security}"
    local icon_role="${3:-shield}"
    local urgency="${4:-normal}"
    local pct="${5:--1}"
    local silent="${6:-1}"
    local title="${7:-Sathwik Server Mesh}"
    local body="${8:-}"
    local expire_ms="${9:-5000}"

    local target_uid="" target_gid="" target_user="" target_home="" runtime_dir="" bus_addr="" icon=""
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        if [ -n "${SUDO_UID:-}" ] && [ "${SUDO_UID}" -ge 1000 ] 2>/dev/null; then
            target_uid="$SUDO_UID"
            target_gid="${SUDO_GID:-$(id -g "$SUDO_UID" 2>/dev/null || echo "$SUDO_UID")}"
            target_home=$(getent passwd "$SUDO_UID" 2>/dev/null | cut -d: -f6 || true)
        else
            return 0
        fi
    else
        target_uid="${EUID:-$(id -u)}"
        [ "$target_uid" -ge 1000 ] 2>/dev/null || return 0
        target_gid="$(id -g 2>/dev/null || echo "$target_uid")"
        target_home="${HOME:-$(getent passwd "$target_uid" 2>/dev/null | cut -d: -f6 || true)}"
    fi

    runtime_dir="/run/user/${target_uid}"
    [ -S "${runtime_dir}/bus" ] || return 0
    bus_addr="unix:path=${runtime_dir}/bus"
    icon=$(mesh_resolve_icon "$icon_role" "$target_home")

    local -a runner=()
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        if command -v setpriv >/dev/null 2>&1; then
            runner=(setpriv --reuid="$target_uid" --regid="$target_gid" --clear-groups)
        elif target_user=$(id -nu "$target_uid" 2>/dev/null); then
            runner=(sudo -u "$target_user")
        else
            return 0
        fi
    fi

    # Final completed CLI cards use notify_action.sh so hovering opens clickable action pills!
    # On QuickShell ii, skip intermediate pct<100 frames (QuickShell ignores -r popup re-triggering)
    # and emit a single fresh, guaranteed-popup hover-expandable card with real final telemetry.
    if mesh_is_quickshell_ii "$target_home" && [ "$pct" -lt 100 ] 2>/dev/null; then
        return 0
    fi
    if [ "$pct" -ge 100 ] 2>/dev/null && [ -x "${NOTIFY_ACTION_BIN:-/usr/local/lib/sathwik-mesh/notify_action.sh}" ] && command -v systemd-run >/dev/null 2>&1; then
        local action_slot="$slot"
        [ "$category" = "network.error" ] && [ "$slot" = "cli" ] && action_slot="doctor"
        if HOME="$target_home" XDG_RUNTIME_DIR="$runtime_dir" DBUS_SESSION_BUS_ADDRESS="$bus_addr" \
            "${runner[@]}" systemd-run --user --collect --quiet \
                --working-directory="$target_home" \
                --property=KillMode=process \
                --unit="meshguard-notif-${action_slot}-${target_uid}-${RANDOM}" \
                "${NOTIFY_ACTION_BIN:-/usr/local/lib/sathwik-mesh/notify_action.sh}" \
                "$action_slot" "$urgency" "$title" "$body" >/dev/null 2>&1; then
            return 0
        fi
    fi

    command -v notify-send >/dev/null 2>&1 || return 0

    local id_file="${runtime_dir}/meshguard_notif_${slot}.id"
    local prev_id=""
    if [ -r "$id_file" ]; then
        IFS= read -r prev_id < "$id_file" 2>/dev/null || true
    fi

    local -a ns_cmd=(
        notify-send
        -u "$urgency"
        -a "Sathwik Server Mesh"
        -c "$category"
        -i "$icon"
        -t "$expire_ms"
        -p
        -h "boolean:transient:true"
    )
    if [ "$silent" = "1" ]; then
        ns_cmd+=(-h "boolean:suppress-sound:true")
    fi
    if [ -n "$prev_id" ] && [[ "$prev_id" =~ ^[0-9]+$ ]]; then
        ns_cmd+=(-r "$prev_id")
    fi
    ns_cmd+=("$title" "$body")

    local new_id=""
    if new_id=$(XDG_RUNTIME_DIR="$runtime_dir" DBUS_SESSION_BUS_ADDRESS="$bus_addr" \
        "${runner[@]}" "${ns_cmd[@]}" 2>/dev/null); then
        if [[ "$new_id" =~ ^[0-9]+$ ]]; then
            XDG_RUNTIME_DIR="$runtime_dir" DBUS_SESSION_BUS_ADDRESS="$bus_addr" \
                "${runner[@]}" sh -c 'printf "%s\n" "$1" > "$2"' _ "$new_id" "$id_file" 2>/dev/null || true
        fi
        return 0
    fi

    # Graceful fallback for minimal notification daemons lacking -p / -r / -h hints
    XDG_RUNTIME_DIR="$runtime_dir" DBUS_SESSION_BUS_ADDRESS="$bus_addr" \
        "${runner[@]}" notify-send -u "$urgency" -a "Sathwik Server Mesh" -i "$icon" -t "$expire_ms" \
        "$title" "$body" >/dev/null 2>&1 || true
}
EOF_COMMON
chmod 0755 "${COMMON_LIB}.tmp.$$"
chown root:root "${COMMON_LIB}.tmp.$$" 2>/dev/null || true
mv -f "${COMMON_LIB}.tmp.$$" "$COMMON_LIB"

# ------------------------------------------------------------------------------
# 4B. WRITE UPDATE NOTIFICATION VECTOR BADGE & ACTION HANDLER (notify_action.sh)
# ------------------------------------------------------------------------------
# Animate crisp monochrome SVG tick/spinner fallback (theme-native symbolic icons preferred)
cat << 'EOF_ICON' > "${UPDATE_ICON_SVG}.tmp.$$"
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="#E5E7EB" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
  <path d="M12 2.5 4.5 5.5v6c0 5 3.3 8.8 7.5 10 4.2-1.2 7.5-5 7.5-10v-6L12 2.5Z"/>
  <path d="M12 15V8.5"/>
  <path d="M9 11.2 12 8.2l3 3"/>
</svg>
EOF_ICON
chmod 0644 "${UPDATE_ICON_SVG}.tmp.$$"
chown root:root "${UPDATE_ICON_SVG}.tmp.$$" 2>/dev/null || true
mv -f "${UPDATE_ICON_SVG}.tmp.$$" "$UPDATE_ICON_SVG"

cat << 'EOF_NOTIFY' > "${NOTIFY_ACTION_BIN}.tmp.$$"
#!/usr/bin/env bash
# Interactive desktop notification dispatcher executed inside user's systemd --user session.
# Handles click actions ("default", "update", "changelog", "status", "doctor", "later") without blocking sathwik-dnsd.

set -uo pipefail

SLOT="${1:-route}"
URGENCY="${2:-normal}"
TITLE="${3:-Sathwik Server Mesh}"
BODY="${4:-}"
UPDATE_ICON_SVG="/usr/local/lib/sathwik-mesh/meshguard-update.svg"

command -v notify-send >/dev/null 2>&1 || exit 0

USER_RUN="${XDG_RUNTIME_DIR:-/tmp}"
PID_FILE="${USER_RUN}/meshguard_notif_${SLOT}.pid"
ID_FILE="${USER_RUN}/meshguard_notif_${SLOT}.id"

# Cancel any previous waiting notification helper for this same slot.
# Guard with /proc/*/cmdline so a terminal emulator that replaced an earlier helper via exec
# is NEVER accidentally killed when a command inside it triggers a new notification!
if [ -f "$PID_FILE" ]; then
    IFS= read -r old_pids < "$PID_FILE" 2>/dev/null || true
    old_self="${old_pids%%:*}"
    old_ns="${old_pids#*:}"
    if [ -n "$old_ns" ] && [ "$old_ns" != "$old_self" ] && [ -r "/proc/${old_ns}/cmdline" ]; then
        if tr '\0' ' ' < "/proc/${old_ns}/cmdline" 2>/dev/null | grep -q "notify-send"; then
            kill "$old_ns" 2>/dev/null || true
        fi
    fi
    if [ -n "$old_self" ] && [ "$old_self" != "$$" ] && [ -r "/proc/${old_self}/cmdline" ]; then
        if tr '\0' ' ' < "/proc/${old_self}/cmdline" 2>/dev/null | grep -q "notify_action.sh"; then
            kill "$old_self" 2>/dev/null || true
        fi
    fi
fi

NS_PID=""
cleanup_ns() {
    [ -n "${NS_PID:-}" ] && kill "$NS_PID" 2>/dev/null || true
}
trap cleanup_ns EXIT INT TERM

IS_QUICKSHELL_II=0
[ -d "${HOME:-}/.config/quickshell/ii" ] && IS_QUICKSHELL_II=1

PREV_ID=""
[ -f "$ID_FILE" ] && IFS= read -r PREV_ID < "$ID_FILE" 2>/dev/null || true

# QuickShell (ii) bug workaround (verified via qs log + notifications.json):
# Passing "-r <old_id>" replaces the card silently in the Notification Center with a stale
# timestamp and NEVER re-triggers the Dynamic Island popup! Closing the old card via standard
# CloseNotification and sending a fresh notification guarantees an immediate popup EVERY time
# while keeping zero duplicate cards in the Notification Center.
if [ "$IS_QUICKSHELL_II" -eq 1 ] && [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
    if command -v gdbus >/dev/null 2>&1; then
        gdbus call --session \
            --dest org.freedesktop.Notifications \
            --object-path /org/freedesktop/Notifications \
            --method org.freedesktop.Notifications.CloseNotification \
            "$PREV_ID" >/dev/null 2>&1 || true
    fi
    rm -f -- "$ID_FILE" 2>/dev/null || true
    PREV_ID=""
fi

# Resolve clean native icon: Material Symbols on QuickShell (ii) Dynamic Island
# (avoids hyphenated icon names falling back to "person"), Freedesktop symbolic elsewhere.
NOTIF_CATEGORY="security"
NOTIF_ROLE="shield"
case "$SLOT" in
    anomaly)
        NOTIF_CATEGORY="network.error"
        NOTIF_ROLE="warn"
        ;;
    verify)
        NOTIF_CATEGORY="network.error"
        NOTIF_ROLE="warn"
        ;;
    doctor)
        NOTIF_CATEGORY="network.error"
        NOTIF_ROLE="warn"
        ;;
    update)
        NOTIF_CATEGORY="security"
        NOTIF_ROLE="update"
        ;;
    tailscale)
        NOTIF_CATEGORY="security"
        NOTIF_ROLE="vpn_off"
        ;;
    suggest_auto)
        NOTIF_CATEGORY="security"
        NOTIF_ROLE="shield"
        ;;
    *)
        case "$TITLE" in
            *"Offline"*|*"Unreachable"*|*"Down"*)
                NOTIF_CATEGORY="network.error"
                NOTIF_ROLE="offline"
                ;;
            *"Unstable"*|*"Fault"*|*"Bug"*|*"Instability"*|*"Weak"*)
                NOTIF_CATEGORY="network.error"
                NOTIF_ROLE="warn"
                ;;
            *)
                NOTIF_CATEGORY="security"
                NOTIF_ROLE="shield"
                ;;
        esac
        ;;
esac

if [ "$IS_QUICKSHELL_II" -eq 1 ]; then
    case "$NOTIF_ROLE" in
        shield)  NOTIF_ICON="verified_user" ;;
        warn)    NOTIF_ICON="warning" ;;
        offline) NOTIF_ICON="cloud_off" ;;
        vpn_off) NOTIF_ICON="wifi_off" ;;
        update)  NOTIF_ICON="system_update" ;;
        *)       NOTIF_ICON="shield" ;;
    esac
else
    case "$NOTIF_ROLE" in
        shield)  NOTIF_ICON="security-high-symbolic" ;;
        warn)    NOTIF_ICON="dialog-warning-symbolic" ;;
        offline) NOTIF_ICON="network-error-symbolic" ;;
        vpn_off) NOTIF_ICON="network-error-symbolic" ;;
        update)  NOTIF_ICON="software-update-available-symbolic" ;;
        *)       NOTIF_ICON="security-high-symbolic" ;;
    esac
fi

if [ "$SLOT" = "update" ]; then
    NS_ARGS=(-u "$URGENCY" -a "Sathwik Server Mesh · Update" -c "$NOTIF_CATEGORY" -i "$NOTIF_ICON" -p -h boolean:resident:true)
    if [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
        NS_ARGS+=(-r "$PREV_ID")
    fi
    NS_ARGS+=(-A "default=Install" -A "changelog=Notes" -A "later=Later")
elif [ "$SLOT" = "tailscale" ]; then
    NS_ARGS=(-u "$URGENCY" -a "Sathwik Server Mesh" -c "$NOTIF_CATEGORY" -i "$NOTIF_ICON" -p)
    if [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
        NS_ARGS+=(-r "$PREV_ID")
    fi
    NS_ARGS+=(-A "default=Connect" -A "status=Status" -A "later=Later")
elif [ "$SLOT" = "suggest_auto" ]; then
    NS_ARGS=(-u "$URGENCY" -a "Sathwik Server Mesh" -c "$NOTIF_CATEGORY" -i "$NOTIF_ICON" -p)
    if [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
        NS_ARGS+=(-r "$PREV_ID")
    fi
    NS_ARGS+=(-A "default=Enable Auto" -A "stay_off=Stay Off")
elif [ "$SLOT" = "verify" ]; then
    NS_ARGS=(-u "$URGENCY" -a "Sathwik Server Mesh" -c "$NOTIF_CATEGORY" -i "$NOTIF_ICON" -p)
    if [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
        NS_ARGS+=(-r "$PREV_ID")
    fi
    NS_ARGS+=(-A "default=Verify" -A "status=Status")
elif [ "$SLOT" = "anomaly" ] || [ "$SLOT" = "doctor" ] || [ "$NOTIF_CATEGORY" = "network.error" ]; then
    NS_ARGS=(-u "$URGENCY" -a "Sathwik Server Mesh" -c "$NOTIF_CATEGORY" -i "$NOTIF_ICON" -p)
    if [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
        NS_ARGS+=(-r "$PREV_ID")
    fi
    NS_ARGS+=(-A "default=Doctor" -A "status=Status")
else
    NS_ARGS=(-u "$URGENCY" -a "Sathwik Server Mesh" -c "$NOTIF_CATEGORY" -i "$NOTIF_ICON" -p)
    if [ -n "$PREV_ID" ] && [[ "$PREV_ID" =~ ^[0-9]+$ ]]; then
        NS_ARGS+=(-r "$PREV_ID")
    fi
    NS_ARGS+=(-A "default=Status" -A "doctor=Doctor")
fi

launch_terminal_action() {
    local mode="$1"
    local term_script old_umask
    old_umask=$(umask)
    umask 077
    term_script=$(mktemp "${USER_RUN}/meshguard-term.XXXXXXXXXX.sh") || { umask "$old_umask"; exit 1; }

    cat << 'EOF_TERM_HDR' > "$term_script"
#!/usr/bin/env bash
rm -f -- "$0" 2>/dev/null || true
umask 022
TARGET_HOME="${HOME:-/home/$(id -un 2>/dev/null || true)}"
if [ -n "$TARGET_HOME" ] && [ -d "$TARGET_HOME" ]; then
    cd "$TARGET_HOME" 2>/dev/null || true
fi
clear 2>/dev/null || true
if command -v fastfetch >/dev/null 2>&1; then
    fastfetch
    printf "\n"
fi
printf "\033[1;36m  MESHGUARD\033[0m  \033[2;37m·\033[0m  \033[0;37mSathwik Server Mesh\033[0m\n"
printf "\033[2;36m  ──────────────────────────────────────────\033[0m\n\n"
EOF_TERM_HDR

    case "$mode" in
        update|changelog)
            local auto_flag="0"
            [ "$mode" = "update" ] && auto_flag="1"
            cat << EOF_TERM_UPD >> "$term_script"
AUTO_INSTALL="$auto_flag"
CUR_VER="current"
AVAIL_VER="latest"
REPO_BASE="https://raw.githubusercontent.com/sathwik4444/MESHGUARD/main"
if [ -r /usr/local/lib/sathwik-mesh/common.sh ]; then
    CUR_VER=\$(awk -F'"' '/^MESHGUARD_VERSION=/{print \$2; exit}' /usr/local/lib/sathwik-mesh/common.sh 2>/dev/null || echo "current")
fi
if [ -r /run/sathwik-mesh/available_update ]; then
    IFS= read -r AVAIL_VER < /run/sathwik-mesh/available_update 2>/dev/null || true
fi
if [ -z "\$AVAIL_VER" ] || [ "\$AVAIL_VER" = "latest" ]; then
    AVAIL_VER=\$(curl -fsSL --proto '=https' --tlsv1.2 --max-redirs 0 --connect-timeout 2 --max-time 4 "\${REPO_BASE}/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "latest")
fi

VER_LINE="Current  v\${CUR_VER}   →   New Release  v\${AVAIL_VER}"
PAD_COUNT=\$((58 - \${#VER_LINE}))
[ "\$PAD_COUNT" -lt 0 ] && PAD_COUNT=0
PAD_STR=\$(printf "%*s" "\$PAD_COUNT" "")
printf "\033[33m╭─ UPDATE READY ─────────────────────────────────────────────╮\033[0m\n"
printf "\033[33m│\033[0m  \033[1;97m%s\033[0m%s\033[33m│\033[0m\n" "\$VER_LINE" "\$PAD_STR"
printf "\033[33m│\033[0m  \033[0;32mSecurity  TLS 1.2 + SHA-256 Checksum Verified\033[0m             \033[33m│\033[0m\n"
printf "\033[33m│\033[0m  \033[0;36mPreserve  AdGuard IP · Failover Mode · Tailscale Login\033[0m    \033[33m│\033[0m\n"
printf "\033[33m╰────────────────────────────────────────────────────────────╯\033[0m\n"

NOTES=\$(curl -fsSL --proto '=https' --tlsv1.2 --max-redirs 0 --connect-timeout 2 --max-time 4 "\${REPO_BASE}/CHANGELOG.md" 2>/dev/null | awk '/^## \\[/{c++; if(c>1) exit; next} c==1 && NF{print}' | head -n 7 || true)
if [ -n "\$NOTES" ]; then
    printf "\n\033[1;36mRelease Highlights:\033[0m\n"
    printf "%s\n" "\$NOTES" | sed 's/^/  /'
fi
printf "\n"

DO_UPDATE=1
if [ "\$AUTO_INSTALL" != "1" ]; then
    printf "\033[1;33m[Enter / y]\033[0m Install Update (sudo)   \033[0;36m[s]\033[0m Server Status   \033[2;37m[q]\033[0m Later : "
    read -r -n 1 choice || choice="q"
    printf "\n\n"
    case "\$choice" in
        ""|"y"|"Y") DO_UPDATE=1 ;;
        "s"|"S") DO_UPDATE=0; server status || true ;;
        *) DO_UPDATE=0; printf "\033[2;37mUpdate postponed. Run 'sudo server update' anytime.\033[0m\n\n" ;;
    esac
fi

    if [ "\$DO_UPDATE" -eq 1 ]; then
        printf "\033[1;33m▲  Launching SHA-256 verified updater (sudo server update)...\033[0m\n\n"
        MESHGUARD_NO_NOTIFY=1 sudo server update || true
        printf "\n\033[0;32m✓ Updater finished! Press Ctrl+D or close this window when ready.\033[0m\n"
    fi
    exec env MESHGUARD_SKIP_FASTFETCH=1 "\${SHELL:-/bin/bash}" -i
EOF_TERM_UPD
            ;;
        tsup)
            cat << 'EOF_TERM_TS' >> "$term_script"
printf "\033[36m╭─ TAILSCALE CONNECT ────────────────────────────────────────╮\033[0m\n"
printf "\033[36m│\033[0m  \033[1;97mConnect Tailscale to Sathwik Server Mesh\033[0m                  \033[36m│\033[0m\n"
printf "\033[36m│\033[0m  \033[0;37mEnter your sudo password below to enable Tailscale.\033[0m       \033[36m│\033[0m\n"
printf "\033[36m╰────────────────────────────────────────────────────────────╯\033[0m\n\n"
if ! systemctl is-active --quiet tailscaled 2>/dev/null; then
    printf "\033[1;33m▸ Starting tailscaled service...\033[0m\n"
    sudo systemctl start tailscaled || true
fi
TS_STATE=""
if command -v tailscale >/dev/null 2>&1; then
    TS_STATE=$(tailscale status --json 2>/dev/null | sed -n 's/.*"BackendState"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)
fi
if [ "$TS_STATE" = "NeedsLogin" ] || [ "$TS_STATE" = "NeedsMachineAuth" ]; then
    printf "\033[1;33m▸ Tailscale sign-in required — running: sudo tailscale up --accept-dns=false --qr\033[0m\n\n"
    sudo tailscale up --accept-dns=false --qr || true
else
    printf "\033[1;32m▸ Running: sudo tailscale up --accept-dns=false\033[0m\n\n"
    sudo tailscale up --accept-dns=false || true
fi
printf "\n"
MESHGUARD_NO_NOTIFY=1 server status || true
exec env MESHGUARD_SKIP_FASTFETCH=1 "${SHELL:-/bin/bash}" -i
EOF_TERM_TS
            ;;
        auto_mode)
            cat << 'EOF_TERM_AUTO' >> "$term_script"
printf "\033[2;37m$\033[0m \033[1;97msudo server auto\033[0m\n\n"
MESHGUARD_NO_NOTIFY=1 sudo server auto || true
exec env MESHGUARD_SKIP_FASTFETCH=1 "${SHELL:-/bin/bash}" -i
EOF_TERM_AUTO
            ;;
        verify)
            cat << 'EOF_TERM_VER' >> "$term_script"
printf "\033[2;37m$\033[0m \033[1;97mserver verify\033[0m\n\n"
MESHGUARD_NO_NOTIFY=1 server verify || true
exec env MESHGUARD_SKIP_FASTFETCH=1 "${SHELL:-/bin/bash}" -i
EOF_TERM_VER
            ;;
        doctor)
            cat << 'EOF_TERM_DOC' >> "$term_script"
printf "\033[2;37m$\033[0m \033[1;97mserver doctor\033[0m\n"
MESHGUARD_NO_NOTIFY=1 server doctor || true
printf "\n\033[2;37m$\033[0m \033[1;97mserver status\033[0m\n"
MESHGUARD_NO_NOTIFY=1 server status || true
exec env MESHGUARD_SKIP_FASTFETCH=1 "${SHELL:-/bin/bash}" -i
EOF_TERM_DOC
            ;;
        *)
            cat << 'EOF_TERM_STA' >> "$term_script"
printf "\033[2;37m$\033[0m \033[1;97mserver status\033[0m\n"
MESHGUARD_NO_NOTIFY=1 server status || true
exec env MESHGUARD_SKIP_FASTFETCH=1 "${SHELL:-/bin/bash}" -i
EOF_TERM_STA
            ;;
    esac
    chmod 0700 "$term_script"
    umask "$old_umask"
    # Release our PID file BEFORE exec'ing the terminal emulator so future notifications
    # on this same slot can NEVER kill the user's open terminal window!
    rm -f -- "$PID_FILE" 2>/dev/null || true
    NS_PID=""

    if command -v kgx >/dev/null 2>&1; then
        exec kgx -T "Sathwik Server Mesh" -e "$term_script"
    elif command -v ptyxis >/dev/null 2>&1; then
        exec ptyxis -- "$term_script"
    elif command -v gnome-terminal >/dev/null 2>&1; then
        exec gnome-terminal --title="Sathwik Server Mesh" -- "$term_script"
    elif command -v konsole >/dev/null 2>&1; then
        exec konsole -e "$term_script"
    elif command -v xfce4-terminal >/dev/null 2>&1; then
        exec xfce4-terminal -T "Sathwik Server Mesh" -e "$term_script"
    elif command -v kitty >/dev/null 2>&1; then
        exec kitty --title "Sathwik Server Mesh" "$term_script"
    elif command -v alacritty >/dev/null 2>&1; then
        exec alacritty -T "Sathwik Server Mesh" -e "$term_script"
    elif command -v wezterm >/dev/null 2>&1; then
        exec wezterm start -- "$term_script"
    elif command -v foot >/dev/null 2>&1; then
        exec foot "$term_script"
    elif command -v xterm >/dev/null 2>&1; then
        exec xterm -T "Sathwik Server Mesh" -e "$term_script"
    elif command -v x-terminal-emulator >/dev/null 2>&1; then
        exec x-terminal-emulator -e "$term_script"
    else
        rm -f -- "$term_script"
        exit 1
    fi
}

coproc NS_PROC {
    exec notify-send "${NS_ARGS[@]}" "$TITLE" "$BODY" 2>/dev/null
}
NS_PID=$!
printf "%s:%s\n" "$$" "$NS_PID" > "$PID_FILE" 2>/dev/null || true

WAIT_SEC=1800
[ "$SLOT" = "update" ] && WAIT_SEC=14400

line1=""
action=""
if IFS= read -r -t "$WAIT_SEC" -u "${NS_PROC[0]}" line1 2>/dev/null; then
    if [[ "$line1" =~ ^[0-9]+$ ]]; then
        printf "%s\n" "$line1" > "$ID_FILE" 2>/dev/null || true
        IFS= read -r -t "$WAIT_SEC" -u "${NS_PROC[0]}" action 2>/dev/null || true
    else
        action="$line1"
    fi
else
    # Clean up idle watcher & notify-send so transient user units do not linger indefinitely
    kill "$NS_PID" 2>/dev/null || true
fi

wait "$NS_PID" 2>/dev/null
ns_rc=$?
NS_PID=""

if [ -z "$line1" ] && [ "$ns_rc" -ne 0 ] && [ "$ns_rc" -ne 143 ]; then
    # Fallback for minimal notification daemons without -A action support
    local_fb_args=(-u "$URGENCY" -a "Sathwik Server Mesh")
    if [ "$SLOT" = "update" ]; then
        local_fb_args=(-u "$URGENCY" -a "Sathwik Server Mesh · Updater" -h boolean:resident:true)
        [ -f "$UPDATE_ICON_SVG" ] && local_fb_args+=(-i "$UPDATE_ICON_SVG")
    fi
    notify-send "${local_fb_args[@]}" "$TITLE" "$BODY" >/dev/null 2>&1 || true
    exit 0
fi

case "$action" in
    update)
        launch_terminal_action "update"
        ;;
    changelog)
        launch_terminal_action "changelog"
        ;;
    tsup)
        launch_terminal_action "tsup"
        ;;
    stay_off)
        printf "%(%s)T\n" -1 > "${USER_RUN}/meshguard_auto_snoozed_at" 2>/dev/null || true
        exit 0
        ;;
    later)
        if [ "$SLOT" = "tailscale" ]; then
            printf "%(%s)T\n" -1 > "${USER_RUN}/meshguard_ts_snoozed_at" 2>/dev/null || true
        else
            printf "%(%s)T\n" -1 > "${USER_RUN}/meshguard_update_snoozed_at" 2>/dev/null || true
        fi
        exit 0
        ;;
    verify)
        launch_terminal_action "verify"
        ;;
    doctor)
        launch_terminal_action "doctor"
        ;;
    status)
        launch_terminal_action "status"
        ;;
    default)
        if [ "$SLOT" = "update" ]; then
            launch_terminal_action "update"
        elif [ "$SLOT" = "tailscale" ]; then
            launch_terminal_action "tsup"
        elif [ "$SLOT" = "suggest_auto" ]; then
            launch_terminal_action "auto_mode"
        elif [ "$SLOT" = "verify" ]; then
            launch_terminal_action "verify"
        elif [ "$SLOT" = "anomaly" ] || [ "$SLOT" = "doctor" ] || [ "$NOTIF_CATEGORY" = "network.error" ]; then
            launch_terminal_action "doctor"
        else
            launch_terminal_action "status"
        fi
        ;;
esac
EOF_NOTIFY
chmod 0755 "${NOTIFY_ACTION_BIN}.tmp.$$"
chown root:root "${NOTIFY_ACTION_BIN}.tmp.$$" 2>/dev/null || true
mv -f "${NOTIFY_ACTION_BIN}.tmp.$$" "$NOTIFY_ACTION_BIN"

# ------------------------------------------------------------------------------
# 5. WRITE THE HARDENED BACKGROUND DAEMON (/usr/local/lib/sathwik-mesh/sathwik-dnsd)
# ------------------------------------------------------------------------------
cat << 'EOF_DAEMON' > "${DAEMON_BIN}.tmp.$$"
#!/usr/bin/env bash
# ==============================================================================
# SATHWIK-DNSD: HARDENED ADAPTIVE DNS FAILOVER DAEMON
# - Zero-fork steady-state loop via persistent Python 3 dns_probe.py coprocess
# - Multi-retry UDP probing + adaptive polling cadence (3s burst -> 6s steady)
# - Anti-flap hysteresis + 180s notification cooldown (setpriv / zero-pam)
# ==============================================================================

set -uo pipefail

# shellcheck disable=SC1091
source /usr/local/lib/sathwik-mesh/common.sh

ensure_run_dir
install -d -m 0755 -o root -g root "$STATE_DIR" "$RUN_DIR"
load_mesh_config

if [ ! -f "$MODE_FILE" ]; then
    printf "auto\n" > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
fi

rm -f "$FIFO_FILE"
mkfifo -m 0600 "$FIFO_FILE"
exec 8<>"$FIFO_FILE"

COPROC_PID=""
cleanup() {
    exec 8<&- 8>&- 2>/dev/null || true
    if [ -n "${COPROC_PID:-}" ]; then
        kill "$COPROC_PID" 2>/dev/null || true
    fi
    rm -f "$FIFO_FILE"
    exit 0
}
trap cleanup EXIT INT TERM

notify_single_uid() {
    local uid="$1"
    local runtime_dir="$2"
    local slot="$3"
    local _unused_icon="$4"
    local urgency="$5"
    local title="$6"
    local body="$7"
    local user_name gid user_home

    command -v notify-send >/dev/null 2>&1 || return 0
    [ -S "${runtime_dir}/bus" ] || return 0
    [ "$uid" -ge 1000 ] 2>/dev/null || return 0
    [ "$uid" -lt 65000 ] 2>/dev/null || return 0
    user_name=$(id -nu "$uid" 2>/dev/null || true)
    [ -n "$user_name" ] || return 0
    user_home=$(getent passwd "$uid" 2>/dev/null | cut -d: -f6 || true)
    [ -n "$user_home" ] && [ -d "$user_home" ] || user_home="/home/${user_name}"

    local -a exec_cmd=()
    if command -v setpriv >/dev/null 2>&1; then
        gid=$(id -g "$uid" 2>/dev/null || printf "%s" "$uid")
        exec_cmd=(setpriv --reuid="$uid" --regid="$gid" --clear-groups)
    else
        exec_cmd=(sudo -u "$user_name")
    fi

    # Launch interactive notify_action.sh in user@UID.service so terminal clicks escape daemon cgroup
    if [ -x "$NOTIFY_ACTION_BIN" ] && command -v systemd-run >/dev/null 2>&1; then
        if HOME="$user_home" \
           XDG_RUNTIME_DIR="$runtime_dir" \
           DBUS_SESSION_BUS_ADDRESS="unix:path=${runtime_dir}/bus" \
           "${exec_cmd[@]}" systemd-run --user --collect --quiet \
               --working-directory="$user_home" \
               --property=KillMode=process \
               --unit="meshguard-notif-${slot}-${uid}-${RANDOM}" \
               "$NOTIFY_ACTION_BIN" "$slot" "$urgency" "$title" "$body" >/dev/null 2>&1; then
            return 0
        fi
    fi

    DISPLAY="${DISPLAY:-:0}" \
    WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=${runtime_dir}/bus" \
    "${exec_cmd[@]}" notify-send -u "$urgency" -a "Sathwik Server Mesh" "$title" "$body" >/dev/null 2>&1 || true
}

# Verify org.freedesktop.Notifications is actually owned before consuming one-time boot markers
has_notification_owner() {
    local uid="$1"
    local runtime_dir="$2"
    command -v gdbus >/dev/null 2>&1 || return 0
    local user_name gid
    local -a exec_cmd=()
    if command -v setpriv >/dev/null 2>&1; then
        gid=$(id -g "$uid" 2>/dev/null || printf "%s" "$uid")
        exec_cmd=(setpriv --reuid="$uid" --regid="$gid" --clear-groups)
    else
        user_name=$(id -nu "$uid" 2>/dev/null || return 0)
        exec_cmd=(sudo -u "$user_name")
    fi
    XDG_RUNTIME_DIR="$runtime_dir" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=${runtime_dir}/bus" \
    "${exec_cmd[@]}" gdbus call --session \
        --dest org.freedesktop.DBus \
        --object-path /org/freedesktop/DBus \
        --method org.freedesktop.DBus.NameHasOwner \
        "org.freedesktop.Notifications" 2>/dev/null | grep -q "true"
}

# Send desktop notification ONLY to active human GUI users (UID >= 1000)
notify_desktop_users() {
    local slot="$1"
    local icon="$2"
    local urgency="$3"
    local title="$4"
    local body="$5"

    command -v notify-send >/dev/null 2>&1 || return 0

    local runtime_dir uid
    for runtime_dir in /run/user/[0-9]*; do
        [ -d "$runtime_dir" ] || continue
        uid="${runtime_dir##*/}"
        notify_single_uid "$uid" "$runtime_dir" "$slot" "$icon" "$urgency" "$title" "$body"
    done
}

# Check GitHub VERSION every 1h; remind outdated running sessions once per login & every 6h
UPDATE_CHECK_INTERVAL=3600
UPDATE_REMIND_INTERVAL=21600
LAST_UPDATE_FAIL_TIME=0
printf -v DAEMON_START_TIME '%(%s)T' -1

check_updates_once_per_login() {
    local now=0 last_chk=0 remote_ver="" avail_ver=""
    printf -v now '%(%s)T' -1

    # Let network/DHCP settle right after boot before querying GitHub
    [ $((now - DAEMON_START_TIME)) -ge 15 ] || return 0

    [ -f "$LAST_UPDATE_CHECK_FILE" ] && IFS= read -r last_chk < "$LAST_UPDATE_CHECK_FILE" 2>/dev/null || true
    if [ $((now - ${last_chk:-0})) -ge "$UPDATE_CHECK_INTERVAL" ] && [ $((now - LAST_UPDATE_FAIL_TIME)) -ge 300 ]; then
        if remote_ver=$(fetch_remote_version); then
            ensure_run_dir
            printf "%s\n" "$now" > "$LAST_UPDATE_CHECK_FILE"
            chmod 0644 "$LAST_UPDATE_CHECK_FILE" 2>/dev/null || true
            if version_gt "$remote_ver" "$MESHGUARD_VERSION"; then
                printf "%s\n" "$remote_ver" > "$AVAILABLE_UPDATE_FILE"
                chmod 0644 "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
                echo "[sathwik-dnsd] ⬆️ Update available on GitHub: v${MESHGUARD_VERSION} -> v${remote_ver} (Run: sudo server update)"
            else
                rm -f "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
            fi
        else
            LAST_UPDATE_FAIL_TIME=$now
        fi
    fi

    [ -f "$AVAILABLE_UPDATE_FILE" ] || return 0
    IFS= read -r avail_ver < "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
    if [ -z "$avail_ver" ] || ! version_gt "$avail_ver" "$MESHGUARD_VERSION"; then
        rm -f "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
        return 0
    fi

    local runtime_dir uid bus_sig marker snooze_file last_notif_ts=0 snooze_ts=0
    for runtime_dir in /run/user/[0-9]*; do
        [ -d "$runtime_dir" ] || continue
        [ -S "${runtime_dir}/bus" ] || continue
        uid="${runtime_dir##*/}"
        [ "$uid" -ge 1000 ] 2>/dev/null || continue
        [ "$uid" -lt 65000 ] 2>/dev/null || continue

        bus_sig=$(stat -c '%i_%Y' "${runtime_dir}/bus" 2>/dev/null || echo "session")
        marker="${RUN_DIR}/update_notified_${uid}_${bus_sig}"
        snooze_file="${runtime_dir}/meshguard_update_snoozed_at"
        last_notif_ts=0
        if [ -f "$marker" ]; then
            IFS= read -r last_notif_ts < "$marker" 2>/dev/null || true
            [[ "$last_notif_ts" =~ ^[0-9]+$ ]] || last_notif_ts=0
        fi
        if [ -f "$snooze_file" ]; then
            snooze_ts=0
            IFS= read -r snooze_ts < "$snooze_file" 2>/dev/null || true
            if [[ "$snooze_ts" =~ ^[0-9]+$ ]] && [ "$snooze_ts" -gt "$last_notif_ts" ]; then
                last_notif_ts="$snooze_ts"
            fi
        fi
        if [ ! -f "$marker" ] || [ $((now - last_notif_ts)) -ge "$UPDATE_REMIND_INTERVAL" ]; then
            notify_single_uid "$uid" "$runtime_dir" "update" "software-update-available-symbolic" "normal" \
                "Update Ready · v${avail_ver}" \
                "v${MESHGUARD_VERSION} → v${avail_ver} · Click to install"
            rm -f "${RUN_DIR}/update_notified_${uid}_"* 2>/dev/null || true
            printf "%s\n" "$now" > "$marker"
            chmod 0644 "$marker" 2>/dev/null || true
        fi
    done
}

# Detect Tailscale backend state cleanly 18s after boot/daemon start.
# If Tailscale is off or needs sign-in, politely notify the user with a one-click
# action that opens a terminal running "sudo tailscale up --accept-dns=false".
TAILSCALE_BOOT_DELAY=18
LAST_TS_CHECK_TIME=0
TS_CHECK_INTERVAL=15

get_tailscale_backend_state() {
    command -v tailscale >/dev/null 2>&1 || { echo "Missing"; return 0; }
    if ! systemctl is-active --quiet tailscaled 2>/dev/null; then
        echo "DaemonDown"
        return 0
    fi
    local state=""
    state=$(tailscale status --json 2>/dev/null | sed -n 's/.*"BackendState"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)
    if [ -n "$state" ]; then
        echo "$state"
        return 0
    fi
    if tailscale ip -4 >/dev/null 2>&1; then
        echo "Running"
    else
        echo "Stopped"
    fi
}

check_tailscale_after_boot() {
    local now=0
    printf -v now '%(%s)T' -1
    [ $((now - DAEMON_START_TIME)) -ge "$TAILSCALE_BOOT_DELAY" ] || return 0
    [ $((now - LAST_TS_CHECK_TIME)) -ge "$TS_CHECK_INTERVAL" ] || return 0
    LAST_TS_CHECK_TIME=$now

    local ts_state
    ts_state=$(get_tailscale_backend_state)
    if [ "$ts_state" = "Running" ] || [ "$ts_state" = "Missing" ]; then
        rm -f "${RUN_DIR}/tailscale_notified_"* 2>/dev/null || true
        return 0
    fi

    local ts_title="Tailscale is Off"
    local ts_body="Click to connect Sathwik Server"
    case "$ts_state" in
        NeedsLogin|NeedsMachineAuth)
            ts_title="Tailscale Sign-In Needed"
            ts_body="Click to sign in to the mesh"
            ;;
        DaemonDown)
            ts_title="Tailscale Service Off"
            ts_body="Click to start & connect mesh"
            ;;
    esac

    local runtime_dir uid bus_sig marker snooze_file last_notif_ts=0 snooze_ts=0
    for runtime_dir in /run/user/[0-9]*; do
        [ -d "$runtime_dir" ] || continue
        [ -S "${runtime_dir}/bus" ] || continue
        uid="${runtime_dir##*/}"
        [ "$uid" -ge 1000 ] 2>/dev/null || continue
        [ "$uid" -lt 65000 ] 2>/dev/null || continue

        bus_sig=$(stat -c '%i_%Y' "${runtime_dir}/bus" 2>/dev/null || echo "session")
        marker="${RUN_DIR}/tailscale_notified_${uid}_${bus_sig}"
        snooze_file="${runtime_dir}/meshguard_ts_snoozed_at"
        last_notif_ts=0
        if [ -f "$marker" ]; then
            IFS= read -r last_notif_ts < "$marker" 2>/dev/null || true
            [[ "$last_notif_ts" =~ ^[0-9]+$ ]] || last_notif_ts=0
        fi
        if [ -f "$snooze_file" ]; then
            snooze_ts=0
            IFS= read -r snooze_ts < "$snooze_file" 2>/dev/null || true
            if [[ "$snooze_ts" =~ ^[0-9]+$ ]] && [ "$snooze_ts" -gt "$last_notif_ts" ]; then
                last_notif_ts="$snooze_ts"
            fi
        fi
        if [ ! -f "$marker" ] || [ $((now - last_notif_ts)) -ge "$UPDATE_REMIND_INTERVAL" ]; then
            # Wait until the desktop notification daemon (QuickShell/GNOME/etc.) is actually up after login
            has_notification_owner "$uid" "$runtime_dir" || continue
            notify_single_uid "$uid" "$runtime_dir" "tailscale" "network-error-symbolic" "normal" \
                "$ts_title" "$ts_body"
            rm -f "${RUN_DIR}/tailscale_notified_${uid}_"* 2>/dev/null || true
            printf "%s\n" "$now" > "$marker"
            chmod 0644 "$marker" 2>/dev/null || true
        fi
    done
}

# Start persistent single-process Python 3 DNS Validator Coprocess
USE_PY_COPROC=0
start_py_coproc() {
    if command -v python3 >/dev/null 2>&1 && [ -f "$PROBE_PY" ]; then
        coproc DNS_WORKER {
            exec python3 -u "$PROBE_PY" --daemon
        }
        COPROC_PID=$!
        USE_PY_COPROC=1
    fi
}
start_py_coproc

probe_single_fallback() {
    local target_ip="$1"
    local timeout_sec="${2:-2}"
    local tx_hi=$(( (RANDOM % 254) + 1 ))
    local tx_lo=$(( (RANDOM % 254) + 1 ))
    local tx_hex
    printf -v tx_hex "\\\\x%02x\\\\x%02x" "$tx_hi" "$tx_lo"
    local query="${tx_hex}\\x01\\x00\\x00\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x07example\\x03com\\x00\\x00\\x01\\x00\\x01"

    if ! exec 3<>"/dev/udp/${target_ip}/53" 2>/dev/null; then
        LAST_FALLBACK_REASON="SOCKET_ERR"
        return 1
    fi
    if ! printf "%b" "$query" >&3 2>/dev/null; then
        exec 3<&- 3>&- 2>/dev/null || true
        LAST_FALLBACK_REASON="SEND_ERR"
        return 1
    fi

    local raw_bytes
    raw_bytes=$(timeout "$timeout_sec" dd bs=512 count=1 <&3 2>/dev/null | od -An -tu1 -v) || true
    exec 3<&- 3>&- 2>/dev/null || true

    local -a bytes=()
    # shellcheck disable=SC2206
    bytes=($raw_bytes)
    local len="${#bytes[@]}"

    if [ "$len" -lt 45 ]; then
        LAST_FALLBACK_REASON="TIMEOUT_OR_SHORT"
        return 1
    fi
    if [ "${bytes[0]}" -ne "$tx_hi" ] || [ "${bytes[1]}" -ne "$tx_lo" ]; then
        LAST_FALLBACK_REASON="TXID_MISMATCH"
        return 1
    fi
    if [ $(( bytes[2] & 128 )) -eq 0 ] || [ $(( bytes[2] & 120 )) -ne 0 ]; then
        LAST_FALLBACK_REASON="INVALID_FLAGS"
        return 1
    fi
    local rcode=$(( bytes[3] & 15 ))
    if [ "$rcode" -ne 0 ]; then
        LAST_FALLBACK_REASON="RCODE_${rcode}"
        return 1
    fi
    local qdcount=$(( (bytes[4] << 8) | bytes[5] ))
    local ancount=$(( (bytes[6] << 8) | bytes[7] ))
    if [ "$qdcount" -lt 1 ] || [ "$ancount" -lt 1 ]; then
        LAST_FALLBACK_REASON="NO_ANSWERS"
        return 1
    fi
    local ip1="${bytes[$((len - 4))]}"
    local ip2="${bytes[$((len - 3))]}"
    local ip3="${bytes[$((len - 2))]}"
    local ip4="${bytes[$((len - 1))]}"
    if [ "$ip1" -eq 0 ] && [ "$ip2" -eq 0 ] && [ "$ip3" -eq 0 ] && [ "$ip4" -eq 0 ]; then
        LAST_FALLBACK_REASON="SINKHOLED_0_0_0_0"
        return 1
    fi
    return 0
}

probe_adguard_fallback() {
    local timeout_sec="${1:-2}"
    ensure_run_dir
    LAST_FALLBACK_REASON="TIMEOUT"
    local ip
    local -a ips_arr=()
    IFS=',' read -ra ips_arr <<< "$ADGUARD_IPS"
    for ip in "${ips_arr[@]}"; do
        [ -z "$ip" ] && continue
        if probe_single_fallback "$ip" "$timeout_sec"; then
            VERIFIED_IP="$ip"
            printf "OK %s 10 NOERROR\n" "$ip" > "$LAST_STATUS_FILE"
            chmod 0644 "$LAST_STATUS_FILE" 2>/dev/null || true
            return 0
        fi
    done
    VERIFIED_IP=""
    printf "FAIL %s 0 %s\n" "$PRIMARY_ADGUARD_IP" "$LAST_FALLBACK_REASON" > "$LAST_STATUS_FILE"
    chmod 0644 "$LAST_STATUS_FILE" 2>/dev/null || true
    return 1
}

VERIFIED_IP=""
VERIFIED_MS="0"
COPROC_REQ_SEQ=0

reset_py_coproc() {
    if [ -n "${COPROC_PID:-}" ]; then
        kill "$COPROC_PID" 2>/dev/null || true
    fi
    COPROC_PID=""
    USE_PY_COPROC=0
}

coproc_exchange() {
    # Framed request/response with sequence ID — immune to stale-pipe desync
    local cmd_verb="$1"
    local args="$2"
    local read_budget="$3"

    if [ "$USE_PY_COPROC" -ne 1 ] || ! kill -0 "${COPROC_PID:-0}" 2>/dev/null; then
        start_py_coproc
    fi
    [ "$USE_PY_COPROC" -eq 1 ] && kill -0 "${COPROC_PID:-0}" 2>/dev/null || return 1

    COPROC_REQ_SEQ=$((COPROC_REQ_SEQ + 1))
    local seq="$COPROC_REQ_SEQ"
    local expected_prefix="${cmd_verb} ${seq} "

    if ! printf "%s %s %s\n" "$cmd_verb" "$seq" "$args" >&"${DNS_WORKER[1]}" 2>/dev/null; then
        reset_py_coproc
        return 1
    fi

    local line="" tries=0
    while [ "$tries" -lt 4 ]; do
        if IFS= read -r -t "$read_budget" -u "${DNS_WORKER[0]}" line 2>/dev/null; then
            if [[ "$line" == "${expected_prefix}"* ]]; then
                COPROC_REPLY="${line#"$expected_prefix"}"
                return 0
            fi
            tries=$((tries + 1))
        else
            # Timed out waiting for coprocess -> terminate & respawn cleanly so pipe never desyncs
            reset_py_coproc
            return 1
        fi
    done
    reset_py_coproc
    return 1
}

probe_adguard() {
    local timeout_sec="${1:-2.0}"
    local retries="${2:-2}"
    local int_timeout="${timeout_sec%.*}"
    local -a ips_arr=()
    IFS=',' read -ra ips_arr <<< "$ADGUARD_IPS"
    local num_ips="${#ips_arr[@]}"
    [ "$num_ips" -lt 1 ] && num_ips=1
    local read_budget=$(( ((${int_timeout:-2} * retries) + 1) * num_ips + 4 ))

    local COPROC_REPLY=""
    if command -v python3 >/dev/null 2>&1 && [ -f "$PROBE_PY" ]; then
        if coproc_exchange "PROBE" "$ADGUARD_IPS $timeout_sec $retries" "$read_budget"; then
            ensure_run_dir
            local r_status="" r_ip="" r_ms="0" r_reason=""
            read -r r_status r_ip r_ms r_reason <<< "$COPROC_REPLY"
            printf "%s %s %s (%s)\n" "$r_status" "$r_ms" "$r_reason" "$r_ip" > "$LAST_STATUS_FILE"
            chmod 0644 "$LAST_STATUS_FILE" 2>/dev/null || true
            if [ "$r_status" = "OK" ]; then
                VERIFIED_IP="$r_ip"
                VERIFIED_MS="$r_ms"
                return 0
            else
                VERIFIED_IP=""
                VERIFIED_MS="0"
                return 1
            fi
        fi
    fi
    VERIFIED_MS="10"
    probe_adguard_fallback "$timeout_sec"
}

LAST_FAULT_CLASS="SERVER_OFFLINE"
LAST_FAULT_MSG="Server unreachable."
diagnose_adguard_fault() {
    LAST_FAULT_CLASS="SERVER_OFFLINE"
    LAST_FAULT_MSG="AdGuard server ($ADGUARD_IPS) is unreachable."

    local COPROC_REPLY=""
    if command -v python3 >/dev/null 2>&1 && [ -f "$PROBE_PY" ]; then
        # Parallel Python diagnose finishes in <= 5s; allow 15s read budget cleanly
        if coproc_exchange "DIAG" "$ADGUARD_IPS" 15; then
            LAST_FAULT_CLASS="${COPROC_REPLY%%|*}"
            LAST_FAULT_MSG="${COPROC_REPLY#*|}"
        fi
    fi

    ensure_run_dir
    printf "%s|%s\n" "$LAST_FAULT_CLASS" "$LAST_FAULT_MSG" > "$LAST_DIAG_FILE"
    chmod 0644 "$LAST_DIAG_FILE" 2>/dev/null || true
}

# Two-stage adaptive health verification (absorbs 50% loss & phone Wi-Fi radio sleep):
# Stage 1: 2.0s UDP probe with up to 3 wake-on-packet attempts
# Stage 2: 2 rapid confirmatory UDP probes (1.5s, 0.3s apart) -> 5 probes per cycle
verify_server_health() {
    if probe_adguard 2.0 3; then
        return 0
    fi
    local i=1
    while [ "$i" -le 2 ]; do
        IFS= read -r -t 0.3 -u 8 _ 2>/dev/null || true
        if probe_adguard 1.5 1; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

emit_fault_notification() {
    case "$LAST_FAULT_CLASS" in
        SERVER_DNS_GLITCH)
            notify_desktop_users "route" "dialog-warning-symbolic" "normal" \
                "AdGuard DNS Fault" \
                "UDP:53 error · Fallback DNS active"
            ;;
        SERVER_HALF_LOSS)
            notify_desktop_users "route" "dialog-warning-symbolic" "normal" \
                "AdGuard Link Unstable" \
                "Packet loss · Fallback DNS active"
            ;;
        CLIENT_WEAK_INTERNET)
            notify_desktop_users "route" "dialog-warning-symbolic" "normal" \
                "Weak Local Internet" \
                "High lag · Local fallback active"
            ;;
        CLIENT_OFFLINE)
            local ts_now
            ts_now=$(get_tailscale_backend_state)
            if [ "$ts_now" != "Running" ] && [ "$ts_now" != "Missing" ]; then
                # Let the dedicated polite Tailscale connect card handle this cleanly
                return 0
            fi
            notify_desktop_users "route" "network-error-symbolic" "normal" \
                "VPN / Wi-Fi Offline" \
                "No uplink · Check Wi-Fi or login"
            ;;
        *)
            notify_desktop_users "route" "network-error-symbolic" "normal" \
                "AdGuard Server Offline" \
                "Fallback DNS active · Internet OK"
            ;;
    esac
}

FAILOVER_HISTORY=()
LAST_ANOMALY_NOTIF=0
ANOMALY_WINDOW_SEC=900
ANOMALY_THRESHOLD=4
ANOMALY_COOLDOWN=1800

record_failover_anomaly() {
    local now="$1"
    local fault_class="$2"
    FAILOVER_HISTORY+=("${now}:${fault_class}")

    local -a kept=()
    local entry ts fc client_cnt=0 server_cnt=0
    for entry in "${FAILOVER_HISTORY[@]}"; do
        ts="${entry%%:*}"
        fc="${entry#*:}"
        if [ $((now - ts)) -le "$ANOMALY_WINDOW_SEC" ]; then
            kept+=("$entry")
            case "$fc" in
                CLIENT_*) client_cnt=$((client_cnt + 1)) ;;
                *) server_cnt=$((server_cnt + 1)) ;;
            esac
        fi
    done
    FAILOVER_HISTORY=("${kept[@]}")

    local total="${#FAILOVER_HISTORY[@]}"
    if [ "$total" -ge "$ANOMALY_THRESHOLD" ] && [ $((now - LAST_ANOMALY_NOTIF)) -ge "$ANOMALY_COOLDOWN" ]; then
        LAST_ANOMALY_NOTIF=$now
        local cause_hint="Mixed network instability"
        if [ "$client_cnt" -gt "$server_cnt" ]; then
            cause_hint="Repeated weak laptop Wi-Fi/internet drops ($client_cnt/$total events)"
        elif [ "$server_cnt" -gt 0 ]; then
            cause_hint="Repeated AdGuard server or DERP relay drops ($server_cnt/$total events)"
        fi
        local amsg="${total} failovers in 15m — ${cause_hint}. Run 'server logs' to inspect."
        echo "[sathwik-dnsd] 🚨 ANOMALY [FLAP_STORM]: ${amsg}"
        log_mesh_event "ANOMALY" "FLAP_STORM" "$PRIMARY_ADGUARD_IP" "0" "$amsg"
        notify_desktop_users "anomaly" "dialog-warning-symbolic" "normal" \
            "Connection Instability" \
            "$amsg"
    fi
}

CONSECUTIVE_HEALTHY=0
CONSECUTIVE_FAILURE=0
WARNED_FORCED_ON_OFFLINE=0
LAST_NOTIF_TIME=0
LAST_NOTIF_KIND=""
NOTIF_COOLDOWN=180

# Single source of truth for route notification throttling:
# - Real state transitions (recover -> failover, failover -> recover, initial) ALWAYS fire immediately
#   so Dynamic Island / GNOME never show a stale status after a fast drop or recovery.
# - Repeated same-kind alerts are throttled by NOTIF_COOLDOWN (180s).
should_notify_route() {
    local target_kind="$1"
    local now="$2"
    if [ "$LAST_NOTIF_KIND" != "$target_kind" ]; then
        return 0
    fi
    [ $((now - LAST_NOTIF_TIME)) -ge "$NOTIF_COOLDOWN" ]
}
BOOT_GRACE_SEC=25
BOOT_SILENT_NOTIFIED=0
LAST_TS_DNS_FIX_TIME=0
TS_DNS_FIX_COOLDOWN=300
CONSECUTIVE_OFF_ONLINE=0
SUGGESTED_AUTO_IN_OFF=0

suggest_auto_mode_if_allowed() {
    local verified_ip="$1"
    local verified_ms="$2"
    local now=0 runtime_dir uid snooze_file snooze_ts=0
    printf -v now '%(%s)T' -1

    for runtime_dir in /run/user/[0-9]*; do
        [ -d "$runtime_dir" ] || continue
        [ -S "${runtime_dir}/bus" ] || continue
        uid="${runtime_dir##*/}"
        [ "$uid" -ge 1000 ] 2>/dev/null || continue
        [ "$uid" -lt 65000 ] 2>/dev/null || continue
        snooze_file="${runtime_dir}/meshguard_auto_snoozed_at"
        if [ -f "$snooze_file" ]; then
            snooze_ts=0
            IFS= read -r snooze_ts < "$snooze_file" 2>/dev/null || true
            if [[ "$snooze_ts" =~ ^[0-9]+$ ]] && [ $((now - snooze_ts)) -lt "$UPDATE_REMIND_INTERVAL" ]; then
                continue
            fi
        fi
        has_notification_owner "$uid" "$runtime_dir" || continue
        notify_single_uid "$uid" "$runtime_dir" "suggest_auto" "security-high-symbolic" "normal" \
            "AdGuard Server is Online" \
            "${verified_ip} · ${verified_ms} ms · Switch to Auto?"
    done
}

heal_tailscale_dns_fight() {
    local header="$1"
    case "$header" in
        *"generated by tailscale"*)
            local now=0
            printf -v now '%(%s)T' -1
            if [ $((now - LAST_TS_DNS_FIX_TIME)) -ge "$TS_DNS_FIX_COOLDOWN" ]; then
                LAST_TS_DNS_FIX_TIME=$now
                if command -v tailscale >/dev/null 2>&1; then
                    tailscale set --accept-dns=false >/dev/null 2>&1 || true
                fi
                echo "[sathwik-dnsd] 🛡️ Detected Tailscale DNS fight (accept-dns=true); auto-disabled to stop /etc/resolv.conf overwrites."
                log_mesh_event "CONFLICT" "TAILSCALE_DNS_FIGHT" "$PRIMARY_ADGUARD_IP" "0" "Tailscale overwrote /etc/resolv.conf; auto-ran tailscale set --accept-dns=false"
            fi
            return 0
            ;;
    esac
    return 1
}

while true; do
    load_mesh_config
    CURRENT_MODE="auto"
    [ -f "$MODE_FILE" ] && IFS= read -r CURRENT_MODE < "$MODE_FILE" 2>/dev/null || true
    CURRENT_HEADER=$(get_first_line)
    CURRENT_ROUTE=""
    [ -f "$ACTIVE_ROUTE_FILE" ] && IFS= read -r CURRENT_ROUTE < "$ACTIVE_ROUTE_FILE" 2>/dev/null || true
    CURRENT_SERVER=""
    [ -f "$ACTIVE_SERVER_FILE" ] && IFS= read -r CURRENT_SERVER < "$ACTIVE_SERVER_FILE" 2>/dev/null || true

    SLEEP_SEC=3

    case "$CURRENT_MODE" in
        on)
            SLEEP_SEC=5
            CONSECUTIVE_OFF_ONLINE=0
            SUGGESTED_AUTO_IN_OFF=0
            if [ "$CURRENT_HEADER" != "$FORCED_ON_TAG" ] || [ "$CURRENT_ROUTE" != "adguard" ]; then
                write_adguard_resolv "$FORCED_ON_TAG" "FORCED ON - Strict Server Routing" "$PRIMARY_ADGUARD_IP"
                echo "[sathwik-dnsd] 🔒 Mode FORCED ON: All DNS traffic locked to $ADGUARD_IPS."
            fi
            if ! probe_adguard 2.0 2; then
                if [ "$WARNED_FORCED_ON_OFFLINE" -eq 0 ]; then
                    diagnose_adguard_fault
                    echo "[sathwik-dnsd] ⚠️ WARNING: Mode FORCED ON, fault=${LAST_FAULT_CLASS}: ${LAST_FAULT_MSG}"
                    notify_desktop_users "route" "dialog-warning-symbolic" "critical" \
                        "Forced Route Unreachable" \
                        "${LAST_FAULT_MSG}"$'\n'"Run 'server auto' to restore internet."
                    WARNED_FORCED_ON_OFFLINE=1
                fi
            else
                WARNED_FORCED_ON_OFFLINE=0
                rm -f "$LAST_DIAG_FILE" 2>/dev/null || true
            fi
            ;;
        off)
            SLEEP_SEC=6
            WARNED_FORCED_ON_OFFLINE=0
            if [ "$CURRENT_HEADER" != "$FORCED_OFF_TAG" ] || [ "$CURRENT_ROUTE" != "fallback" ]; then
                write_fallback_resolv "$FORCED_OFF_TAG" "FORCED OFF - Natural DNS"
                echo "[sathwik-dnsd] 🔓 Mode FORCED OFF: Routing via Natural / Public DNS."
            fi
            if probe_adguard 1.2 1 >/dev/null 2>&1; then
                CONSECUTIVE_OFF_ONLINE=$((CONSECUTIVE_OFF_ONLINE + 1))
                # Politely suggest switching back to Auto ONCE per FORCED OFF session after 3 clean probes (~18s)
                if [ "$CONSECUTIVE_OFF_ONLINE" -ge 3 ] && [ "$SUGGESTED_AUTO_IN_OFF" -eq 0 ]; then
                    SUGGESTED_AUTO_IN_OFF=1
                    suggest_auto_mode_if_allowed "${VERIFIED_IP:-$PRIMARY_ADGUARD_IP}" "${VERIFIED_MS:-ok}"
                    echo "[sathwik-dnsd] 💡 Server online during FORCED OFF — sent polite 'Enable Auto?' suggestion."
                fi
            else
                CONSECUTIVE_OFF_ONLINE=0
            fi
            ;;
        *)
            WARNED_FORCED_ON_OFFLINE=0
            CONSECUTIVE_OFF_ONLINE=0
            SUGGESTED_AUTO_IN_OFF=0
            if verify_server_health; then
                CONSECUTIVE_FAILURE=0
                CONSECUTIVE_HEALTHY=$((CONSECUTIVE_HEALTHY + 1))

                # Adaptive polling: back off to 6s once stable to reduce mobile server radio churn & log spam
                if [ "$CONSECUTIVE_HEALTHY" -ge 4 ]; then
                    SLEEP_SEC=6
                fi

                if [ "$CURRENT_ROUTE" != "adguard" ]; then
                    # Require 3 healthy passes when recovering from fallback so half-dead links don't flap
                    if [ -z "$CURRENT_ROUTE" ] || [ "$CONSECUTIVE_HEALTHY" -ge 3 ]; then
                        write_adguard_resolv "$ADGUARD_TAG" "AUTO - AdGuard Shield Active" "$VERIFIED_IP"
                        rm -f "$LAST_DIAG_FILE" 2>/dev/null || true
                        BOOT_SILENT_NOTIFIED=0
                        echo "[sathwik-dnsd] 🛡️ AdGuard Server ($VERIFIED_IP) verified ONLINE (${VERIFIED_MS} ms, RFC 1035 NOERROR). Switched to AdGuard DNS."
                        log_mesh_event "RECOVER" "HEALTHY" "$VERIFIED_IP" "${VERIFIED_MS:-0}" "Restored AdGuard Shield"
                        printf -v now '%(%s)T' -1
                        if should_notify_route "recover" "$now"; then
                            notify_desktop_users "route" "security-high-symbolic" "normal" \
                                "AdGuard Shield Active" \
                                "${VERIFIED_IP} · ${VERIFIED_MS} ms · Filtered"
                            LAST_NOTIF_TIME=$now
                            LAST_NOTIF_KIND="recover"
                        fi
                    fi
                elif [ -n "$CURRENT_SERVER" ] && [ "$CURRENT_SERVER" != "$VERIFIED_IP" ]; then
                    write_adguard_resolv "$ADGUARD_TAG" "AUTO - AdGuard Shield Active" "$VERIFIED_IP"
                    echo "[sathwik-dnsd] 🔄 Switched active AdGuard endpoint to $VERIFIED_IP."
                    log_mesh_event "SWITCH" "ENDPOINT_FAILOVER" "$VERIFIED_IP" "${VERIFIED_MS:-0}" "Switched active AdGuard endpoint"
                elif [ "$CURRENT_HEADER" != "$ADGUARD_TAG" ]; then
                    heal_tailscale_dns_fight "$CURRENT_HEADER" || true
                    write_adguard_resolv "$ADGUARD_TAG" "AUTO - AdGuard Shield Active" "$VERIFIED_IP"
                fi
            else
                CONSECUTIVE_HEALTHY=0
                CONSECUTIVE_FAILURE=$((CONSECUTIVE_FAILURE + 1))
                SLEEP_SEC=4

                if [ "$CURRENT_ROUTE" != "fallback" ]; then
                    if [ "$CONSECUTIVE_FAILURE" -ge 2 ]; then
                        diagnose_adguard_fault
                        write_fallback_resolv "$FALLBACK_TAG" "AUTO - Server Offline Natural Fallback"
                        echo "[sathwik-dnsd] ⚡ Failover [${LAST_FAULT_CLASS}]: ${LAST_FAULT_MSG}"
                        log_mesh_event "FAILOVER" "$LAST_FAULT_CLASS" "$PRIMARY_ADGUARD_IP" "0" "$LAST_FAULT_MSG"
                        printf -v now '%(%s)T' -1
                        record_failover_anomaly "$now" "$LAST_FAULT_CLASS"
                        if [ $((now - DAEMON_START_TIME)) -lt "$BOOT_GRACE_SEC" ]; then
                            # Suppress noisy popup while Wi-Fi & Tailscale are still connecting right after boot
                            BOOT_SILENT_NOTIFIED=1
                        elif should_notify_route "failover" "$now"; then
                            emit_fault_notification
                            LAST_NOTIF_TIME=$now
                            LAST_NOTIF_KIND="failover"
                            BOOT_SILENT_NOTIFIED=0
                        fi
                    fi
                else
                    if [ "$CURRENT_HEADER" != "$FALLBACK_TAG" ]; then
                        heal_tailscale_dns_fight "$CURRENT_HEADER" || true
                        write_fallback_resolv "$FALLBACK_TAG" "AUTO - Server Offline Natural Fallback"
                    fi
                    # If boot grace suppressed the initial alert and server stays dead past 25s, notify once cleanly
                    if [ "$BOOT_SILENT_NOTIFIED" -eq 1 ]; then
                        printf -v now '%(%s)T' -1
                        if [ $((now - DAEMON_START_TIME)) -ge "$BOOT_GRACE_SEC" ]; then
                            diagnose_adguard_fault
                            BOOT_SILENT_NOTIFIED=0
                            LAST_NOTIF_TIME=$now
                            LAST_NOTIF_KIND="failover"
                            emit_fault_notification
                        fi
                    fi
                fi
            fi
            ;;
    esac

    check_tailscale_after_boot
    check_updates_once_per_login
    IFS= read -r -t "$SLEEP_SEC" -u 8 _ 2>/dev/null || true
done
EOF_DAEMON
chmod 0755 "${DAEMON_BIN}.tmp.$$"
chown root:root "${DAEMON_BIN}.tmp.$$" 2>/dev/null || true
mv -f "${DAEMON_BIN}.tmp.$$" "$DAEMON_BIN"

# ------------------------------------------------------------------------------
# 6. WRITE THE GLOBAL CLI CONTROLLER (/usr/local/bin/server)
# ------------------------------------------------------------------------------
cat << 'EOF_CLI' > "${CLI_BIN}.tmp.$$"
#!/usr/bin/env bash
# ==============================================================================
# SATHWIK MESH CLI CONTROLLER ("server on | off | auto | status | ip | logs | login")
# - "server status" and "server logs" work cleanly unprivileged
# - State changes escalate cleanly preserving ALL arguments
# ==============================================================================

set -euo pipefail

# shellcheck disable=SC1091
source /usr/local/lib/sathwik-mesh/common.sh

ensure_run_dir
load_mesh_config

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'
BOLD='\033[1m'

CMD="${1:-status}"

require_root_for_action() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        exec sudo -- "$0" "$@"
    fi
}

open_browser_portal() {
    local url="$1"
    echo -e "\n${YELLOW}${BOLD}🌐 Tailscale Authentication Required!${NC}"
    echo -e "Login Portal URL: ${CYAN}${BOLD}${url}${NC}"

    if [ -n "${SUDO_USER:-}" ] && command -v xdg-open >/dev/null 2>&1; then
        local uid
        uid=$(id -u "$SUDO_USER")
        echo -e "${CYAN}↗ Opening Tailscale login portal in your browser...${NC}"
        sudo -u "$SUDO_USER" \
            DISPLAY="${DISPLAY:-:0}" \
            WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
            xdg-open "$url" >/dev/null 2>&1 || true
    fi
}

live_dns_verify() {
    if command -v python3 >/dev/null 2>&1 && [ -f "$PROBE_PY" ]; then
        python3 "$PROBE_PY" --once "$ADGUARD_IPS" 2.0 3
        return $?
    fi
    return 1
}

perform_doctor() {
    echo -e "\n${BOLD}🩺 SATHWIK SERVER MESH — FAULT DIAGNOSTIC (v${MESHGUARD_VERSION})${NC}"
    echo -e "${BOLD}Target Endpoint(s):${NC} $ADGUARD_IPS"
    mesh_step_pill "cli" "security" "probe" "normal" "" "Doctor" "Probing ${PRIMARY_ADGUARD_IP}"
    local diag_out d_class d_msg
    diag_out=$(python3 "$PROBE_PY" --diagnose "$ADGUARD_IPS" 2>/dev/null || true)
    d_class="${diag_out%%|*}"
    d_msg="${diag_out#*|}"
    local diag_ms=""
    diag_ms=$(printf "%s" "$d_msg" | sed -n 's/.*(\([0-9-]*ms\)).*/\1/p')
    case "$d_class" in
        HEALTHY)
            echo -e "${BOLD}Verdict:${NC}            ${GREEN}✓ HEALTHY${NC}"
            echo -e "${BOLD}Details:${NC}            ${d_msg}"
            mesh_step_pill "cli" "security" "ok" "normal" "on" "Healthy" "${diag_ms:-4/4 probes OK}"
            return 0
            ;;
        SERVER_HALF_LOSS)
            echo -e "${BOLD}Verdict:${NC}            ${YELLOW}⚠️ SERVER_HALF_LOSS (Extreme Jitter / Partial Replies)${NC}"
            echo -e "${BOLD}Details:${NC}            ${d_msg}"
            echo -e "${YELLOW}Advice: Server connection is half-alive / lossy. If frequent, contact developer Sathwik.${NC}"
            mesh_step_pill "cli" "network.error" "warn" "normal" "off" "Link Unstable" "Packet loss detected"
            return 1
            ;;
        SERVER_DNS_GLITCH)
            echo -e "${BOLD}Verdict:${NC}            ${RED}⚠️ SERVER_DNS_GLITCH (Server Bug / App Fault)${NC}"
            echo -e "${BOLD}Details:${NC}            ${d_msg}"
            echo -e "${YELLOW}Advice: Server node IS reachable on the network, but AdGuard/DNS failed — contact developer Sathwik!${NC}"
            mesh_step_pill "cli" "network.error" "warn" "normal" "off" "DNS Fault" "UDP:53 error"
            return 1
            ;;
        CLIENT_WEAK_INTERNET)
            echo -e "${BOLD}Verdict:${NC}            ${YELLOW}📶 CLIENT_WEAK_INTERNET (Your Laptop Wi-Fi / ISP Is Weak)${NC}"
            echo -e "${BOLD}Details:${NC}            ${d_msg}"
            echo -e "${YELLOW}Advice: Your own internet/Wi-Fi is dropping or lagging, causing Tailscale timeouts.${NC}"
            mesh_step_pill "cli" "network.error" "warn" "normal" "off" "Weak Wi-Fi" "High latency"
            return 1
            ;;
        CLIENT_OFFLINE)
            echo -e "${BOLD}Verdict:${NC}            ${YELLOW}🔌 CLIENT_OFFLINE (Laptop Side)${NC}"
            echo -e "${BOLD}Details:${NC}            ${d_msg}"
            echo -e "${YELLOW}Advice: Check your Wi-Fi connection or run 'sudo server login'.${NC}"
            mesh_step_pill "cli" "network.error" "vpn_off" "normal" "off" "VPN / Wi-Fi Off" "Check connection"
            return 1
            ;;
        *)
            echo -e "${BOLD}Verdict:${NC}            ${RED}✗ SERVER_OFFLINE (Server Truly Unreachable)${NC}"
            echo -e "${BOLD}Details:${NC}            ${d_msg:-AdGuard server did not respond on Tailscale or port 53.}"
            echo -e "${YELLOW}Advice: AdGuard server is offline/rebooting or disconnected from Tailscale DERP.${NC}"
            mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Server Offline" "Unreachable"
            return 1
            ;;
    esac
}

_TS_LOGIN_LOG=""
cleanup_ts_log() {
    rm -f -- "${_TS_LOGIN_LOG:-}" 2>/dev/null || true
}

ensure_tailscale_authenticated() {
    local force_reauth="${1:-0}"
    systemctl enable --now tailscaled.service >/dev/null 2>&1 || true

    local ts_ip
    ts_ip=$(tailscale ip -4 2>/dev/null || true)

    if [ -z "$ts_ip" ] || [ "$force_reauth" -eq 1 ]; then
        if [ "$force_reauth" -eq 1 ]; then
            echo -e "${YELLOW}🔄 Switching / re-authenticating Tailscale account...${NC}"
        else
            echo -e "${YELLOW}⚠️ Tailscale is logged out. Starting interactive browser login...${NC}"
        fi
        ensure_run_dir
        umask 077
        _TS_LOGIN_LOG=$(mktemp "$RUN_DIR/ts_login.XXXXXXXXXX")
        trap cleanup_ts_log EXIT INT TERM

        if [ "$force_reauth" -eq 1 ]; then
            tailscale up --force-reauth --accept-dns=false --qr >"$_TS_LOGIN_LOG" 2>&1 &
        else
            tailscale up --accept-dns=false --qr >"$_TS_LOGIN_LOG" 2>&1 &
        fi
        local pid=$!
        local opened=0

        while kill -0 "$pid" 2>/dev/null; do
            if [ "$opened" -eq 0 ] && [ -f "$_TS_LOGIN_LOG" ]; then
                local url
                url=$(grep -Eo 'https://login\.tailscale\.com/a/[a-zA-Z0-9]+' "$_TS_LOGIN_LOG" | head -n 1 || true)
                if [ -n "$url" ]; then
                    cat "$_TS_LOGIN_LOG"
                    open_browser_portal "$url"
                    echo -e "${YELLOW}⏳ Waiting for you to complete login in the browser...${NC}"
                    opened=1
                fi
            fi
            sleep 1
        done
        wait "$pid" || true
        cleanup_ts_log
        trap - EXIT INT TERM
    else
        tailscale set --accept-dns=false 2>/dev/null || tailscale up --accept-dns=false >/dev/null 2>&1 || true
    fi

    ts_ip=$(tailscale ip -4 2>/dev/null || true)
    if [ -z "$ts_ip" ]; then
        echo -e "${RED}❌ Tailscale login did not complete. Run 'server login' when ready.${NC}"
        return 1
    fi

    local ts_status_out ip
    local -a ips_arr=()
    ts_status_out=$(tailscale status 2>/dev/null || true)
    IFS=',' read -ra ips_arr <<< "$ADGUARD_IPS"
    for ip in "${ips_arr[@]}"; do
        [ -z "$ip" ] && continue
        if printf "%s\n" "$ts_status_out" | grep -qE "(^|[[:space:]])${ip//./\\.}([[:space:]]|$)"; then
            echo -e "${GREEN}✓ Mesh Verified: AdBlock Server ($ip) is present in your Tailscale mesh.${NC}"
        else
            echo -e "${YELLOW}⚠️ Warning: Server ($ip) is NOT visible in your Tailscale mesh peers!${NC}"
            echo -e "${YELLOW}   Share the $ip node with your Tailscale account or run 'server ip <ip>'.${NC}"
        fi
    done
}

signal_daemon() {
    systemctl start "$SERVICE_NAME" 2>/dev/null || true
    if [ -p "$FIFO_FILE" ]; then
        printf "WAKE\n" > "$FIFO_FILE" 2>/dev/null || true
    fi
}

set_mode() {
    local target_mode="$1"
    mesh_step_pill "cli" "security" "sync" "normal" "" "Switching" "Mode → ${target_mode^^}"
    install -d -m 0755 -o root -g root "$STATE_DIR"
    printf "%s\n" "$target_mode" > "$MODE_FILE"
    chmod 0644 "$MODE_FILE"
    case "$target_mode" in
        on)
            write_adguard_resolv "$FORCED_ON_TAG" "FORCED ON - Strict Server Routing" "$PRIMARY_ADGUARD_IP"
            mesh_step_pill "cli" "security" "shield" "normal" "on" "Mode ON" "${PRIMARY_ADGUARD_IP}"
            ;;
        off)
            write_fallback_resolv "$FORCED_OFF_TAG" "FORCED OFF - Natural DNS"
            mesh_step_pill "cli" "security" "ok" "normal" "on" "Mode OFF" "Natural DNS"
            ;;
        auto)
            local probe_res chosen_ip chosen_ms=""
            if probe_res=$(live_dns_verify 2>/dev/null); then
                chosen_ip=$(printf "%s" "$probe_res" | sed -n 's/.*via \([0-9.]*\),.*/\1/p')
                chosen_ms=$(printf "%s" "$probe_res" | sed -n 's/.*(\([0-9]*\) ms.*/\1/p')
                write_adguard_resolv "$ADGUARD_TAG" "AUTO - AdGuard Shield Active" "${chosen_ip:-$PRIMARY_ADGUARD_IP}"
                mesh_step_pill "cli" "security" "shield" "normal" "on" "Mode AUTO" "${chosen_ms:+${chosen_ms} ms · }${chosen_ip:-$PRIMARY_ADGUARD_IP}"
            else
                write_fallback_resolv "$FALLBACK_TAG" "AUTO - Server Offline Natural Fallback"
                mesh_step_pill "cli" "network.error" "warn" "normal" "off" "Mode AUTO" "Fallback DNS"
            fi
            ;;
    esac
    signal_daemon
}

restore_original_resolver() {
    echo -e "${CYAN}🔄 Restoring original system DNS configuration...${NC}"
    rm -f "$NM_CONF_FILE"

    if command -v chattr >/dev/null 2>&1 && [ -e "$RESOLV_FILE" ] && [ ! -L "$RESOLV_FILE" ]; then
        chattr -i "$RESOLV_FILE" 2>/dev/null || true
    fi

    local orig_type="none"
    [ -f "$BACKUP_DIR/resolv_type" ] && IFS= read -r orig_type < "$BACKUP_DIR/resolv_type" 2>/dev/null || true

    if [ "$orig_type" = "symlink" ] && [ -f "$BACKUP_DIR/symlink_target" ]; then
        local target=""
        IFS= read -r target < "$BACKUP_DIR/symlink_target" 2>/dev/null || true
        if [ -n "$target" ]; then
            rm -f "$RESOLV_FILE"
            ln -snf "$target" "$RESOLV_FILE"
            echo -e "${GREEN}✓ Restored original symlink: /etc/resolv.conf -> $target${NC}"
        fi
    elif [ "$orig_type" = "file" ] && [ -f "$BACKUP_DIR/resolv.conf.orig" ]; then
        rm -f "$RESOLV_FILE"
        cp -pf "$BACKUP_DIR/resolv.conf.orig" "$RESOLV_FILE"
        echo -e "${GREEN}✓ Restored original /etc/resolv.conf file.${NC}"
    elif [ -f "$NM_RESOLV" ]; then
        cp -f "$NM_RESOLV" "$RESOLV_FILE"
    fi

    if [ -f "$BACKUP_DIR/systemd_resolved_state" ] && grep -q "^active$" "$BACKUP_DIR/systemd_resolved_state"; then
        systemctl restart systemd-resolved.service 2>/dev/null || true
    fi
    if [ -f "$BACKUP_DIR/networkmanager_state" ] && grep -q "^active$" "$BACKUP_DIR/networkmanager_state"; then
        systemctl reload NetworkManager.service 2>/dev/null || true
    fi
}

show_status() {
    local mode="auto"
    local route="unknown"
    local active_srv="$PRIMARY_ADGUARD_IP"
    local last_probe="unknown"
    [ -f "$MODE_FILE" ] && IFS= read -r mode < "$MODE_FILE" 2>/dev/null || true
    [ -f "$ACTIVE_ROUTE_FILE" ] && IFS= read -r route < "$ACTIVE_ROUTE_FILE" 2>/dev/null || true
    [ -f "$ACTIVE_SERVER_FILE" ] && IFS= read -r active_srv < "$ACTIVE_SERVER_FILE" 2>/dev/null || true
    [ -f "$LAST_STATUS_FILE" ] && IFS= read -r last_probe < "$LAST_STATUS_FILE" 2>/dev/null || true

    if [ "$route" = "unknown" ] && [ -f "$RESOLV_FILE" ]; then
        local first_line
        IFS= read -r first_line < "$RESOLV_FILE" 2>/dev/null || true
        case "$first_line" in
            *"ADGUARD-STRICT"*|*"FORCED-ON"*) route="adguard" ;;
            *"NATURAL-FALLBACK"*|*"FORCED-OFF"*) route="fallback" ;;
        esac
    fi

    local svc_state="inactive"
    svc_state=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo "inactive")

    local avail_ver=""
    [ -f "$AVAILABLE_UPDATE_FILE" ] && IFS= read -r avail_ver < "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true

    local ts_ip ts_status_out=""
    ts_ip=$(tailscale ip -4 2>/dev/null || echo "")

    echo -e "\n${CYAN}╭─ ${BOLD}SATHWIK SERVER MESH${NC}${CYAN} ────────────────────────── ${BOLD}v${MESHGUARD_VERSION}${NC}${CYAN} ─╮${NC}"

    if [ -n "$avail_ver" ] && version_gt "$avail_ver" "$MESHGUARD_VERSION"; then
        echo -e "  ${BOLD}Update Status${NC}     ${YELLOW}▲ v${MESHGUARD_VERSION} -> v${avail_ver} available${NC} (Run: ${CYAN}sudo server update${NC})"
    fi

    if [ "$svc_state" = "active" ]; then
        echo -e "  ${BOLD}Daemon Service${NC}    ${GREEN}● Running${NC} ($SERVICE_NAME)"
    else
        echo -e "  ${BOLD}Daemon Service${NC}    ${RED}○ $svc_state${NC} (Run: ${CYAN}sudo server auto${NC})"
    fi

    if [ -n "$ts_ip" ]; then
        echo -e "  ${BOLD}Tailscale Mesh${NC}    ${GREEN}● Connected${NC} ($ts_ip)"
        ts_status_out=$(tailscale status 2>/dev/null || true)
        local ip peer_summary=""
        local -a ips_arr=()
        IFS=',' read -ra ips_arr <<< "$ADGUARD_IPS"
        for ip in "${ips_arr[@]}"; do
            [ -z "$ip" ] && continue
            if printf "%s\n" "$ts_status_out" | grep -qE "(^|[[:space:]])${ip//./\\.}([[:space:]]|$)"; then
                peer_summary="${peer_summary}${GREEN}● ${ip}${NC}  "
            else
                peer_summary="${peer_summary}${RED}○ ${ip} (missing)${NC}  "
            fi
        done
        echo -e "  ${BOLD}AdGuard Targets${NC}   ${peer_summary}"
    else
        echo -e "  ${BOLD}Tailscale Mesh${NC}    ${RED}○ Disconnected${NC} (Run: ${CYAN}server login${NC})"
    fi

    case "$mode" in
        on)
            echo -e "  ${BOLD}Operating Mode${NC}    ${CYAN}◈ FORCED ON${NC} (Locked to $PRIMARY_ADGUARD_IP)"
            ;;
        off)
            echo -e "  ${BOLD}Operating Mode${NC}    ${YELLOW}◈ FORCED OFF${NC} (Bypassing server -> Natural DNS)"
            ;;
        *)
            echo -e "  ${BOLD}Operating Mode${NC}    ${GREEN}◈ AUTO FAILOVER${NC} (Targets: $ADGUARD_IPS)"
            ;;
    esac

    echo -ne "  ${BOLD}RFC 1035 Probe${NC}    "
    mesh_step_pill "cli" "security" "probe" "normal" "" "Status" "Probing ${PRIMARY_ADGUARD_IP}"
    local probe_out last_diag="" probe_ok=0 probe_ms=""
    [ -f "$LAST_DIAG_FILE" ] && IFS= read -r last_diag < "$LAST_DIAG_FILE" 2>/dev/null || true
    if probe_out=$(live_dns_verify 2>/dev/null); then
        probe_ok=1
        probe_ms=$(printf "%s" "$probe_out" | sed -n 's/.*(\([0-9]*\) ms.*/\1/p')
        echo -e "${GREEN}● ${probe_out}${NC}"
    else
        echo -e "${RED}○ ${probe_out:-OFFLINE}${NC} (Daemon: ${last_probe})"
        if [ -n "$last_diag" ]; then
            echo -e "  ${BOLD}Fault Diagnosis${NC}   ${YELLOW}[${last_diag%%|*}] ${last_diag#*|}${NC}"
        fi
    fi

    if [ "$route" = "adguard" ]; then
        echo -e "  ${BOLD}Active DNS Route${NC}  ${GREEN}◆ AdGuard Server${NC} ($active_srv)"
    elif [ "$route" = "fallback" ]; then
        echo -e "  ${BOLD}Active DNS Route${NC}  ${YELLOW}◆ Natural Router / Public DNS${NC}"
    else
        echo -e "  ${BOLD}Active DNS Route${NC}  ${CYAN}◆ Standard System DNS${NC}"
    fi

    if [ "$svc_state" != "active" ]; then
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Daemon ${svc_state^}" "Run sudo server auto"
    elif [ "$probe_ok" -eq 1 ] && [ "$route" = "adguard" ]; then
        mesh_step_pill "cli" "security" "shield" "normal" "on" "Shield Active" "${probe_ms:+${probe_ms} ms · }${active_srv}"
    elif [ "$probe_ok" -eq 1 ]; then
        mesh_step_pill "cli" "security" "ok" "normal" "on" "Server Online" "${probe_ms:-ok} ms · ${mode^^}"
    else
        mesh_step_pill "cli" "network.error" "warn" "normal" "off" "Fallback DNS" "AdGuard offline"
    fi

    echo -e "  ${BOLD}Active Resolver${NC}   (${RESOLV_FILE})"
    sed 's/^/    │ /' "$RESOLV_FILE" 2>/dev/null || true
    echo -e "${CYAN}╰────────────────────────────────────────────────────────╯${NC}"
    echo -e "  ${BOLD}Commands:${NC} ${CYAN}server on${NC} · ${CYAN}server off${NC} · ${CYAN}server auto${NC} · ${CYAN}server status${NC} · ${CYAN}server doctor${NC}"
    echo -e "            ${CYAN}server ip <ip>${NC} · ${CYAN}server update${NC} · ${CYAN}server verify${NC} · ${CYAN}server logs${NC} · ${CYAN}server login${NC}\n"
}

perform_check_update() {
    echo -e "${CYAN}🔎 Checking pinned origin (${UPDATE_REPO_BASE})...${NC}"
    mesh_step_pill "cli" "security" "sync" "normal" "" "Updates" "Checking GitHub"
    local remote_ver
    if ! remote_ver=$(fetch_remote_version); then
        echo -e "${RED}❌ Could not fetch remote VERSION over TLS 1.2 from GitHub.${NC}"
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Update Check Failed" "GitHub unreachable"
        return 1
    fi
    if version_gt "$remote_ver" "$MESHGUARD_VERSION"; then
        echo -e "${YELLOW}⬆️ Update available: v${MESHGUARD_VERSION} -> v${remote_ver}${NC}"
        echo -e "Run ${CYAN}sudo server update${NC} to download, verify SHA-256, and upgrade safely."
        mesh_step_pill "cli" "security" "update" "normal" "on" "Update Ready" "v${MESHGUARD_VERSION} → v${remote_ver}"
        if [ "${EUID:-$(id -u)}" -eq 0 ]; then
            ensure_run_dir
            printf "%s\n" "$remote_ver" > "$AVAILABLE_UPDATE_FILE"
            chmod 0644 "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
        fi
        return 0
    else
        echo -e "${GREEN}✓ You are on the latest MESHGUARD version (v${MESHGUARD_VERSION}).${NC}"
        mesh_step_pill "cli" "security" "ok" "normal" "on" "Up to Date" "v${MESHGUARD_VERSION}"
        if [ "${EUID:-$(id -u)}" -eq 0 ]; then
            rm -f "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
        fi
        return 0
    fi
}

perform_verify_integrity() {
    echo -e "${BOLD}🔐 MESHGUARD Local File Integrity Check (v${MESHGUARD_VERSION})${NC}"
    if [ ! -f "$INSTALLED_MANIFEST" ]; then
        echo -e "${YELLOW}⚠️ Integrity manifest not found ($INSTALLED_MANIFEST). Re-run 'sudo server update --force' or 'sudo ./block.sh'.${NC}"
        mesh_step_pill "cli" "network.error" "warn" "normal" "off" "Manifest Missing" "Run sudo server update"
        return 1
    fi
    local rc=0 f owner total_cnt=0 passed_cnt=0 idx=0 line exp_h f_path act_h base_name
    total_cnt=$(grep -cve '^[[:space:]]*$' "$INSTALLED_MANIFEST" 2>/dev/null || echo "0")
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        idx=$((idx + 1))
        exp_h="${line%% *}"
        f_path="${line#*  }"
        base_name="${f_path##*/}"
        mesh_step_pill "cli" "security" "sync" "normal" "" "Verify ${idx}/${total_cnt}" "$base_name"
        if [ -r "$f_path" ]; then
            act_h=$(sha256sum "$f_path" 2>/dev/null | awk '{print $1}')
            if [ "$act_h" = "$exp_h" ]; then
                echo "$f_path: OK"
                passed_cnt=$((passed_cnt + 1))
            else
                echo "$f_path: FAILED"
                rc=1
            fi
        else
            echo "$f_path: FAILED (unreadable)"
            rc=1
        fi
    done < "$INSTALLED_MANIFEST"

    if [ "$rc" -eq 0 ]; then
        echo -e "${GREEN}✓ SHA-256 digests verified cleanly against install manifest (${passed_cnt}/${total_cnt}).${NC}"
    else
        echo -e "${RED}❌ SHA-256 verification FAILED (${passed_cnt}/${total_cnt} OK)! Local files were modified.${NC}"
    fi

    mesh_step_pill "cli" "security" "sync" "normal" "" "Ownership" "Checking root:root"
    for f in "$INSTALL_DIR/common.sh" "$INSTALL_DIR/dns_probe.py" "$INSTALL_DIR/meshguard-update.svg" "$INSTALL_DIR/notify_action.sh" "$INSTALL_DIR/sathwik-dnsd" "/usr/local/bin/server"; do
        owner=$(stat -c '%u:%g' "$f" 2>/dev/null || echo "unknown")
        if [ "$owner" != "0:0" ]; then
            echo -e "${RED}❌ Unsafe file ownership on $f ($owner != 0:0 root:root)${NC}"
            rc=1
        fi
    done
    if [ "$rc" -eq 0 ]; then
        echo -e "${GREEN}✓ Root ownership (root:root) verified across all binaries.${NC}"
        mesh_step_pill "cli" "security" "ok" "normal" "on" "Integrity OK" "${passed_cnt}/${total_cnt} · root:root"
    else
        mesh_live_notify "verify" "network.error" "offline" "critical" 100 0 \
            "Integrity Failed" "${passed_cnt}/${total_cnt} hashes OK" 6500
    fi
    return "$rc"
}

perform_secure_update() {
    local force_flag="${1:-}"
    echo -e "${CYAN}[1/4] Checking pinned origin (${UPDATE_REPO_BASE})...${NC}"
    mesh_step_pill "cli" "security" "sync" "normal" "" "Update 1/4" "Checking origin"
    local remote_ver
    if ! remote_ver=$(fetch_remote_version); then
        echo -e "${RED}❌ Failed to verify GitHub VERSION file over TLS 1.2 (zero redirects allowed).${NC}"
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Update Failed" "GitHub unreachable"
        exit 1
    fi

    if [ "$force_flag" != "--force" ] && ! version_gt "$remote_ver" "$MESHGUARD_VERSION"; then
        echo -e "${GREEN}✓ Already running latest MESHGUARD (v${MESHGUARD_VERSION}). Pass --force to reinstall.${NC}"
        mesh_step_pill "cli" "security" "ok" "normal" "on" "Up to Date" "v${MESHGUARD_VERSION}"
        rm -f "$AVAILABLE_UPDATE_FILE" 2>/dev/null || true
        exit 0
    fi

    echo -e "${CYAN}[2/4] Downloading release v${remote_ver} & SHA-256 manifest...${NC}"
    mesh_step_pill "cli" "security" "sync" "normal" "" "Update 2/4" "Downloading v${remote_ver}"
    ensure_run_dir
    umask 077
    local tmp_sha tmp_script
    tmp_sha=$(mktemp "$RUN_DIR/block.sha256.XXXXXXXXXX")
    tmp_script=$(mktemp "$RUN_DIR/block.sh.XXXXXXXXXX")

    if ! curl -fsSL --proto '=https' --tlsv1.2 --max-redirs 0 --connect-timeout 5 --max-time 20 \
        "${UPDATE_REPO_BASE}/block.sh.sha256" -o "$tmp_sha"; then
        rm -f -- "$tmp_sha" "$tmp_script"
        echo -e "${RED}❌ Failed to fetch block.sh.sha256 from GitHub. Update aborted.${NC}"
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Update Aborted" "Manifest fetch failed"
        exit 1
    fi

    local expected_hash actual_hash
    expected_hash=$(awk '/^[0-9a-f]{64}[[:space:]]+(\*?block\.sh)$/{print $1; exit}' "$tmp_sha" || true)
    rm -f -- "$tmp_sha"
    if [ -z "$expected_hash" ]; then
        rm -f -- "$tmp_script"
        echo -e "${RED}❌ Invalid block.sh.sha256 manifest format from upstream. Update aborted.${NC}"
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Update Aborted" "Invalid manifest"
        exit 1
    fi

    if ! curl -fsSL --proto '=https' --tlsv1.2 --max-redirs 0 --connect-timeout 5 --max-time 30 \
        "${UPDATE_REPO_BASE}/block.sh" -o "$tmp_script"; then
        rm -f -- "$tmp_script"
        echo -e "${RED}❌ Failed to download block.sh from GitHub. Update aborted.${NC}"
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Update Aborted" "Download failed"
        exit 1
    fi

    echo -e "${CYAN}[3/4] Verifying SHA-256 checksum & bash syntax...${NC}"
    mesh_step_pill "cli" "security" "sync" "normal" "" "Update 3/4" "Verifying SHA-256"
    actual_hash=$(sha256sum "$tmp_script" | awk '{print $1}')
    if [ "$actual_hash" != "$expected_hash" ]; then
        rm -f -- "$tmp_script"
        echo -e "${RED}❌ SECURITY ALERT: SHA-256 checksum mismatch!${NC}"
        echo -e "   Expected: $expected_hash"
        echo -e "   Actual:   $actual_hash"
        echo -e "${RED}   Update aborted — installer may be corrupted or tampered.${NC}"
        mesh_live_notify "verify" "network.error" "offline" "critical" 100 0 \
            "SHA-256 Mismatch" "Update blocked for safety" 7000
        exit 1
    fi
    echo -e "${GREEN}✓ Cryptographic SHA-256 verification passed ($actual_hash).${NC}"

    if ! bash -n "$tmp_script"; then
        rm -f -- "$tmp_script"
        echo -e "${RED}❌ Downloaded installer failed bash syntax check. Update aborted.${NC}"
        mesh_step_pill "cli" "network.error" "offline" "normal" "off" "Syntax Failed" "Update aborted"
        exit 1
    fi
    chmod 0700 "$tmp_script"
    rm -f "$AVAILABLE_UPDATE_FILE" "${RUN_DIR}/update_notified_"* 2>/dev/null || true

    echo -e "${CYAN}[4/4] Applying verified v${remote_ver} upgrade (preserving IP, mode & Tailscale login)...${NC}"
    mesh_step_pill "cli" "security" "ok" "normal" "on" "Update 4/4" "Installing v${remote_ver}"
    exec bash -c 'rc=0; bash "$1" || rc=$?; rm -f -- "$1"; exit "$rc"' _ "$tmp_script"
}

perform_logs() {
    local subflag="${1:-}"
    if [ "$subflag" = "--raw" ] || [ "$subflag" = "-r" ]; then
        journalctl -u "$SERVICE_NAME" -n 60 --no-pager
        return 0
    fi

    echo -e "\n${BOLD}📜 SATHWIK SERVER MESH — EVENT & ANOMALY LOGS (v${MESHGUARD_VERSION})${NC}"
    if [ -f "$EVENTS_LOG_FILE" ] && [ -s "$EVENTS_LOG_FILE" ]; then
        local c_srv c_weak c_half c_glitch c_client_off c_rec c_anom
        c_srv=$(grep -c "| FAILOVER | SERVER_OFFLINE |" "$EVENTS_LOG_FILE" 2>/dev/null || true)
        c_weak=$(grep -c "| FAILOVER | CLIENT_WEAK_INTERNET |" "$EVENTS_LOG_FILE" 2>/dev/null || true)
        c_half=$(grep -c "| FAILOVER | SERVER_HALF_LOSS |" "$EVENTS_LOG_FILE" 2>/dev/null || true)
        c_glitch=$(grep -c "| FAILOVER | SERVER_DNS_GLITCH |" "$EVENTS_LOG_FILE" 2>/dev/null || true)
        c_client_off=$(grep -c "| FAILOVER | CLIENT_OFFLINE |" "$EVENTS_LOG_FILE" 2>/dev/null || true)
        c_rec=$(grep -c "| RECOVER |" "$EVENTS_LOG_FILE" 2>/dev/null || true)
        c_anom=$(grep -c "| ANOMALY |" "$EVENTS_LOG_FILE" 2>/dev/null || true)

        echo -e "${BOLD}Lifetime Summary:${NC}   ${RED}Server Offline=${c_srv}${NC} | ${YELLOW}Weak Client Net=${c_weak}${NC} | ${YELLOW}Half-Loss=${c_half}${NC} | ${RED}DNS Glitch=${c_glitch}${NC} | ${CYAN}VPN Off=${c_client_off}${NC} | ${GREEN}Recoveries=${c_rec}${NC} | ${RED}Anomalies=${c_anom}${NC}"
        echo -e "\n${BOLD}Recent Structured Events ($EVENTS_LOG_FILE):${NC}"
        tail -n 20 "$EVENTS_LOG_FILE" | sed 's/^/  /'
    else
        echo -e "${YELLOW}No failover/anomaly events recorded in $EVENTS_LOG_FILE yet (connection stable!).${NC}"
    fi

    echo -e "\n${BOLD}Recent Systemd Journal (use 'server logs --raw' for 60 lines):${NC}"
    journalctl -u "$SERVICE_NAME" -n 10 --no-pager | sed 's/^/  /'
    echo ""
}

case "$CMD" in
    status|--status)
        show_status
        ;;
    doctor|--doctor|diagnose|--diagnose)
        perform_doctor
        ;;
    logs|--logs)
        perform_logs "${2:-}"
        ;;
    check-update|--check-update)
        perform_check_update
        ;;
    verify|--verify)
        perform_verify_integrity
        ;;
    update|--update)
        require_root_for_action "$@"
        perform_secure_update "${2:-}"
        ;;
    ip|--ip)
        require_root_for_action "$@"
        shift || true
        if [ $# -eq 0 ]; then
            echo -e "${BOLD}Configured AdGuard IP(s):${NC} ${CYAN}$ADGUARD_IPS${NC}"
            echo "Usage: server ip <primary_tailscale_ip> [secondary_tailscale_ip]"
            exit 1
        fi
        raw_ips="$*"
        raw_ips="${raw_ips// /,}"
        clean_ips=""
        _ip_toks=()
        IFS=',' read -ra _ip_toks <<< "$raw_ips"
        for tok in "${_ip_toks[@]}"; do
            [ -z "$tok" ] && continue
            if ! validate_ipv4 "$tok"; then
                echo -e "${RED}❌ Invalid IPv4 address: '$tok'${NC}"
                exit 1
            fi
            clean_ips="${clean_ips:+${clean_ips},}${tok}"
        done
        if [ -z "$clean_ips" ]; then
            echo -e "${RED}❌ No valid IP provided.${NC}"
            exit 1
        fi
        install -d -m 0755 -o root -g root "$STATE_DIR"
        printf "%s\n" "$clean_ips" > "$SERVER_IP_FILE"
        chmod 0644 "$SERVER_IP_FILE"
        load_mesh_config
        echo -e "${GREEN}✓ Target AdGuard endpoint(s) updated to:${NC} ${BOLD}$ADGUARD_IPS${NC}"
        cur_mode="auto"
        [ -f "$MODE_FILE" ] && IFS= read -r cur_mode < "$MODE_FILE" 2>/dev/null || true
        set_mode "$cur_mode"
        MESHGUARD_NO_NOTIFY=1 show_status
        ;;
    on|--on)
        require_root_for_action "$@"
        ensure_tailscale_authenticated || true
        set_mode "on"
        echo -e "${GREEN}${BOLD}🔒 [SERVER ON]${NC} Forced DNS traffic through ${BOLD}$ADGUARD_IPS${NC}."
        MESHGUARD_NO_NOTIFY=1 show_status
        ;;
    off|--off)
        require_root_for_action "$@"
        set_mode "off"
        echo -e "${YELLOW}${BOLD}🔓 [SERVER OFF]${NC} Switched to natural DNS (bypassing AdGuard server)."
        MESHGUARD_NO_NOTIFY=1 show_status
        ;;
    auto|--auto)
        require_root_for_action "$@"
        ensure_tailscale_authenticated || true
        set_mode "auto"
        echo -e "${GREEN}${BOLD}🤖 [SERVER AUTO]${NC} Real-time adaptive DNS failover enabled!"
        MESHGUARD_NO_NOTIFY=1 show_status
        ;;
    login|--login)
        require_root_for_action "$@"
        case "${2:-}" in
            --switch|--reauth|switch)
                ensure_tailscale_authenticated 1
                ;;
            *)
                ensure_tailscale_authenticated 0
                ;;
        esac
        signal_daemon
        show_status
        ;;
    uninstall|--uninstall)
        require_root_for_action "$@"
        echo -e "${YELLOW}🗑️ Uninstalling Sathwik Server Mesh...${NC}"
        systemctl disable --now "$SERVICE_NAME" 2>/dev/null || true
        rm -f "/etc/systemd/system/$SERVICE_NAME"
        systemctl daemon-reload
        restore_original_resolver
        rm -rf "$INSTALL_DIR" "$STATE_DIR" "$RUN_DIR"
        rm -f "$CLI_BIN"
        echo -e "${GREEN}✓ Uninstalled cleanly and restored original resolver state.${NC}"
        ;;
    *)
        echo -e "${BOLD}Sathwik Server Mesh CLI (v${MESHGUARD_VERSION})${NC}"
        echo "Usage:"
        echo "  server status             Show live mesh, version & RFC 1035 DNS status"
        echo "  server doctor             Diagnose Server Offline vs DNS Bug vs Client Wi-Fi"
        echo "  server on                 Force all DNS queries via $ADGUARD_IPS"
        echo "  server off                Bypass AdGuard server and use router/public DNS"
        echo "  server auto               Real-time adaptive failover (Default)"
        echo "  server ip <ip> [ip2]      Update primary (and optional backup) AdGuard IP"
        echo "  server check-update       Check pinned GitHub repo for newer version"
        echo "  server update [--force]   SHA-256 verified secure upgrade from GitHub"
        echo "  server verify             Verify local binaries against root SHA-256 manifest"
        echo "  server logs               Inspect recent daemon logs"
        echo "  server login [--switch]   Authenticate or switch Tailscale account"
        echo "  server uninstall          Remove daemon & restore original system DNS"
        exit 1
        ;;
esac
EOF_CLI
chmod 0755 "${CLI_BIN}.tmp.$$"
chown root:root "${CLI_BIN}.tmp.$$" 2>/dev/null || true
mv -f "${CLI_BIN}.tmp.$$" "$CLI_BIN"

sha256sum "$COMMON_LIB" "$PROBE_PY" "$UPDATE_ICON_SVG" "$NOTIFY_ACTION_BIN" "$DAEMON_BIN" "$CLI_BIN" > "$INSTALLED_MANIFEST"
chmod 0644 "$INSTALLED_MANIFEST"
chown root:root "$INSTALLED_MANIFEST" 2>/dev/null || true
rm -f "$RUN_DIR/available_update" "$RUN_DIR/update_notified_"* "$RUN_DIR/last_fault_diag" 2>/dev/null || true

# ------------------------------------------------------------------------------
# 7. CONFIGURE NETWORKMANAGER & SYSTEMD SERVICE UNIT
# ------------------------------------------------------------------------------
snapshot_original_resolver

if [ -d "/etc/NetworkManager" ]; then
    mkdir -p /etc/NetworkManager/conf.d
    cat << 'EOF_NM' > "$NM_CONF_FILE"
[main]
rc-manager=unmanaged
EOF_NM
    systemctl reload NetworkManager.service 2>/dev/null || true
fi

cat << EOF_SERVICE > "$SERVICE_FILE"
[Unit]
Description=Sathwik Hardened Adaptive DNS Failover Daemon
After=network-online.target tailscaled.service
Wants=network-online.target tailscaled.service

[Service]
Type=simple
ExecStart=$DAEMON_BIN
Restart=always
RestartSec=2
MemoryMax=64M
CPUQuota=5%
ProtectSystem=true
ReadWritePaths=/etc /var/lib/sathwik-mesh /run/sathwik-mesh
RuntimeDirectory=sathwik-mesh
RuntimeDirectoryMode=0755
PrivateTmp=true
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF_SERVICE

# ------------------------------------------------------------------------------
# 8. RUN INITIAL SETUP, TAILSCALE AUTH & START DAEMON
# ------------------------------------------------------------------------------
echo -e "${BOLD}============================================================${NC}"
echo -e "${BOLD}🚀 INSTALLING SATHWIK SERVER MESH (v2.12.0 HARDENED EDITION)${NC}"
echo -e "${BOLD}============================================================${NC}"

install_tailscale_if_needed
systemctl daemon-reload
systemctl enable --now tailscaled.service
systemctl restart sathwik-dnsd.service
systemctl enable sathwik-dnsd.service

"$CLI_BIN" auto
