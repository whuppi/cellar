"""Temporary: what safaridriver answers on this machine."""
import json, subprocess, sys, time, urllib.request, glob, os

def post(port, path, body, timeout=120):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            out = r.read().decode()
    except Exception as e:  # the answer body of an HTTP error is the useful part
        out = f"EXC {type(e).__name__}: {e} {getattr(e, 'read', lambda: b'')()[:600]!r}"
    print(f"POST {path} -> {time.time() - t:.1f}s: {out[:700]}", flush=True)
    return out

port = 4567
p = subprocess.Popen(["safaridriver", "--port", str(port), "--diagnose"])
time.sleep(3)
out = post(port, "/session", {"capabilities": {"alwaysMatch": {"browserName": "Safari"}}})
try:
    sid = json.loads(out)["value"]["sessionId"]
    post(port, f"/session/{sid}/url", {"url": "https://example.com/"})
    req = urllib.request.Request(f"http://127.0.0.1:{port}/session/{sid}/title")
    print("title:", urllib.request.urlopen(req, timeout=60).read().decode()[:200], flush=True)
except Exception as e:
    print("no session:", e, flush=True)
p.kill()
for f in sorted(glob.glob(os.path.expanduser("~/Library/Logs/com.apple.WebDriver/*/*.txt")))[-2:]:
    print("==", f); print(open(f, errors="replace").read()[-2500:])
