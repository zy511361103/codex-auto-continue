# -*- coding: utf-8 -*-
"""Codex 定时续跑 Web 服务（宿主 service 型模块入口）。

只监听 127.0.0.1；浏览器界面控制，不弹独立窗口。
后端全部复用 Invoke-CodexContinue.ps1 的 JSON 开关，不重复实现业务逻辑。
"""
import json
import os
import re
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs

BASE = Path(__file__).resolve().parent
CORE = BASE / "Invoke-CodexContinue.ps1"
LOGS = BASE / "logs"
WEB = BASE / "web"
SETTINGS = BASE / "gui-settings.json"
RUN_RX = re.compile(r"^\d{8}-\d{6}_[0-9a-f]{8}\.log$")
SERVICE = "codex-auto-continue"

if os.name == "nt":
    _pwsh = Path(os.environ.get("LOCALAPPDATA", "")) / "Microsoft" / "WindowsApps" / "pwsh.exe"
    PWSH = str(_pwsh) if _pwsh.is_file() else "pwsh.exe"
    NO_WINDOW = subprocess.CREATE_NO_WINDOW
else:
    PWSH = "pwsh"
    NO_WINDOW = 0

CORE_LOCK = threading.Lock()
SET_LOCK = threading.Lock()
STATE = {"data": None, "error": "", "ts": 0.0}
NOW_PROCS = {}
NOW_LOCK = threading.Lock()

DEFAULT_SETTINGS = {
    "Session": "", "Mode": "Inherit", "Message": "继续任务",
    "Wake": True, "LastSeenRun": "", "RetainDays": 30,
}


def load_settings():
    with SET_LOCK:
        data = dict(DEFAULT_SETTINGS)
        try:
            data.update(json.loads(SETTINGS.read_text(encoding="utf-8-sig")))
        except Exception:
            pass
        return data


def save_settings(patch):
    with SET_LOCK:
        data = dict(DEFAULT_SETTINGS)
        try:
            data.update(json.loads(SETTINGS.read_text(encoding="utf-8-sig")))
        except Exception:
            pass
        for k in DEFAULT_SETTINGS:
            if k in patch:
                data[k] = patch[k]
        SETTINGS.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        return data


def run_core(args, timeout=180):
    cmd = [PWSH, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(CORE)] + list(args) + ["-LogDir", str(LOGS)]
    with CORE_LOCK:
        p = subprocess.run(cmd, cwd=str(BASE), capture_output=True, timeout=timeout,
                           creationflags=NO_WINDOW)
    out = p.stdout.decode("utf-8", errors="replace")
    err = p.stderr.decode("utf-8", errors="replace")
    return p.returncode, out, err


def refresh_state():
    try:
        code, out, err = run_core(["-StateJson"], timeout=120)
        if code == 0 and out.strip():
            STATE["data"] = json.loads(out)
            STATE["error"] = ""
        else:
            STATE["error"] = (err or out or "state exit %d" % code).strip()[:500]
    except Exception as exc:
        STATE["error"] = str(exc)[:500]
    STATE["ts"] = time.time()


def state_loop():
    while True:
        refresh_state()
        time.sleep(2.0)


def now_running():
    with NOW_LOCK:
        for pid in list(NOW_PROCS):
            if NOW_PROCS[pid].poll() is not None:
                del NOW_PROCS[pid]
        if NOW_PROCS:
            return True
    data = STATE["data"] or {}
    for t in data.get("任务") or []:
        if str(t.get("状态")) == "Running":
            return True
    return False


def run_key(log_path):
    return Path(str(log_path)).name


def unread_keys(data, settings):
    seen = str(settings.get("LastSeenRun") or "")
    keys = []
    for r in data.get("记录") or []:
        k = run_key(r.get("日志"))
        if RUN_RX.match(k) and k > seen and str(r.get("状态")) != "运行中":
            keys.append(k)
    return keys


def safe_log_path(name):
    name = str(name or "")
    if not RUN_RX.match(name):
        return None
    p = (LOGS / name).resolve()
    if p.parent != LOGS.resolve():
        return None
    return p


def tail_text(path, limit=2 * 1024 * 1024):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(size - limit if size > limit else 0)
            return f.read().decode("utf-8", errors="replace")
    except Exception:
        return ""


class Handler(BaseHTTPRequestHandler):
    server_version = "CodexContinueWeb/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body, ensure_ascii=False)
        raw = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _json_body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > 1_000_000:
            return {}
        try:
            return json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return {}

    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        if u.path in ("/", "/index.html"):
            return self._send(200, (WEB / "index.html").read_bytes(), "text/html; charset=utf-8")
        if u.path == "/app.js":
            return self._send(200, (WEB / "app.js").read_bytes(), "application/javascript; charset=utf-8")
        if u.path == "/tokens.css":
            return self._send(200, (WEB / "tokens.css").read_bytes(), "text/css; charset=utf-8")
        if u.path == "/api/health":
            return self._send(200, {"ok": True, "service": SERVICE, "running": now_running()})
        if u.path == "/api/state":
            settings = load_settings()
            data = STATE["data"] or {}
            return self._send(200, {
                "会话": data.get("会话") or [], "任务": data.get("任务") or [],
                "记录": data.get("记录") or [], "限额": data.get("限额"),
                "settings": settings, "unread": unread_keys(data, settings),
                "now_running": now_running(), "error": STATE["error"],
                "ts": STATE["ts"],
            })
        if u.path == "/api/settings":
            return self._send(200, load_settings())
        if u.path in ("/api/log", "/api/reply"):
            p = safe_log_path((q.get("name") or [""])[0])
            if p is None:
                return self._send(400, {"error": "非法记录名"})
            if u.path == "/api/reply":
                p = p.with_name(p.name[:-4] + ".last-message.txt")
            if not p.is_file():
                return self._send(200, {"text": "", "missing": True})
            return self._send(200, {"text": tail_text(p)})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        body = self._json_body()
        if u.path == "/api/register" or u.path == "/api/reschedule":
            session = str(body.get("session") or "").strip()
            if not session:
                return self._send(400, {"error": "请先选择会话"})
            at = str(body.get("at") or "").strip()
            if u.path == "/api/reschedule":
                at = self._reschedule_time()
            if not at:
                return self._send(400, {"error": "请设置执行时间"})
            mode = str(body.get("mode") or "Inherit")
            message = str(body.get("message") or "继续任务")
            if '"' in message:
                return self._send(400, {"error": "提示词里不能包含英文双引号"})
            args = ["-Session", session, "-At", at, "-Mode", mode, "-Message", message]
            if body.get("wake"):
                args.append("-WakeToRun")
            try:
                code, out, err = run_core(args, timeout=120)
            except Exception as exc:
                return self._send(500, {"error": str(exc)})
            if code == 0:
                save_settings({"Session": session, "Mode": mode, "Message": message,
                               "Wake": bool(body.get("wake"))})
            return self._send(200, {"code": code, "output": out, "error": err})
        if u.path == "/api/cancel":
            task = str(body.get("task") or "")
            if not task.startswith("CodexContinue_"):
                return self._send(400, {"error": "非法任务名"})
            code, out, err = run_core(["-Cancel", "-TaskName", task], timeout=120)
            return self._send(200, {"code": code, "output": out, "error": err})
        if u.path == "/api/precheck":
            session = str(body.get("session") or "").strip()
            if not session:
                return self._send(400, {"error": "请先选择会话"})
            code, out, err = run_core(["-PreCheck", "-Session", session, "-Json"], timeout=180)
            try:
                data = json.loads(out)
            except Exception:
                data = None
            return self._send(200, {"code": code, "data": data, "output": out, "error": err})
        if u.path == "/api/now":
            session = str(body.get("session") or "").strip()
            if not session:
                return self._send(400, {"error": "请先选择会话"})
            mode = str(body.get("mode") or "Inherit")
            message = str(body.get("message") or "继续任务")
            cmd = [PWSH, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(CORE),
                   "-Session", session, "-Now", "-Mode", mode, "-Message", message,
                   "-LogDir", str(LOGS)]
            p = subprocess.Popen(cmd, cwd=str(BASE), stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, creationflags=NO_WINDOW)
            with NOW_LOCK:
                NOW_PROCS[p.pid] = p
            save_settings({"Session": session, "Mode": mode, "Message": message})
            return self._send(200, {"ok": True, "pid": p.pid})
        if u.path == "/api/quit":
            name = "CodexContinueWebQuit_" + time.strftime("%Y%m%d_%H%M%S")
            code, out, err = run_core(["-QuitDesktop", "-TaskName", name], timeout=180)
            return self._send(200, {"code": code, "output": out, "error": err})
        if u.path == "/api/quota":
            data = STATE["data"] or {}
            q = data.get("限额")
            fill = ""
            if q:
                epoch = int(q.get("重置epoch") or 0)
                base = max(epoch, int(time.time()))
                fill = time.strftime("%Y-%m-%d %H:%M", time.localtime(base + 300))
            return self._send(200, {"quota": q, "fill": fill})
        if u.path == "/api/runs/delete":
            p = safe_log_path(body.get("name"))
            if p is None:
                return self._send(400, {"error": "非法记录名"})
            for target in (p, p.with_name(p.name[:-4] + ".last-message.txt")):
                try:
                    target.unlink(missing_ok=True)
                except Exception:
                    pass
            return self._send(200, {"ok": True})
        if u.path == "/api/runs/clear":
            n = 0
            for f in LOGS.glob("*.log"):
                if RUN_RX.match(f.name):
                    try:
                        f.unlink(missing_ok=True)
                        f.with_name(f.name[:-4] + ".last-message.txt").unlink(missing_ok=True)
                        n += 1
                    except Exception:
                        pass
            return self._send(200, {"ok": True, "deleted": n})
        if u.path == "/api/settings":
            return self._send(200, save_settings(body))
        if u.path == "/api/shutdown":
            self._send(200, {"ok": True})
            threading.Thread(target=self.server.shutdown, daemon=True).start()
            return
        return self._send(404, {"error": "not found"})

    def _reschedule_time(self):
        data = STATE["data"] or {}
        q = data.get("限额")
        now = int(time.time())
        if q and int(q.get("重置epoch") or 0) > now:
            base = int(q["重置epoch"])
        else:
            base = now + 1800
        return time.strftime("%Y-%m-%d %H:%M", time.localtime(base + 300))


def main():
    port = int(os.environ.get("MODULE_PORT") or 7868)
    LOGS.mkdir(exist_ok=True)
    try:
        httpd = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    except OSError as exc:
        print("端口 %d 不可用（可能已有实例）：%s" % (port, exc))
        return 1
    httpd.daemon_threads = True
    threading.Thread(target=state_loop, daemon=True).start()
    print("Codex 定时续跑 Web 服务已启动：http://127.0.0.1:%d" % port)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())