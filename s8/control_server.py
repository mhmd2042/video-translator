#!/data/data/com.termux/files/usr/bin/python3
"""Server control panel with big start/stop buttons (Arabic UI).
Runs on port 8002, always alive. Controls s8_server.py (port 8001)."""
import hmac
import html
import json
import os
import re
import secrets
import signal
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = 8002
HOME = Path("/data/data/com.termux/files/home")


def _resolve_auth_token() -> str:
    """Shared with s8_server.py: token.txt (server home dir) wins, then the
    AUTH_TOKEN env var. No token embedded in source. Empty == fail-closed."""
    token = os.environ.get("AUTH_TOKEN", "")
    try:
        token_file = HOME / "token.txt"
        if token_file.exists():
            disk_token = token_file.read_text().strip()
            if disk_token:
                token = disk_token
    except OSError:
        pass
    return token


TOKEN = _resolve_auth_token()
# Random per-process session id; the raw token is NEVER placed in a cookie.
SESSION = secrets.token_urlsafe(32)
START_TS = time.time()

LOG_TAIL = 25


def _sh(cmd):
    try:
        cmd = f"export PATH=/data/data/com.termux/files/usr/bin:$PATH; {cmd}"
        subprocess.run(cmd, shell=True, timeout=30)
    except Exception:
        pass


def _running():
    try:
        out = subprocess.run(
            ["pgrep", "-f", "python3 s8_server.py"],
            capture_output=True, text=True, timeout=5,
        ).stdout.strip()
        return bool(out), out.splitlines()[0] if out else ""
    except Exception:
        return False, ""


def _watchdog_running():
    try:
        out = subprocess.run(
            ["pgrep", "-f", "watchdog.sh"],
            capture_output=True, text=True, timeout=5,
        ).stdout.strip()
        return bool(out)
    except Exception:
        return False


def _tail(fp: Path, n: int = LOG_TAIL):
    if not fp.exists():
        return []
    try:
        lines = fp.read_text(encoding="utf-8", errors="replace").splitlines()
        return lines[-n:]
    except Exception:
        return []


def _server_uptime():
    try:
        import urllib.request
        with urllib.request.urlopen("http://127.0.0.1:8001/health", timeout=4) as r:
            return json.loads(r.read().decode("utf-8")).get("uptime_s", -1)
    except Exception:
        return -1


def _relay_info():
    try:
        import urllib.request
        req = urllib.request.Request(
            "http://127.0.0.1:8001/relay",
            headers={"X-Auth-Token": TOKEN},
        )
        with urllib.request.urlopen(req, timeout=4) as r:
            return json.loads(r.read().decode("utf-8"))
    except Exception:
        return None


def _tunnel_info():
    try:
        out = subprocess.run(
            ["pgrep", "-x", "cloudflared"], capture_output=True, text=True, timeout=5,
        ).stdout.strip()
        running = bool(out)
        log = _tail(HOME / "tunnel.log", 12)
        url = ""
        logf = HOME / "tunnel.log"
        if logf.exists():
            try:
                txt = logf.read_text(encoding="utf-8", errors="replace")
                m = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com", txt)
                if m:
                    url = m.group(0)
            except Exception:
                pass
        return {"running": running, "url": url, "log": log}
    except Exception:
        return {"running": False, "url": "", "log": []}


def _status():
    running, pid = _running()
    uptime = _server_uptime()
    return {
        "running": running,
        "pid": pid,
        "uptime_s": uptime if running else -1,
        "watchdog": _watchdog_running(),
        "relay": _relay_info(),
        "tunnel": _tunnel_info(),
        "server_log": _tail(HOME / "server.log"),
        "watchdog_log": _tail(HOME / "watchdog.log"),
        "panel_uptime": int(time.time() - START_TS),
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _auth(self):
        cookie = self.headers.get("Cookie") or ""
        hdr = self.headers.get("X-Auth-Token") or ""
        m = re.search(r"auth=([^;]+)", cookie)
        return (TOKEN != "" and hmac.compare_digest(hdr, TOKEN)) or (
            m is not None and hmac.compare_digest(m.group(1), SESSION)
        )

    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_html(self, text):
        body = text.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/status":
            if not self._auth():
                return self._json(401, {"error": "unauthorized"})
            return self._json(200, _status())
        if path == "/":
            if self._auth():
                return self._send_html(_PAGE)
            return self._send_html(_LOGIN_PAGE)
        return self._json(404, {"error": "not found"})

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/login":
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length).decode("utf-8", "replace")
            data = dict(urllib.parse.parse_qsl(body))
            if TOKEN != "" and hmac.compare_digest(data.get("token", ""), TOKEN):
                self.send_response(302)
                self.send_header("Location", "/")
                # Session cookie: never the raw token.
                self.send_header("Set-Cookie", f"auth={SESSION}; Path=/; HttpOnly")
                self.end_headers()
                return
            return self._send_html(_LOGIN_PAGE.replace("{{msg}}", "مفتاح خاطئ"))
        if path in ("/action/start", "/action/restart", "/action/stop"):
            if not self._auth():
                return self._json(401, {"error": "unauthorized"})
            if path == "/action/stop":
                _sh("pkill -f 's8_server[.]py'; pkill -f 'watchdog[.]sh'; true")
            else:
                _sh("bash /data/data/com.termux/files/home/start_server.sh > /dev/null 2>&1")
            time.sleep(1)
            return self._json(200, _status())
        if path in ("/action/tunnel_start", "/action/tunnel_restart"):
            if not self._auth():
                return self._json(401, {"error": "unauthorized"})
            _sh("bash /data/data/com.termux/files/home/tunnel.sh restart > /dev/null 2>&1")
            time.sleep(2)
            return self._json(200, _status())
        if path == "/action/tunnel_stop":
            if not self._auth():
                return self._json(401, {"error": "unauthorized"})
            _sh("bash /data/data/com.termux/files/home/tunnel.sh stop > /dev/null 2>&1")
            time.sleep(1)
            return self._json(200, _status())
        return self._json(404, {"error": "not found"})


_LOGIN_PAGE = """<!doctype html><html dir="rtl" lang="ar"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>لوحة تحكم السيرفر</title>
<style>
body{margin:0;font-family:system-ui,Arial,sans-serif;background:#09090d;color:#eee;display:flex;min-height:100vh;align-items:center;justify-content:center}
.card{background:#14141c;border:1px solid #1d1d28;border-radius:16px;padding:32px;width:min(92vw,380px)}
h1{color:#fff;font-size:22px;margin:0 0 20px;text-align:center}
input{width:100%;box-sizing:border-box;padding:14px;border-radius:10px;border:1px solid #333;background:#1d1d28;color:#fff;font-size:16px;margin-bottom:12px;direction:ltr}
button{width:100%;padding:14px;border:none;border-radius:10px;background:#1e88e5;color:#fff;font-size:17px;font-weight:bold;cursor:pointer}
.err{color:#e53935;text-align:center;margin-bottom:10px}
</style></head><body><div class="card">
<h1>لوحة تحكم السيرفر</h1>
<p style="text-align:center;color:#aaa;margin:0 0 16px">أدخل مفتاح الوصول</p>
{{msg}}
<form method="POST" action="/login"><input type="password" name="token" placeholder="مفتاح الوصول" autofocus>
<button>دخول</button></form>
</div></body></html>"""

_PAGE = """<!doctype html><html dir="rtl" lang="ar"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>لوحة تحكم السيرفر</title>
<style>
:root{--red:#e53935;--blue:#1e88e5;--dark:#09090d;--card:#14141c;--card2:#1d1d28}
body{margin:0;font-family:system-ui,Arial,sans-serif;background:linear-gradient(160deg,#2a070c 0%,#09090d 40%);color:#eee;min-height:100vh}
.wrap{max-width:760px;margin:0 auto;padding:18px}
h1{font-size:22px;margin:6px 0 2px;color:#fff}
.sub{color:#aaa;font-size:13px;margin-bottom:16px}
.row{display:flex;gap:10px;flex-wrap:wrap;margin-bottom:16px}
.btn{flex:1;min-width:130px;padding:20px;border:none;border-radius:14px;font-size:18px;font-weight:bold;color:#fff;cursor:pointer;transition:transform .08s}
.btn:active{transform:scale(.96)}
.btn-start{background:#1e88e5}.btn-stop{background:#e53935}.btn-restart{background:#2a2a38;border:2px solid #1e88e5}
.btn-tun{background:#2e7d32;border:2px solid #66bb6a}.btn-tunoff{background:#6a1b9a;border:2px solid #ab47bc}
a.turl{color:#4fc3f7;text-decoration:none;word-break:break-all}
.card{background:var(--card);border:1px solid var(--card2);border-radius:14px;padding:16px;margin-bottom:12px}
.status{display:flex;align-items:center;gap:10px;font-size:17px}
.dot{width:12px;height:12px;border-radius:50%;background:#666}
.dot.on{background:#43d17b;box-shadow:0 0 8px #43d17b}.dot.off{background:#e53935}
table{width:100%;border-collapse:collapse;font-size:13px}
td,th{padding:6px 8px;border-bottom:1px solid #222;text-align:right;vertical-align:top}
th{color:#aaa;width:130px}
pre{background:#0b0b11;border:1px solid #222;border-radius:10px;padding:10px;font-size:11px;overflow:auto;max-height:180px;color:#9fd}
#log{font-family:monospace}
.tag{display:inline-block;padding:3px 10px;border-radius:20px;font-size:12px;margin:2px}
.tag.on{background:#14351f;color:#43d17b}.tag.off{background:#3a1416;color:#e53935}
</style></head><body><div class="wrap">
<h1>لوحة تحكم السيرفر</h1>
<div class="sub">S8 · ترجمة الفيديو والمستندات · <span id="ptime"></span></div>

<div class="row">
<button class="btn btn-start" onclick="act('start')">▶ تشغيل</button>
<button class="btn btn-stop" onclick="act('stop')">■ إيقاف</button>
<button class="btn btn-restart" onclick="act('restart')">↻ إعادة تشغيل</button>
</div>

<div class="row">
<button class="btn btn-tun" onclick="tun('start')">🌐 تشغيل النفق</button>
<button class="btn btn-tunoff" onclick="tun('stop')">🌐 إيقاف النفق</button>
</div>

<div class="card status"><span class="dot" id="dot"></span><span id="st">جاري التحميل...</span></div>

<div class="card"><table>
<tr><th>الرابط</th><td dir="ltr">http://172.16.1.192:8001</td></tr>
<tr><th>الحالة</th><td id="st2">-</td></tr>
<tr><th>وقت التشغيل</th><td id="up">-</td></tr>
<tr><th>الـ Watchdog</th><td id="wd">-</td></tr>
<tr><th>الـ Relay</th><td id="rl">-</td></tr>
</table></div>

<div class="card"><b style="font-size:14px">النفق العام (Cloudflare)</b><table>
<tr><th>الحالة</th><td id="tun_st">-</td></tr>
<tr><th>الرابط</th><td id="tun_url" dir="ltr">-</td></tr>
<tr><th>السجل</th><td><pre id="tun_log">...</pre></td></tr>
</table></div>

<div class="card"><b style="font-size:14px">سجل السيرفر</b><pre id="log">...</pre></div>

<script>
function fmt(s){if(s<0)return 'متوقف';const h=Math.floor(s/3600),m=Math.floor(s%3600/60),x=Math.floor(s%60);return h+'س '+m+'د '+x+'ث'}
async function refresh(){
 try{
  const r=await fetch('/status',{credentials:'same-origin'});
  if(r.status===401){location.reload();return}
  const d=await r.json();
  const on=d.running;
  document.getElementById('dot').className='dot '+(on?'on':'off');
  document.getElementById('st').textContent=on?'السيرفر شغال':'السيرفر متوقف';
  document.getElementById('st2').innerHTML=on?'<span class="tag on">شغال</span>':'<span class="tag off">متوقف</span>';
  document.getElementById('up').textContent=fmt(d.uptime_s);
  document.getElementById('wd').textContent=d.watchdog?'مفعل':'معطل';
  const rl=d.relay?('('+((d.relay.hosts||[]).join('، ')||'لا يوجد')+' · '+(d.relay.last_error||'سليم')+')'):'غير متاح';
  document.getElementById('rl').textContent=rl;
  document.getElementById('log').textContent=(d.server_log||[]).slice(-20).join('\\n');
  document.getElementById('ptime').textContent='اللوحة منذ '+fmt(d.panel_uptime);
  const t=d.tunnel||{};
  document.getElementById('tun_st').innerHTML=t.running?'<span class="tag on">شغال</span>':'<span class="tag off">متوقف</span>';
  const u=t.url||'';
  const ue=document.getElementById('tun_url');
  if(u){ue.innerHTML='<a class="turl" href="'+u+'" target="_blank">'+u+'</a>'}
  else{ue.textContent=t.running?'جاري الإنشاء...':'لا يوجد رابط'}
  document.getElementById('tun_log').textContent=(t.log||[]).slice(-8).join('\\n');
 }catch(e){document.getElementById('st').textContent='تعذر الاتصال باللوحة'}
}
async function tun(a){
 const b=[...document.querySelectorAll('button')];b.forEach(x=>x.disabled=true);
 document.getElementById('tun_st').innerHTML='... جاري التنفيذ';
 try{
  const r=await fetch('/action/tunnel_'+a,{method:'POST',credentials:'same-origin'});
  if(r.status===401){location.reload();return}
  await refresh();
 }catch(e){document.getElementById('tun_st').textContent='فشل التنفيذ'}
 b.forEach(x=>x.disabled=false);
}
async function act(a){
 const b=[...document.querySelectorAll('button')];b.forEach(x=>x.disabled=true);
 document.getElementById('st').textContent='... جاري التنفيذ';
 try{
  const r=await fetch('/action/'+a,{method:'POST',credentials:'same-origin'});
  if(r.status===401){location.reload();return}
  await refresh();
 }catch(e){document.getElementById('st').textContent='فشل التنفيذ'}
 b.forEach(x=>x.disabled=false);
}
refresh();setInterval(refresh,3000);
</script>
</div></body></html>"""


def _supervisor():
    while True:
        time.sleep(20)
        try:
            running, _ = _running()
            if not running:
                _sh("bash /data/data/com.termux/files/home/start_server.sh > /dev/null 2>&1")
        except Exception:
            pass


def main():
    pid_file = HOME / "control.pid"
    if pid_file.exists():
        try:
            old = int(pid_file.read_text().strip())
            os.kill(old, 0)
            sys.exit(0)
        except (ValueError, OSError, ProcessLookupError):
            pass
    pid_file.write_text(str(os.getpid()))
    threading.Thread(target=_supervisor, daemon=True).start()
    ThreadingHTTPServer.allow_reuse_address = True
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    with open(HOME / "control.log", "a") as f:
        f.write(f"[panel {time.strftime('%H:%M:%S')}] listening :{PORT} pid={os.getpid()}\n")
    try:
        srv.serve_forever()
    finally:
        pid_file.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
