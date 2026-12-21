#!/usr/bin/env python3
import base64
import hmac
import json
import os
import re
import ssl
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_PATH = os.environ.get("STATE_PATH", "/var/lib/nebula-enroll/state.json")
NEBULA_DIR = os.environ.get("NEBULA_DIR", "/etc/nebula")
NEBULA_CERT_BIN = os.environ.get("NEBULA_CERT_BIN", "/usr/local/bin/nebula-cert")
JOIN_TOKEN = os.environ["JOIN_TOKEN"]
LIGHTHOUSE_IP = os.environ["LIGHTHOUSE_IP"]
LISTEN_PORT = int(os.environ.get("ENROLL_PORT", "8443"))
TLS_CERT = os.environ.get("TLS_CERT", "/etc/nebula/enroll.crt")
TLS_KEY = os.environ.get("TLS_KEY", "/etc/nebula/enroll.key")
MTU = int(os.environ.get("NEBULA_MTU", "1100"))
WORKER_TTL = int(os.environ.get("WORKER_TTL", "45"))

LOCK = threading.Lock()


def load_state():
    if os.path.exists(STATE_PATH):
        with open(STATE_PATH, "r", encoding="utf-8") as f:
            return json.load(f)
    return {"nodes": {}, "workers": {}, "next_octet": 10}


def save_state(state):
    os.makedirs(os.path.dirname(STATE_PATH), exist_ok=True)
    tmp = STATE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, indent=2)
    os.replace(tmp, STATE_PATH)


def sanitize_name(raw):
    cleaned = re.sub(r"[^a-zA-Z0-9._-]", "-", raw.strip())[:48]
    return cleaned or "mac"


def make_client_config():
    return (
        "pki:\n"
        "  ca: ./ca.crt\n"
        "  cert: ./host.crt\n"
        "  key: ./host.key\n"
        "static_host_map:\n"
        f'  "192.168.100.1": ["{LIGHTHOUSE_IP}:4242"]\n'
        "lighthouse:\n"
        "  am_lighthouse: false\n"
        "  interval: 60\n"
        "  hosts:\n"
        '    - "192.168.100.1"\n'
        "listen:\n"
        "  host: 0.0.0.0\n"
        "  port: 0\n"
        "punchy:\n"
        "  punch: true\n"
        "  respond: true\n"
        "tun:\n"
        "  disabled: false\n"
        f"  mtu: {MTU}\n"
        "logging:\n"
        "  level: info\n"
        "  format: text\n"
        "firewall:\n"
        "  outbound:\n"
        "    - port: any\n"
        "      proto: any\n"
        "      host: any\n"
        "  inbound:\n"
        "    - port: any\n"
        "      proto: any\n"
        "      host: any\n"
    )


class EnrollHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print(f"[enroll] {self.address_string()} - {fmt % args}", flush=True)

    def _check_auth(self):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            self._send_json(401, {"error": "missing bearer token"})
            return False
        token = auth[len("Bearer "):]
        if not hmac.compare_digest(token, JOIN_TOKEN):
            self._send_json(403, {"error": "invalid token"})
            return False
        return True

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0:
            return {}
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def _send_json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self._check_auth():
            return
        if self.path == "/health":
            self._send_json(200, {"ok": True})
            return
        if self.path.startswith("/workers"):
            exclude_ip = ""
            if "exclude=" in self.path:
                exclude_ip = self.path.split("exclude=", 1)[1].split("&", 1)[0]
            now = time.time()
            with LOCK:
                state = load_state()
                live = {}
                endpoints = []
                for ip, info in state.get("workers", {}).items():
                    if now - info.get("ts", 0) <= WORKER_TTL:
                        live[ip] = info
                        if ip != exclude_ip:
                            endpoints.append(f"{ip}:{info.get('port', 50052)}")
                state["workers"] = live
                save_state(state)
            endpoints.sort()
            self._send_json(200, {"workers": endpoints, "csv": ",".join(endpoints)})
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self._check_auth():
            return
        data = self._read_json()

        if self.path == "/join":
            name = sanitize_name(data.get("name", "mac"))
            with LOCK:
                state = load_state()
                ip = state["nodes"].get(name)
                if not ip:
                    octet = state.get("next_octet", 10)
                    used = set(state["nodes"].values())
                    while f"192.168.100.{octet}" in used and octet < 250:
                        octet += 1
                    if octet >= 250:
                        self._send_json(500, {"error": "no free mesh IPs"})
                        return
                    ip = f"192.168.100.{octet}"
                    state["nodes"][name] = ip
                    state["next_octet"] = octet + 1
                    save_state(state)

            with tempfile.TemporaryDirectory() as tmpdir:
                crt_path = os.path.join(tmpdir, "host.crt")
                key_path = os.path.join(tmpdir, "host.key")
                subprocess.run(
                    [
                        NEBULA_CERT_BIN,
                        "sign",
                        "-ca-crt",
                        os.path.join(NEBULA_DIR, "ca.crt"),
                        "-ca-key",
                        os.path.join(NEBULA_DIR, "ca.key"),
                        "-name",
                        name,
                        "-ip",
                        f"{ip}/24",
                        "-out-crt",
                        crt_path,
                        "-out-key",
                        key_path,
                    ],
                    check=True,
                )
                with open(os.path.join(NEBULA_DIR, "ca.crt"), "rb") as f:
                    ca_b64 = base64.b64encode(f.read()).decode("ascii")
                with open(crt_path, "rb") as f:
                    crt_b64 = base64.b64encode(f.read()).decode("ascii")
                with open(key_path, "rb") as f:
                    key_b64 = base64.b64encode(f.read()).decode("ascii")

            self._send_json(
                200,
                {
                    "name": name,
                    "ip": ip,
                    "ca_crt_b64": ca_b64,
                    "host_crt_b64": crt_b64,
                    "host_key_b64": key_b64,
                    "config_yml_b64": base64.b64encode(make_client_config().encode("utf-8")).decode("ascii"),
                },
            )
            return

        if self.path == "/heartbeat":
            ip = data.get("ip", "").strip()
            port = int(data.get("port", 50052))
            if not re.match(r"^192\.168\.100\.\d+$", ip):
                self._send_json(400, {"error": "invalid ip"})
                return
            with LOCK:
                state = load_state()
                state.setdefault("workers", {})[ip] = {"port": port, "ts": time.time()}
                save_state(state)
            self._send_json(200, {"ok": True})
            return

        if self.path == "/leave":
            ip = data.get("ip", "").strip()
            with LOCK:
                state = load_state()
                state.get("workers", {}).pop(ip, None)
                save_state(state)
            self._send_json(200, {"ok": True})
            return

        self._send_json(404, {"error": "not found"})


def main():
    server = ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), EnrollHandler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=TLS_CERT, keyfile=TLS_KEY)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    print(f"[enroll] Listening on https://0.0.0.0:{LISTEN_PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
