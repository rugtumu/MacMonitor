#!/usr/bin/env python3
"""MacMonitor server: streams `macmon` metrics to the Android app.

Reads JSON lines from `macmon pipe`, enriches them with core counts and the
combined CPU usage, and broadcasts each sample as one JSON line to every TCP
client on port 8787.

- USB: the phone reaches the port through `adb reverse`, which this script
  re-applies every few seconds so the cable can be unplugged and replugged.
- Wi-Fi: the port listens on all interfaces and a UDP beacon on port 8788
  announces the Mac to the LAN, so the phone finds it without an IP address.
  Pass --usb-only to keep everything on 127.0.0.1.
"""
import json
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time

PORT = 8787
BEACON_PORT = 8788  # UDP discovery broadcast for Wi-Fi mode
INTERVAL_MS = 1000

clients = []
clients_lock = threading.Lock()


def sysctl(name, default=""):
    try:
        return subprocess.check_output(["sysctl", "-n", name], text=True).strip()
    except Exception:
        return default


P_CORES = int(sysctl("hw.perflevel0.logicalcpu", "0") or 0)
E_CORES = int(sysctl("hw.perflevel1.logicalcpu", "0") or 0)
P_LABEL = (sysctl("hw.perflevel0.name", "P") or "P")[0]  # M5 calls them "Super" cores
CHIP = sysctl("machdep.cpu.brand_string", "Apple Silicon")


def enrich(sample):
    e_usage = sample.get("ecpu_usage", [0, 0])[1]
    p_usage = sample.get("pcpu_usage", [0, 0])[1]
    cores = P_CORES + E_CORES
    # Core-weighted average so the headline number matches Activity Monitor.
    total = (p_usage * P_CORES + e_usage * E_CORES) / cores if cores else (p_usage + e_usage) / 2
    total = sample.get("cpu_usage_pct", total)  # newer macmon computes it already
    sample["cpu"] = {"total": total, "p_cores": P_CORES, "e_cores": E_CORES, "p_label": P_LABEL}
    sample["chip"] = CHIP
    return sample


def broadcast(line):
    data = (line + "\n").encode()
    with clients_lock:
        for c in clients[:]:
            try:
                c.sendall(data)
            except OSError:
                clients.remove(c)
                c.close()


def accept_loop(server):
    while True:
        conn, _ = server.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with clients_lock:
            clients.append(conn)
        print(f"[+] client connected ({len(clients)} total)", flush=True)


def adb_reverse_loop():
    adb = shutil.which("adb")
    if not adb:
        print("[!] adb not found: USB mode disabled (Wi-Fi still works)", flush=True)
        return
    last_ok = None
    while True:
        r = subprocess.run([adb, "reverse", f"tcp:{PORT}", f"tcp:{PORT}"],
                           capture_output=True, text=True)
        ok = r.returncode == 0
        if ok != last_ok:
            print("[usb] phone linked via adb reverse" if ok else "[usb] waiting for phone (USB debugging on?)", flush=True)
            last_ok = ok
        time.sleep(3)


def lan_broadcast_addrs():
    """Directed broadcast address of every active IPv4 interface (en0 = Wi-Fi, etc.)."""
    try:
        out = subprocess.check_output(["ifconfig"], text=True)
    except Exception:
        out = ""
    addrs = {m.group(1) for m in re.finditer(r"inet (?!127\.)\S+ netmask \S+ broadcast (\S+)", out)}
    return addrs or {"255.255.255.255"}


def lan_ips():
    try:
        out = subprocess.check_output(["ifconfig"], text=True)
    except Exception:
        return []
    return re.findall(r"inet (?!127\.)(\d+\.\d+\.\d+\.\d+) netmask \S+ broadcast", out)


def beacon_loop():
    """Announces the server on the LAN so the phone finds the Mac without typing an IP."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    msg = json.dumps({"macmonitor": 1, "port": PORT, "chip": CHIP,
                      "host": socket.gethostname()}).encode()
    print(f"[wifi] announcing on {', '.join(lan_ips()) or 'no network yet'} (UDP {BEACON_PORT})", flush=True)
    addrs, last_scan = set(), 0.0
    while True:
        if time.time() - last_scan > 15:  # pick up network changes (Wi-Fi reconnects, DHCP)
            addrs, last_scan = lan_broadcast_addrs(), time.time()
        for a in addrs:
            try:
                sock.sendto(msg, (a, BEACON_PORT))
            except OSError:
                pass
        time.sleep(2)


def main():
    macmon = shutil.which("macmon")
    if not macmon:
        sys.exit("macmon not found. Install it with: brew install macmon")

    usb_only = "--usb-only" in sys.argv
    host = "127.0.0.1" if usb_only else "0.0.0.0"
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((host, PORT))
    server.listen()
    print(f"[*] {CHIP} ({P_CORES}P+{E_CORES}E) serving on {host}:{PORT}", flush=True)

    threading.Thread(target=accept_loop, args=(server,), daemon=True).start()
    threading.Thread(target=adb_reverse_loop, daemon=True).start()
    if usb_only:
        print("[wifi] disabled (--usb-only)", flush=True)
    else:
        threading.Thread(target=beacon_loop, daemon=True).start()
        start_bonjour()

    while True:
        proc = subprocess.Popen([macmon, "pipe", "-i", str(INTERVAL_MS)],
                                stdout=subprocess.PIPE, text=True)
        children.append(proc)
        for line in proc.stdout:
            try:
                broadcast(json.dumps(enrich(json.loads(line))))
            except json.JSONDecodeError:
                continue
        children.remove(proc)
        print("[!] macmon exited, restarting in 2s", flush=True)
        time.sleep(2)


children = []  # subprocesses to stop on exit, so no stale Bonjour ad or macmon outlives us


def start_bonjour():
    """Advertises _macmonitor._tcp so the iOS app finds the Mac (iOS can't receive the UDP
    beacon without a special Apple entitlement). Uses macOS's built-in dns-sd tool."""
    name = f"MacMonitor on {socket.gethostname().split('.')[0]}"
    try:
        children.append(subprocess.Popen(["dns-sd", "-R", name, "_macmonitor._tcp", "local", str(PORT)],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        print(f"[wifi] Bonjour: {name} (_macmonitor._tcp)", flush=True)
    except OSError:
        print("[!] dns-sd not available: iOS discovery disabled", flush=True)


if __name__ == "__main__":
    # pkill sends SIGTERM; turn it into a normal exit so the cleanup below runs.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        main()
    except KeyboardInterrupt:
        pass
    finally:
        for c in children:
            c.terminate()
