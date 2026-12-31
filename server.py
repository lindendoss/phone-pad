#!/usr/bin/env python3
"""Zero-dependency HTTPS + WebSocket server for PhonePad (iPhone horizontal controller)."""
from __future__ import annotations

import asyncio
import base64
import datetime
import hashlib
import json
import os
import signal
import socket
import ssl
import struct
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
HTML_PATH = ROOT / "index.html"
CERT_PATH = ROOT / "cert.pem"
KEY_PATH = ROOT / "key.pem"
HID_BIN = ROOT / "phone-pad-hid"
REC_DIR = ROOT / "recordings"
PORT = int(os.environ.get("PHONEPAD_PORT", "8443"))
WS_PLAIN_PORT = int(os.environ.get("PHONEPAD_WS_PORT", "8444"))
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def local_ips() -> list[tuple[str, str]]:
    """Return list of (iface, ipv4) pairs, prioritizing wired USB/Hotspot interfaces."""
    out = subprocess.check_output(["/sbin/ifconfig"], text=True, errors="ignore")
    results: list[tuple[str, str]] = []
    iface = ""
    for line in out.splitlines():
        if line and not line[0].isspace() and ":" in line:
            iface = line.split(":", 1)[0]
        elif "\tinet " in line:
            ip = line.strip().split()[1]
            if ip.startswith("127."):
                continue
            results.append((iface, ip))
    # Prioritize iPhone USB Hotspot (172.20.10.x) & USB link-local (169.254.x.x) first
    def rank(item: tuple[str, str]) -> tuple[int, str]:
        if item[1].startswith("172.20.10."):
            return (0, item[0])
        if item[1].startswith("169.254."):
            return (1, item[0])
        return (2, item[0])
    results.sort(key=rank)
    return results


def bonjour_host() -> str:
    try:
        name = subprocess.check_output(["/usr/sbin/scutil", "--get", "LocalHostName"], text=True).strip()
        if name:
            return f"{name}.local"
    except Exception:
        pass
    h = socket.gethostname()
    return h if h.endswith(".local") else f"{h}.local"


def ensure_cert(ips: list[tuple[str, str]]) -> None:
    if CERT_PATH.is_file() and KEY_PATH.is_file():
        return
    bhost = bonjour_host()
    san_entries = ["DNS:localhost", f"DNS:{bhost}", "IP:127.0.0.1"]
    for _, ip in ips:
        san_entries.append(f"IP:{ip}")
    san = ",".join(dict.fromkeys(san_entries))
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "ec",
            "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-keyout", str(KEY_PATH), "-out", str(CERT_PATH),
            "-days", "365", "-nodes",
            "-subj", "/CN=PhonePad Local",
            "-addext", f"subjectAltName={san}",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


class HIDBridge:
    def __init__(self) -> None:
        self.proc = subprocess.Popen(
            [str(HID_BIN)],
            stdin=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        line = self.proc.stderr.readline().strip() if self.proc.stderr else ""
        self.trusted = line == "TRUSTED=1"

    def send(self, cmd: str) -> None:
        if self.proc.poll() is not None or self.proc.stdin is None:
            return
        try:
            self.proc.stdin.write(cmd + "\n")
            self.proc.stdin.flush()
        except BrokenPipeError:
            pass

    def close(self) -> None:
        self.send("R")
        if self.proc.stdin:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
        try:
            self.proc.wait(timeout=1.0)
        except subprocess.TimeoutExpired:
            self.proc.terminate()


def ws_encode_text(text: str) -> bytes:
    payload = text.encode("utf-8")
    n = len(payload)
    if n < 126:
        header = bytes([0x81, n])
    elif n < 65536:
        header = struct.pack("!BBH", 0x81, 126, n)
    else:
        header = struct.pack("!BBQ", 0x81, 127, n)
    return header + payload


async def ws_read_frame(reader: asyncio.StreamReader) -> tuple[int, bytes] | None:
    try:
        hdr = await reader.readexactly(2)
    except (asyncio.IncompleteReadError, ConnectionError, OSError):
        return None
    opcode = hdr[0] & 0x0F
    masked = (hdr[1] & 0x80) != 0
    length = hdr[1] & 0x7F
    if length == 126:
        length = struct.unpack("!H", await reader.readexactly(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", await reader.readexactly(8))[0]
    if length > 65536:
        return None
    mask = await reader.readexactly(4) if masked else b""
    data = bytearray(await reader.readexactly(length))
    if masked:
        for i in range(length):
            data[i] ^= mask[i & 3]
    return opcode, bytes(data)


class HubState:
    """Tracks connected iPhone controller(s), optional Mac AirPods bridge, and active recording."""

    def __init__(self) -> None:
        self.controllers: set[asyncio.StreamWriter] = set()
        self.airpods_clients: set[asyncio.StreamWriter] = set()
        self.mac_airpods_connected: bool = False
        self.rec_file = None
        self.rec_path: Path | None = None

    def start_rec(self) -> Path:
        self.stop_rec()
        REC_DIR.mkdir(parents=True, exist_ok=True)
        ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        self.rec_path = REC_DIR / f"session-{ts}.jsonl"
        self.rec_file = self.rec_path.open("a", encoding="utf-8")
        print(f"[PhonePad] Recording telemetry -> {self.rec_path}", flush=True)
        return self.rec_path

    def stop_rec(self) -> None:
        if self.rec_file is not None:
            self.rec_file.close()
            self.rec_file = None
            print("[PhonePad] Telemetry recording saved.", flush=True)

    def write_telemetry(self, payload: str) -> None:
        if self.rec_file is not None:
            self.rec_file.write(payload + "\n")
            self.rec_file.flush()

    async def broadcast(self, targets: set[asyncio.StreamWriter], text: str) -> None:
        frame = ws_encode_text(text)
        dead: list[asyncio.StreamWriter] = []
        for w in list(targets):
            try:
                w.write(frame)
                await w.drain()
            except Exception:
                dead.append(w)
        for w in dead:
            targets.discard(w)


async def handle_client(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    hid: HIDBridge,
    hub: HubState,
) -> None:
    peer = writer.get_extra_info("peername")
    try:
        raw_req = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=5.0)
    except Exception:
        writer.close()
        return

    lines = raw_req.decode("latin-1", errors="ignore").split("\r\n")
    if not lines:
        writer.close()
        return
    parts = lines[0].split()
    if len(parts) < 2:
        writer.close()
        return
    raw_target = parts[1]
    path, _, query = raw_target.partition("?")
    is_airpods_client = "role=airpods" in query
    headers: dict[str, str] = {}
    for ln in lines[1:]:
        if ":" in ln:
            k, v = ln.split(":", 1)
            headers[k.strip().lower()] = v.strip()

    if path == "/ws" and headers.get("upgrade", "").lower() == "websocket":
        key = headers.get("sec-websocket-key", "")
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        resp = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
        )
        writer.write(resp.encode())
        await writer.drain()
        if is_airpods_client:
            hub.airpods_clients.add(writer)
            print(f"[PhonePad] Mac AirPods bridge connected from {peer}", flush=True)
        else:
            hub.controllers.add(writer)
            print(f"[PhonePad] Controller connected from {peer}", flush=True)
            writer.write(ws_encode_text(f"AP_STATUS {1 if hub.mac_airpods_connected else 0} mac"))
            await writer.drain()
        try:
            while True:
                frame = await ws_read_frame(reader)
                if frame is None:
                    break
                opcode, payload = frame
                if opcode == 0x8:  # close
                    break
                if opcode == 0x9:  # ping
                    writer.write(bytes([0x8A, len(payload)]) + payload)
                    await writer.drain()
                    continue
                if opcode != 0x1:
                    continue
                text = payload.decode("utf-8", errors="ignore")
                if text.startswith("P "):
                    writer.write(ws_encode_text(text))
                    await writer.drain()
                elif text.startswith("REC_START"):
                    hub.start_rec()
                elif text.startswith("REC_STOP"):
                    hub.stop_rec()
                elif text.startswith("T "):
                    hub.write_telemetry(text[2:])
                elif text.startswith("AP_STATUS "):
                    hub.mac_airpods_connected = text.startswith("AP_STATUS 1")
                    await hub.broadcast(hub.controllers, text)
                elif text.startswith("AP_EV "):
                    await hub.broadcast(hub.controllers, text)
                elif text.startswith("AP_CFG ") or text == "AP_ZERO":
                    await hub.broadcast(hub.airpods_clients, text)
                else:
                    for cmd in text.splitlines():
                        if cmd:
                            hid.send(cmd)
        finally:
            if is_airpods_client:
                hub.airpods_clients.discard(writer)
                hub.mac_airpods_connected = False
                await hub.broadcast(hub.controllers, "AP_STATUS 0 mac")
                print(f"[PhonePad] Mac AirPods bridge disconnected from {peer}", flush=True)
            else:
                hub.controllers.discard(writer)
                if not hub.controllers:
                    hub.stop_rec()
                    hid.send("R")
                print(f"[PhonePad] Controller disconnected from {peer} (all keys released)", flush=True)
            writer.close()
        return

    if path in ("/", "/index.html"):
        body = HTML_PATH.read_bytes()
        resp = (
            "HTTP/1.1 200 OK\r\n"
            "Content-Type: text/html; charset=utf-8\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Cache-Control: no-store\r\n"
            "Connection: close\r\n\r\n"
        ).encode() + body
        writer.write(resp)
        await writer.drain()
    elif path == "/endpoints":
        ips_now = local_ips()
        usb_ips = [ip for _, ip in ips_now if ip.startswith("172.20.10.") or ip.startswith("169.254.")]
        wifi_ips = [ip for _, ip in ips_now if ip not in usb_ips and not ip.startswith("100.")]
        body = json.dumps({
            "usb": usb_ips,
            "wifi": wifi_ips,
            "udp_port": int(os.environ.get("PHONEPAD_UDP_PORT", "8445")),
            "ws_port": WS_PLAIN_PORT,
            "bonjour": bonjour_host(),
        }).encode()
        resp = (
            "HTTP/1.1 200 OK\r\n"
            "Content-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Connection: close\r\n\r\n"
        ).encode() + body
        writer.write(resp)
        await writer.drain()
    elif path == "/health":
        body = json.dumps({
            "ok": True,
            "trusted": hid.trusted,
            "airpods_mac": hub.mac_airpods_connected,
            "airpods_bridge": len(hub.airpods_clients) > 0,
            "controllers": len(hub.controllers),
        }).encode()
        resp = (
            "HTTP/1.1 200 OK\r\n"
            "Content-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Connection: close\r\n\r\n"
        ).encode() + body
        writer.write(resp)
        await writer.drain()
    elif path == "/tune":
        cl = int(headers.get("content-length", "0") or "0")
        raw_body = await reader.readexactly(cl) if 0 < cl <= 16384 else b"{}"
        try:
            patch = json.loads(raw_body.decode("utf-8"))
            payload_str = json.dumps(patch, separators=(",", ":"))
            await hub.broadcast(hub.controllers, f"TUNE_APPLY {payload_str}")
            body = json.dumps({"ok": True, "pushed_to": len(hub.controllers), "patch": patch}).encode()
            status = "200 OK"
        except Exception as e:
            body = json.dumps({"ok": False, "error": str(e)}).encode()
            status = "400 Bad Request"
        resp = (
            f"HTTP/1.1 {status}\r\n"
            "Content-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Connection: close\r\n\r\n"
        ).encode() + body
        writer.write(resp)
        await writer.drain()
    else:
        writer.write(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        await writer.drain()
    writer.close()


async def main() -> None:
    ips = local_ips()
    ensure_cert(ips)
    hid = HIDBridge()
    hub = HubState()

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(str(CERT_PATH), str(KEY_PATH))

    server = await asyncio.start_server(
        lambda r, w: handle_client(r, w, hid, hub),
        host="0.0.0.0",
        port=PORT,
        ssl=ctx,
    )
    plain_server = await asyncio.start_server(
        lambda r, w: handle_client(r, w, hid, hub),
        host="0.0.0.0",
        port=WS_PLAIN_PORT,
    )

    bhost = bonjour_host()
    print("\n========================================", flush=True)
    print("  PhonePad Horizontal Controller Ready", flush=True)
    print("========================================", flush=True)
    if not hid.trusted:
        print("  [!] Grant Accessibility permission to Terminal/Python in:", flush=True)
        print("      System Settings -> Privacy & Security -> Accessibility", flush=True)
    else:
        print("  [OK] Accessibility permission active", flush=True)
    print("\n  Safari / Home Screen Web App (HTTPS):", flush=True)
    print(f"    https://{bhost}:{PORT}/  (Bonjour — works over USB & Wi-Fi)", flush=True)
    for iface, ip in ips:
        if ip.startswith("172.20.10.") or ip.startswith("169.254."):
            tag = f"  <-- USB ({iface}, lowest latency)"
        else:
            tag = f"  ({iface})"
        print(f"    https://{ip}:{PORT}/{tag}", flush=True)
    print(f"\n  Native iOS App WS endpoint: ws://{bhost}:{WS_PLAIN_PORT}/ws", flush=True)
    print("  Press Ctrl+C to stop.\n", flush=True)

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop_event.set)

    async with server, plain_server:
        await stop_event.wait()
    hid.close()


if __name__ == "__main__":
    asyncio.run(main())
