"""End-to-end musicbox tests on 127.0.0.1. Never start or alter host services."""
import contextlib
import http.server
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import types
import urllib.parse
import uuid

import yaml

SCRIPT = Path(__file__).resolve().parents[1] / "musicbox.sh"
TOOLS = Path(os.environ["MB_TOOLS"]).resolve()
XR, SB, MH = [TOOLS / name for name in ("xray", "sing-box", "mihomo")]
NG = TOOLS / "nginx-root/usr/sbin/nginx"
HOST = "127.0.0.1"
SNI = "origin.example.test"
PAYLOAD = secrets.token_bytes(65537)


def ports(count):
    with contextlib.ExitStack() as stack:
        socks = [stack.enter_context(socket.socket()) for _ in range(count)]
        for sock in socks:
            sock.bind((HOST, 0))
        return [sock.getsockname()[1] for sock in socks]


def run(*cmd, **kwargs):
    subprocess.run(cmd, check=True, timeout=25, **kwargs)


def wait_port(process, port):
    for _ in range(100):
        if process.poll() is not None:
            raise RuntimeError(f"process exited before opening port {port}")
        try:
            with socket.create_connection((HOST, port), timeout=.2):
                return
        except OSError:
            time.sleep(.05)
    raise TimeoutError(f"listener {port}")


@contextlib.contextmanager
def service(name, port, *cmd):
    with open(name + ".log", "wb") as log:
        proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT)
        try:
            wait_port(proc, port)
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)


class Origin(http.server.BaseHTTPRequestHandler):
    hits = 0

    def do_GET(self):
        type(self).hits += 1
        self.send_response(200)
        self.send_header("Content-Length", str(len(PAYLOAD)))
        self.end_headers()
        self.wfile.write(PAYLOAD)

    def log_message(self, *args):
        pass


def certificate():
    Path("db/certs").mkdir(parents=True)
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=Musicbox local test CA", "-addext", "basicConstraints=critical,CA:TRUE",
        # Python 3.13+ verifies with VERIFY_X509_STRICT: a CA without keyUsage is rejected.
        "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        "-keyout", "ca.key", "-out", "ca.crt", stderr=subprocess.DEVNULL)
    run("openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
        "-subj", "/CN=" + SNI, "-keyout", "db/certs/server.key", "-out", "server.csr",
        stderr=subprocess.DEVNULL)
    Path("extensions").write_text(f"subjectAltName=DNS:{SNI},IP:{HOST}\nextendedKeyUsage=serverAuth\n"
                                  "keyUsage=critical,digitalSignature,keyEncipherment\n"
                                  "authorityKeyIdentifier=keyid\n")
    run("openssl", "x509", "-req", "-in", "server.csr", "-CA", "ca.crt", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "1", "-extfile", "extensions", "-out", "db/certs/server.crt")


def render(tcp, direct, backend, front, bridge):
    # Generate all keys, client links and server configuration with the actual script.
    active = [{"name": name, "enabled": True, "secret": str(uuid.uuid4()), "routing": policy}
              for name, policy in (("pass", ""), ("deny", "block"))]
    base = dict(nginx=False, sni=SNI, address=HOST, path="/music-test", mode="packet-up", users=active)
    # The origin lives on loopback, so the default private-network guard must be off here.
    db = dict(singbox={}, snell={}, routing=dict(block_private=False),
              xray_routing=dict(port=bridge, password=secrets.token_hex(24)),
              xray_core={
                  "vless-tcp-enc": [dict(base, port=tcp, public_port=tcp, path="", mode="")],
                  "vless-xhttp-enc": [dict(base, port=direct, public_port=direct, mode="auto")],
                  "vless-xhttp-cdn": [dict(base, port=backend, public_port=front, nginx=True)]})
    Path("input.json").write_text(json.dumps(db))
    run("bash", "-c", r'''
        source "$1" || exit 1
        _log(){ :; }
        _sb_log_cap(){ :; }
        _listen_addr(){ echo 127.0.0.1; }
        get_ipv4(){ echo 127.0.0.1; }
        get_ipv6(){ :; }
        get_ip_country(){ echo XX; }
        node_name(){ echo loopback; }
        svc(){ echo "unexpected service access" >&2; exit 1; }
        init_db && _xr_keys || exit 1
        jq --arg dec "$XR_DEC" --arg enc "$XR_ENC" \
          '.xray_core[][] += {decryption:$dec,encryption:$enc}' input.json >"$DB_FILE" || exit 1
        _xr_validate "$DB_FILE" server.json || exit 1
        generate_singbox_config "$PWD/bridge.json" || exit 1
        _xr_ng_rows "$DB_FILE" >rows.json || exit 1
        _all_share_links_plain >links || exit 1
        gen_clash_sub >clash.yaml || exit 1
        gen_surge_vless_sub >surge.conf || exit 1
    ''', "fixture", SCRIPT)
    return {u["name"]: u["secret"] for u in active}


def manager(root, conf, flags):
    # Load the exact Nginx manager embedded in musicbox. Only redirect its filesystem
    # root, executable arguments and upstream CA into the temporary fixture.
    source = SCRIPT.read_text().split("<<'MB_NGINX_PY'\n", 1)[1].split("\nMB_NGINX_PY\n", 1)[0]
    module = types.ModuleType("nginx_test")
    old = sys.argv
    sys.argv = ["-", "repair", str(root / "db"), str(root / "db/certs"), "debian", "1", "0"]
    try:
        os.environ["MB_NG_ROWS"] = Path("rows.json").read_text()
        exec(compile(source, "musicbox-nginx", "exec"), module.__dict__)
    finally:
        sys.argv = old
    module.root = conf.parent
    original, loc = module.run, module.location

    def nginx(*args):
        assert args in [("nginx", "-T"), ("nginx", "-t"), ("nginx", "-s", "reload")]
        return original("nginx", *flags, *args[1:])

    module.run = nginx
    module.location = lambda row, _: loc(row, str(root / "ca.crt"))
    module.apply()
    module.op = "probe"
    module.apply()
    assert "proxy_ssl_verify on;" in conf.read_text()
    return module


def make_client(uri):
    link = urllib.parse.urlsplit(uri)
    args = dict(urllib.parse.parse_qsl(link.query))
    assert link.scheme == "vless" and link.hostname == HOST and args["security"] == "tls"
    assert args["sni"] == SNI and args["flow"] == "xtls-rprx-vision"
    # Trust only the disposable CA for this client. Keep hostname verification enabled.
    tls = dict(serverName=args["sni"], fingerprint=args["fp"], disableSystemRoot=True,
               certificates=[dict(usage="verify", certificateFile=str(Path("ca.crt").resolve()))])
    stream = dict(network=args["type"], security="tls", tlsSettings=tls)
    if args["type"] == "xhttp":
        tls["alpn"] = args["alpn"].split(",")
        stream["xhttpSettings"] = {key: args[key] for key in ("path", "host", "mode")}
    else:
        assert args["type"] == "tcp"
    settings = dict(address=link.hostname, port=link.port, id=link.username,
                    encryption=args["encryption"], flow=args["flow"])
    return (link.port, link.username), dict(protocol="vless", settings=settings, streamSettings=stream)


def transfer(proxy, target, label, allowed=True):
    before = Origin.hits
    result = subprocess.run(["curl", "-q", "-fsS", "--max-time", "9", "--noproxy", "",
                             "--socks5-hostname", f"{HOST}:{proxy}", "--cacert", "ca.crt",
                             f"https://{HOST}:{target}/payload"], capture_output=True, timeout=12)
    if allowed:
        if result.returncode or result.stdout != PAYLOAD or Origin.hits != before + 1:
            raise RuntimeError(f"{label}: curl={result.returncode}, bytes={len(result.stdout)}, "
                               f"{result.stderr.decode(errors='replace')[:260]}")
    elif not result.returncode or result.stdout or Origin.hits != before:
        raise RuntimeError(f"{label}: unexpected access")
    print("ok -", label, "verified payload" if allowed else "no origin request", flush=True)


def clients(root, users, cases, target, proxy, sb):
    links = dict(make_client(line) for line in Path("links").read_text().splitlines() if line)
    profile = yaml.safe_load(Path("clash.yaml").read_text())
    nodes = {(node["port"], node["uuid"]): node for node in profile["proxies"]}
    assert links.keys() == nodes.keys() and len(links) == 6
    assert all(node["server"] == HOST and node["skip-cert-verify"] is False for node in nodes.values())
    assert all("encryption" in node for node in nodes.values())
    # Keep the subscription node as emitted. Replace only the local listener and test selection.
    def request(client, port, who, label, allowed):
        key = (port, users[who])
        if client == "xray":
            inbound = dict(protocol="socks", listen=HOST, port=proxy, settings={"auth": "noauth"})
            data = dict(log={"loglevel": "info"}, inbounds=[inbound], outbounds=[links[key]])
            Path("client.json").write_text(json.dumps(data))
            cmd = [XR, "run", "-c", "client.json"]
        else:
            node = nodes[key]
            data = {"socks-port": proxy, "allow-lan": False, "mode": "rule",
                    "proxies": [node], "rules": ["MATCH," + node["name"]]}
            Path("client.yaml").write_text(yaml.safe_dump(data, allow_unicode=True))
            cmd = [MH, "-d", root, "-f", root / "client.yaml"]
        with service(client + "-" + label, proxy, *cmd):
            transfer(proxy, target, client + " " + label, allowed)

    failures = []
    for client in ("xray", "mihomo"):
        for label, port in cases:
            try:
                request(client, port, "pass", label, True)
            except Exception as e:
                failures.append(str(e))
    if failures:
        raise RuntimeError(" | ".join(failures))
    front = cases[-1][1]
    request("xray", front, "deny", "user-block", False)
    settings = links[(front, users["pass"])]["settings"]
    settings["id"] = str(uuid.uuid4())
    request("xray", front, "pass", "invalid-uuid", False)
    settings["id"] = users["pass"]
    request("xray", front, "pass", "control", True)
    sb.terminate()
    sb.wait(timeout=4)
    request("xray", front, "pass", "bridge-down", False)


def integration(root):
    assert os.geteuid() != 0, "Run this loopback fixture as a regular user"
    os.umask(0o077)
    os.chdir(root)
    os.environ.update(PATH=str(NG.parent) + os.pathsep + os.environ["PATH"],
                      SONGBOX_SOURCE_ONLY="1", SONGBOX_CFG_DIR=str(root / "db"),
                      MUSICBOX_TEST_SYSTEMD_DIR=str(root / "systemd"),
                      SONGBOX_SB_BIN=str(SB), MUSICBOX_XR_BIN=str(XR),
                      SSL_CERT_FILE=str(root / "ca.crt"))
    certificate()
    with contextlib.ExitStack() as services:
        origin = services.enter_context(http.server.ThreadingHTTPServer((HOST, 0), Origin))
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain("db/certs/server.crt", "db/certs/server.key")
        origin.socket = ctx.wrap_socket(origin.socket, server_side=True)
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        services.callback(origin.shutdown)
        tcp, direct, backend, front, bridge, proxy = ports(6)
        users = render(tcp, direct, backend, front, bridge)
        conf = root / "nginx.conf"
        original = f"""daemon off;
pid {root}/nginx.pid;
error_log stderr warn;
events {{ worker_connections 256; }}
http {{
    access_log off;
    client_body_temp_path {root}/body;
    proxy_temp_path {root}/proxy;
    fastcgi_temp_path {root}/fastcgi;
    uwsgi_temp_path {root}/uwsgi;
    scgi_temp_path {root}/scgi;
    server {{
        listen {HOST}:{front} ssl;
        server_name {SNI};
        ssl_certificate {root}/db/certs/server.crt;
        ssl_certificate_key {root}/db/certs/server.key;
        location / {{ return 200 "site-still-here"; }}
    }}
}}
"""
        conf.write_text(original)
        flags = ["-p", str(root), "-c", str(conf), "-e", "stderr"]
        sb = services.enter_context(service("singbox", bridge, SB, "run", "-c", "bridge.json"))
        services.enter_context(service("server", backend, XR, "run", "-c", "server.json"))
        services.enter_context(service("nginx", front, NG, *flags))
        manager_module = manager(root, conf, flags)
        home = subprocess.check_output(["curl", "-q", "-fsS", "--max-time", "5", "--noproxy", "*",
                                        "--cacert", "ca.crt", f"https://{HOST}:{front}/"])
        assert home == b"site-still-here"
        print("ok - existing HTTPS home page still reachable")
        cases = [("TCP", tcp), ("XHTTP-direct", direct), ("XHTTP-nginx", front)]
        clients(root, users, cases, origin.server_port, proxy, sb)
        manager_module.op = "cleanup"
        manager_module.rows = []
        manager_module.apply()
        assert conf.read_text() == original
        print("ok - exact original HTTPS site restored")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mb-local-") as tmp:
        try:
            integration(Path(tmp))
        except Exception:
            for f in Path(tmp).glob("*.log"):
                print(f.name, f.read_text(errors="replace")[-1250:], file=sys.stderr)
            raise
