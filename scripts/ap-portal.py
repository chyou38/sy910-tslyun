#!/usr/bin/env python3
"""配网 AP 的欢迎页: 手机连上 SY910-Setup 后访问 http://192.168.4.1 就会被带到后台。
用法: ap-portal.py 192.168.4.1
"""
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

IP = sys.argv[1] if len(sys.argv) > 1 else "192.168.4.1"
PANEL = f"http://{IP}/"

BODY = f"""<!doctype html><html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>SY910 配网</title>
<style>
body{{margin:0;background:#0e0f13;color:#e8eaef;font:16px/1.6 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;
display:flex;min-height:100vh;align-items:center;justify-content:center;padding:24px;box-sizing:border-box}}
.card{{max-width:420px;width:100%;background:#171922;border:1px solid #262a36;border-radius:16px;padding:24px}}
h1{{font-size:20px;margin:0 0 6px}}
p{{color:#9aa3b5;margin:8px 0}}
a.btn{{display:block;text-align:center;margin-top:18px;background:#e5484d;color:#fff;text-decoration:none;
padding:14px;border-radius:12px;font-weight:600}}
code{{background:#0e0f13;padding:2px 6px;border-radius:6px;color:#c8d0e0}}
</style></head><body><div class="card">
<h1>SY910 配网模式</h1>
<p>盒子没连上原来的网络，已自己开了个热点给手机接入。</p>
<p>当前热点：<code>SY910-Setup</code><br>地址：<code>{IP}</code></p>
<p>点下面按钮进后台，在「设置 → 无线」里扫一下新位置的 Wi-Fi，输密码连上即可。</p>
<a class="btn" href="{PANEL}">进入后台管理</a>
</div></body></html>"""


class H(BaseHTTPRequestHandler):
    def _send(self, code, body=b"", ctype="text/html; charset=utf-8"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    # Apple / Android / Windows 的联网探测路径: 一律回欢迎页 (200 + 非 "Success" 内容),
    # 系统据此判定"这是需要登录的 Wi-Fi", 自动弹出 CNA / 登录页
    PROBES = ("/hotspot-detect.html", "/library/test/success.html", "/success.txt",
              "/hotspot-detect", "/generate_204", "/gen_204", "/connecttest.txt",
              "/ncsi.txt", "/redirect", "/canonical.html")

    def do_GET(self):
        path = self.path.split("?")[0]
        if path.startswith("/favicon"):
            return self._send(404)
        if path in self.PROBES or path == "/":
            return self._send(200, BODY.encode())
        # 其它任意路径(域名已全被解析到本机): 直接 302 回欢迎页, 手机浏览器也会被带过来
        self.send_response(302)
        self.send_header("Location", f"http://{IP}/")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_HEAD(self):
        self._send(200)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    # 80 端口可能已被 sentry-viewer 占用; 抢不到就安静退出, 面板本身仍可在 80 访问,
    # 不要让配网 AP 因为门户进程崩溃而反复重启。
    port = int(os.environ.get("TSF_AP_PORTAL_PORT", "80") or 80)
    try:
        ThreadingHTTPServer(("0.0.0.0", port), H).serve_forever()
    except OSError as ex:
        print("ap-portal disabled: port %d unavailable (%s)" % (port, ex), flush=True)
