"""Temporary: what safaridriver and Safari do on this machine, step by step."""
import http.server, json, socket, subprocess, threading, time, urllib.request

def post(port, path, body, timeout=120):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            out = r.read().decode()
    except Exception as e:
        out = f"EXC {type(e).__name__}: {e}"
    print(f"POST {path[:40]} -> {time.time() - t:.2f}s: {out[:160]}", flush=True)
    return out

hits = []
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        hits.append(f"{time.time():.2f} {self.headers.get('Host')} {self.path} upgrade={self.headers.get('Upgrade')}")
        body = b"""<html><body><script>
fetch('/ping-fetch');
var ws = new WebSocket(location.href.replace('http://', 'ws://') + 'ws');
ws.onerror = function() { fetch('/ws-error'); };
</script></body></html>"""
        self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
web = srv.server_address[1]

for round_ in (1, 2):
    port = 4566 + round_
    t0 = time.time()
    p = subprocess.Popen(["safaridriver", "--port", str(port)])
    while True:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close(); break
        except OSError:
            if time.time() - t0 > 60: break
            time.sleep(0.05)
    print(f"round {round_}: safaridriver listens {time.time() - t0:.2f}s after start", flush=True)
    out = post(port, "/session", {"capabilities": {"alwaysMatch": {"browserName": "Safari"}}})
    try:
        sid = json.loads(out)["value"]["sessionId"]
        for host in ("localhost", "127.0.0.1"):
            hits.clear()
            post(port, f"/session/{sid}/url", {"url": f"http://{host}:{web}/page-{host}"})
            time.sleep(6)
            print(f"  {host}: the server saw: {hits}", flush=True)
        urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/session/{sid}", method="DELETE"), timeout=30)
    except Exception as e:
        print("no session:", e, flush=True)
    p.kill(); p.wait()
