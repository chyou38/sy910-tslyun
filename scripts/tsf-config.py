#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SY910 / tesla-sentry 配置的导入、导出、出厂重置与手动回滚。

用法:
  tsf-config.py export [--out PATH] [--password-stdin] [--created TIME]
                                                       导出全量用户配置
  tsf-config.py import PATH [--dry-run] [--password-stdin]
                                                       导入配置包(支持旧 JSON/新 .tsfbak)
  tsf-config.py reset --level 1|2 [--yes]              恢复出厂
  tsf-config.py rollback                                手动回滚

设计口径:
  * 新版全量包包含用户配置与凭证: 登录口令、WiFi/AP/热点密码、
    Tailscale key/身份、飞书 app_id/app_secret/群 id、云盘上传状态等。
  * 全量包只给用户本人本地保存, 默认用口令加密 (AES-256-CBC + HMAC-SHA256,
    PBKDF2-HMAC-SHA256 派生), 不落明文文件。
  * 设备路径 / 挂载 / loop / 盘 UUID / modprobe 参数 / systemd 顺序 不进包。
"""

import argparse
import base64
import configparser
import datetime
import glob
import hashlib
import hmac
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tarfile

SCHEMA = 1                 # 旧版结构化包
FULL_SCHEMA = 2            # 全量本地包 (含凭证)
ENC_SCHEMA = 1
ENC_ITER = 200000
FULL_MODE = "full-local"

ROOT = os.environ.get("TSF_CFG_ROOT", "")


def _p(path):
    return os.path.join(ROOT, path.lstrip("/")) if ROOT else path


CONF = _p("/etc/tesla-sentry.conf")
CONF_DIR = _p("/etc/tesla-sentry")
SETTINGS = _p("/opt/tesla-sentry/settings.json")
BRAND_DIR = _p("/opt/tesla-sentry/brand")
AP_JSON = _p("/opt/tesla-sentry/ap.json")
HOTSPOT = os.path.join(CONF_DIR, "hotspot.json")
CLOUD = os.path.join(CONF_DIR, "cloud.json")
CLOUD_UPLOAD = os.path.join(CONF_DIR, "cloud_upload.json")
TAILSCALE_KEY = os.path.join(CONF_DIR, "tailscale.key")
TAILSCALE_STATE = _p("/var/lib/tailscale/tailscaled.state")
POWERKEY = _p("/opt/tesla-sentry/powerkey.json")
NOTIFY = _p("/opt/tesla-sentry/notify.json")
AUTH = _p("/opt/tesla-sentry/auth.conf")
BRAND_DIR = _p("/opt/tesla-sentry/brand")
SKIN_DIR = _p("/opt/tesla-sentry/skins")
CACHE_DIR = _p("/opt/tesla-sentry/cache")
TAILSCALE_DIR = _p("/var/lib/tailscale")
NMDIR = os.environ.get("TSF_NM_DIR") or _p("/etc/NetworkManager/system-connections")
BACKUP_DIR = _p("/root/config-backup")
VIEWER = "sentry-viewer"

BEHAVIOR = [
    "TSF_PORT", "TSF_IDLE", "TSF_USB_TIMEOUT",
    "TSF_RECENT_ROLL_MIN", "TSF_RECENT_KEEP_MIN",
    "TSF_BOX_KEEP_DAYS", "TSF_BOX_MAX_GB",
    "TSF_FREE_MIN_MB", "TSF_FREE_TARGET_MB",
    "TSF_RES_MAX_MB", "TSF_LIVE_INTERVAL", "TSF_PREWARM",
]
SETTINGS_KEYS = ["auto_update", "ui_style"]
BRAND_KEYS = ["brand_name", "brand_logo"]
AP_KEYS = ["ssid", "psk", "channel"]
HOTSPOT_KEYS = ["enabled", "ssid", "pass", "band", "nat"]
CLOUD_KEYS = {"aliyun": ["enabled", "dir", "auto"], "tailscale": ["enabled"]}
NOTIFY_KEYS = ["enabled", "mode", "delay", "media", "quality", "vdur", "boot_push"]
NOTIFY_SECRET_KEYS = ["webhook", "app_id", "app_secret", "receive_id", "receive_id_type", "public_url"]
NO_RESTART = False

# 全量包里的固定用户配置文件。id -> (路径, 默认权限, 编码)
FULL_FILES = [
    ("settings.json", SETTINGS, 0o644, "text"),
    ("auth.conf", AUTH, 0o600, "text"),
    ("ap.json", AP_JSON, 0o644, "text"),
    ("notify.json", NOTIFY, 0o600, "text"),
    ("tesla-sentry.conf", CONF, 0o644, "text"),
    ("hotspot.json", HOTSPOT, 0o600, "text"),
    ("cloud.json", CLOUD, 0o644, "text"),
    ("cloud_upload.json", CLOUD_UPLOAD, 0o600, "text"),
    ("tailscale.key", TAILSCALE_KEY, 0o600, "text"),
    ("tailscale.state", TAILSCALE_STATE, 0o600, "base64"),
    ("powerkey.json", POWERKEY, 0o644, "text"),
]
FULL_MAP = {name: (path, mode, enc) for name, path, mode, enc in FULL_FILES}

DEFAULTS = {
    "ap": {"ssid": "SY910-Setup", "psk": "244466666", "channel": 6},
    "hotspot": {"enabled": True, "ssid": "SY910", "pass": "244466666", "band": "5", "nat": True},
    "notify": {"enabled": False, "mode": "dm", "delay": 5, "media": "merge6",
               "quality": "orig", "vdur": 30, "boot_push": True},
    "settings": {"auto_update": False, "ui_style": "apple"},
}
AUTH_DEFAULT_USER = "admin"
AUTH_DEFAULT_PASS = "admin123"


def sh(cmd, timeout=25):
    try:
        return subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout).stdout.strip()
    except Exception:
        return ""


def load_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return dict(default or {})


def save_json(path, obj, mode=0o600):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1)
        f.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def read_conf():
    out = {}
    try:
        with open(CONF, encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                out[k.strip()] = v.strip()
    except Exception:
        pass
    return out


def write_conf_key(key, val):
    try:
        with open(CONF, encoding="utf-8", errors="ignore") as f:
            lines = f.readlines()
    except Exception:
        lines = []
    pat = re.compile(r"^\s*" + re.escape(key) + r"\s*=")
    done = False
    for i, line in enumerate(lines):
        if pat.match(line):
            lines[i] = "%s=%s\n" % (key, val)
            done = True
            break
    if not done:
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += "\n"
        lines.append("%s=%s\n" % (key, val))
    tmp = CONF + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.writelines(lines)
    os.replace(tmp, CONF)


def nm_profiles():
    out = []
    for p in sorted(glob.glob(os.path.join(NMDIR, "*.nmconnection"))):
        cp = configparser.RawConfigParser(strict=False)
        try:
            cp.read(p, encoding="utf-8")
        except Exception:
            continue
        if cp.get("connection", "type", fallback="") != "wifi":
            continue
        sec = {}
        if cp.has_section("wifi-security"):
            sec = dict(cp.items("wifi-security"))
        out.append({
            "file": os.path.basename(p),
            "ssid": cp.get("wifi", "ssid", fallback=""),
            "psk": sec.get("psk", ""),
            "hidden": cp.get("wifi", "hidden", fallback="false").lower() == "true",
            "autoconnect": cp.get("connection", "autoconnect", fallback="true").lower() == "true",
            "priority": int(cp.get("connection", "autoconnect-priority", fallback="0") or 0),
        })
    return out


def app_version():
    try:
        with open("/opt/tesla-sentry/version.json", encoding="utf-8") as f:
            return json.load(f).get("version", "")
    except Exception:
        return ""


def _now():
    return datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def _created(value):
    value = str(value or "").strip()
    if re.fullmatch(r"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}", value):
        return value
    return _now()


def _b64e(raw):
    return base64.b64encode(raw).decode("ascii")


def _b64d(text):
    return base64.b64decode(str(text).encode("ascii"), validate=True)


def _nm_text_is_wifi(text):
    cp = configparser.RawConfigParser(strict=False)
    try:
        cp.read_string(text)
    except Exception:
        return False
    return cp.get("connection", "type", fallback="") == "wifi"


def _nm_file_is_wifi(path):
    try:
        with open(path, encoding="utf-8", errors="ignore") as f:
            return _nm_text_is_wifi(f.read())
    except OSError:
        return False


def _nm_item_is_wifi(item):
    raw = item.get("data") or ""
    try:
        if item.get("encoding") == "base64":
            text = _b64d(raw).decode("utf-8", "ignore")
        else:
            text = str(raw)
    except Exception:
        return False
    return _nm_text_is_wifi(text)


def _read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


def _write_bytes(path, data, mode=0o600):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def _file_item(path, mode, enc):
    raw = _read_bytes(path)
    if enc == "text":
        try:
            return {"encoding": "text", "mode": mode, "data": raw.decode("utf-8")}
        except UnicodeDecodeError:
            pass
    return {"encoding": "base64", "mode": mode, "data": _b64e(raw)}


def build_full_package(created=None):
    """把当前全部用户配置和凭证打包; 只用于本机/个人备份。"""
    files = {}
    for name, path, mode, enc in FULL_FILES:
        if os.path.isfile(path):
            files[name] = _file_item(path, mode, enc)

    brand = []
    if os.path.isdir(BRAND_DIR):
        for p in sorted(glob.glob(os.path.join(BRAND_DIR, "*"))):
            if os.path.isfile(p):
                brand.append({
                    "name": os.path.basename(p),
                    **_file_item(p, 0o644, "base64"),
                })

    wifi = []
    for p in sorted(glob.glob(os.path.join(NMDIR, "*.nmconnection"))):
        if os.path.isfile(p):
            wifi.append({
                "name": os.path.basename(p),
                "wifi": _nm_file_is_wifi(p),
                **_file_item(p, 0o600, "text"),
            })

    return {
        "meta": {
            "schema": FULL_SCHEMA,
            "mode": FULL_MODE,
            "app_version": app_version(),
            "created": _created(created),
            "board": sh("cat /proc/device-tree/model 2>/dev/null") or "SY910",
            "contains_credentials": True,
            "contains": {
                "auth": "auth.conf" in files,
                "notify": "notify.json" in files,
                "cloud": "cloud.json" in files,
                "cloud_auth": "cloud_upload.json" in files,
                "tailscale": "tailscale.key" in files or "tailscale.state" in files,
                "tailscale_key": "tailscale.key" in files,
                "tailscale_state": "tailscale.state" in files,
                "wifi": any(w.get("wifi") for w in wifi),
                "brand": bool(brand),
            },
        },
        "files": files,
        "brand": brand,
        "wifi": wifi,
    }


# ---------------- 口令加密 / 解密 ----------------

def _password_stdin():
    pw = sys.stdin.readline().rstrip("\r\n")
    if len(pw) < 8:
        raise ValueError("口令至少 8 位")
    if len(pw) > 256:
        raise ValueError("口令过长")
    return pw


def _derive(pw, salt, iterations):
    dk = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), salt, iterations, dklen=64)
    return dk[:32], dk[32:]


def _openssl_crypt(data, key, iv, decrypt=False):
    cmd = ["openssl", "enc", "-aes-256-cbc", "-K", key.hex(), "-iv", iv.hex(), "-nosalt"]
    if decrypt:
        cmd.append("-d")
    p = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise ValueError("加解密失败")
    return p.stdout


def _mac_input(iterations, salt, iv, ciphertext):
    return (b"tsf-config-enc|1|" + str(iterations).encode("ascii") + b"|" +
            salt + b"|" + iv + b"|" + ciphertext)


def encrypt_package(pkg, password):
    raw = json.dumps(pkg, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    salt = os.urandom(16)
    iv = os.urandom(16)
    enc_key, mac_key = _derive(password, salt, ENC_ITER)
    ciphertext = _openssl_crypt(raw, enc_key, iv)
    mac = hmac.new(mac_key, _mac_input(ENC_ITER, salt, iv, ciphertext), hashlib.sha256).digest()
    return {
        "format": "tsf-config-enc",
        "version": ENC_SCHEMA,
        "cipher": "AES-256-CBC+HMAC-SHA256",
        "kdf": {"name": "PBKDF2-HMAC-SHA256", "iterations": ENC_ITER},
        "salt": _b64e(salt),
        "iv": _b64e(iv),
        "data": _b64e(ciphertext),
        "mac": _b64e(mac),
        "meta": {
            "created": (pkg.get("meta") or {}).get("created") or _now(),
            "app_version": (pkg.get("meta") or {}).get("app_version") or "",
            "board": (pkg.get("meta") or {}).get("board") or "SY910",
            "schema": FULL_SCHEMA,
            "contains": (pkg.get("meta") or {}).get("contains") or {},
        },
    }


def is_encrypted(obj):
    return isinstance(obj, dict) and obj.get("format") == "tsf-config-enc"


def decrypt_envelope(env, password):
    if not is_encrypted(env) or int(env.get("version") or 0) != ENC_SCHEMA:
        raise ValueError("不是受支持的加密备份")
    kdf = env.get("kdf") or {}
    iterations = int(kdf.get("iterations") or 0)
    if kdf.get("name") != "PBKDF2-HMAC-SHA256" or not (100000 <= iterations <= 1000000):
        raise ValueError("不支持的密钥派生参数")
    try:
        salt = _b64d(env.get("salt"))
        iv = _b64d(env.get("iv"))
        ciphertext = _b64d(env.get("data"))
        mac = _b64d(env.get("mac"))
    except Exception:
        raise ValueError("备份文件格式损坏")
    if len(salt) != 16 or len(iv) != 16:
        raise ValueError("备份文件格式损坏")
    enc_key, mac_key = _derive(password, salt, iterations)
    want = hmac.new(mac_key, _mac_input(iterations, salt, iv, ciphertext), hashlib.sha256).digest()
    if not hmac.compare_digest(want, mac):
        raise ValueError("口令错误或备份文件被改动")
    raw = _openssl_crypt(ciphertext, enc_key, iv, decrypt=True)
    try:
        pkg = json.loads(raw.decode("utf-8"))
    except Exception:
        raise ValueError("解密后的配置包损坏")
    if not isinstance(pkg, dict):
        raise ValueError("解密后的配置包损坏")
    return pkg


# ---------------- 导出 ----------------

def cmd_export(args):
    pkg = build_full_package(created=getattr(args, "created", ""))
    encrypted = bool(getattr(args, "password_stdin", False))
    if encrypted:
        try:
            pw = _password_stdin()
            env = encrypt_package(pkg, pw)
        except ValueError as e:
            print(json.dumps({"ok": False, "err": str(e)}, ensure_ascii=False))
            return 2
        out = args.out or "/tmp/tsf-config-%s.tsfbak" % datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        _write_bytes(out, (json.dumps(env, ensure_ascii=False, indent=1) + "\n").encode("utf-8"), 0o600)
        print(json.dumps({"ok": True, "mode": "full-local-encrypted", "path": out,
                          "bytes": os.path.getsize(out), "wifi": len(pkg.get("wifi") or []),
                          "files": len(pkg.get("files") or {})}, ensure_ascii=False))
        return 0

    out = args.out or "/tmp/tsf-config-%s.json" % datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    _write_bytes(out, (json.dumps(pkg, ensure_ascii=False, indent=1) + "\n").encode("utf-8"), 0o600)
    print(json.dumps({"ok": True, "mode": "full-local-plain", "path": out,
                      "bytes": os.path.getsize(out), "wifi": len(pkg.get("wifi") or []),
                      "files": len(pkg.get("files") or {})}, ensure_ascii=False))
    return 0


# ---------------- 导入 ----------------

def backup_current(tag="pre-import"):
    os.makedirs(BACKUP_DIR, exist_ok=True)
    d = os.path.join(BACKUP_DIR, "%s-%s" % (tag, datetime.datetime.now().strftime("%Y%m%d-%H%M%S")))
    os.makedirs(d, exist_ok=True)
    fixed = (CONF, SETTINGS, AP_JSON, HOTSPOT, CLOUD, CLOUD_UPLOAD, NOTIFY, AUTH,
             TAILSCALE_KEY, TAILSCALE_STATE, POWERKEY)
    for src in fixed:
        if os.path.exists(src):
            shutil.copy2(src, os.path.join(d, os.path.basename(src)))
    if os.path.isdir(NMDIR):
        shutil.copytree(NMDIR, os.path.join(d, "system-connections"), dirs_exist_ok=True)
    if os.path.isdir(BRAND_DIR):
        shutil.copytree(BRAND_DIR, os.path.join(d, "brand"), dirs_exist_ok=True)
    olds = sorted(glob.glob(os.path.join(BACKUP_DIR, "*")), key=os.path.getmtime)
    for p in olds[:-5]:
        shutil.rmtree(p, ignore_errors=True)
    return d


def dhcp_hostname():
    """路由器上显示的 DHCP 主机名: SY910-<wlan0 MAC 后 6 位>"""
    try:
        mac = open("/sys/class/net/wlan0/address", encoding="utf-8").read().strip()
    except OSError:
        mac = ""
    suffix = re.sub(r"[^0-9A-Fa-f]", "", mac)[-6:].upper()
    return "SY910-" + suffix if suffix else "SY910"


def write_wifi(entries, dry=False):
    written = []
    if dry:
        return ["dry:" + (e.get("ssid") or "") for e in entries]
    for p in glob.glob(os.path.join(NMDIR, "*.nmconnection")):
        cp = configparser.RawConfigParser(strict=False)
        try:
            cp.read(p, encoding="utf-8")
        except Exception:
            continue
        if cp.get("connection", "type", fallback="") == "wifi":
            os.unlink(p)
    import uuid
    for e in entries:
        ssid = (e.get("ssid") or "").strip()
        if not ssid:
            continue
        psk = e.get("psk") or ""
        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", ssid)
        path = os.path.join(NMDIR, "%s.nmconnection" % safe)
        body = [
            "[connection]", "id=%s" % ssid, "uuid=%s" % uuid.uuid4(),
            "type=wifi", "interface-name=wlan0",
            "autoconnect=%s" % ("true" if e.get("autoconnect", True) else "false"),
            "autoconnect-priority=%d" % int(e.get("priority") or 0), "",
            "[wifi]", "mode=infrastructure", "ssid=%s" % ssid,
            "hidden=%s" % ("true" if e.get("hidden") else "false"), "",
        ]
        if psk:
            body += ["[wifi-security]", "key-mgmt=wpa-psk", "psk=%s" % psk, ""]
        else:
            body += ["[wifi-security]", "auth-alg=open", "key-mgmt=none", ""]
        body += ["[ipv4]", "method=auto", "dhcp-send-hostname=true",
                 "dhcp-hostname=%s" % dhcp_hostname(), "", "[ipv6]",
                 "addr-gen-mode=default", "method=auto", ""]
        with open(path, "w", encoding="utf-8") as f:
            f.write("\n".join(body))
        os.chmod(path, 0o600)
        written.append(ssid)
    return written


def _apply_full(pkg, path, dry, warns):
    want = int((pkg.get("meta") or {}).get("schema") or 0)
    if want != FULL_SCHEMA or pkg.get("meta", {}).get("mode") != FULL_MODE:
        return {"ok": False, "err": "不是受支持的全量配置包"}, 2
    files = pkg.get("files") or {}
    if not isinstance(files, dict):
        return {"ok": False, "err": "files 字段损坏"}, 2
    wifi = pkg.get("wifi")
    has_wifi = isinstance(wifi, list)
    wifi_count = sum(1 for w in (wifi or []) if _nm_item_is_wifi(w))
    if "cloud_upload.json" not in files:
        warns.append("备份未含云盘授权 (cloud_upload.json)")
    if "tailscale.state" not in files:
        warns.append("备份未含 Tailscale 登录身份 (tailscaled.state)")
    plan = {
        "mode": FULL_MODE,
        "app_version": (pkg.get("meta") or {}).get("app_version") or "",
        "created": (pkg.get("meta") or {}).get("created") or "",
        "files": sorted(files.keys()),
        "wifi_replace": [w.get("name", "") for w in (wifi or [])] if has_wifi else "保持不变",
        "wifi_current": [w.get("file", "") for w in nm_profiles()],
        "wifi_count": wifi_count,
        "contains": {
            "auth": "auth.conf" in files,
            "notify": "notify.json" in files,
            "cloud": "cloud.json" in files,
            "cloud_auth": "cloud_upload.json" in files,
            "tailscale": "tailscale.key" in files or "tailscale.state" in files,
            "tailscale_key": "tailscale.key" in files,
            "tailscale_state": "tailscale.state" in files,
            "wifi": wifi_count > 0,
            "brand": bool(pkg.get("brand")),
        },
        "warnings": warns,
    }
    if dry:
        return {"ok": True, "dry_run": True, "plan": plan}, 0

    bak = backup_current("pre-import")
    written = []
    for name, item in files.items():
        if name not in FULL_MAP:
            warns.append("跳过未知文件: %s" % name)
            continue
        if not isinstance(item, dict):
            warns.append("跳过损坏条目: %s" % name)
            continue
        dst, mode, default_enc = FULL_MAP[name]
        enc = item.get("encoding") or default_enc
        try:
            raw = _b64d(item.get("data")) if enc == "base64" else str(item.get("data") or "").encode("utf-8")
        except Exception:
            warns.append("条目解码失败: %s" % name)
            continue
        _write_bytes(dst, raw, int(item.get("mode") or mode))
        written.append(name)

    brand = pkg.get("brand")
    if isinstance(brand, list):
        os.makedirs(BRAND_DIR, exist_ok=True)
        for p in glob.glob(os.path.join(BRAND_DIR, "*")):
            if os.path.isfile(p):
                os.unlink(p)
        for item in brand:
            name = str(item.get("name") or "")
            if not re.fullmatch(r"[A-Za-z0-9._-]+", name):
                warns.append("跳过非法品牌文件: %s" % name)
                continue
            try:
                raw = _b64d(item.get("data")) if item.get("encoding") == "base64" else str(item.get("data") or "").encode()
            except Exception:
                warns.append("品牌文件解码失败: %s" % name)
                continue
            _write_bytes(os.path.join(BRAND_DIR, name), raw, int(item.get("mode") or 0o644))

    if has_wifi:
        for p in glob.glob(os.path.join(NMDIR, "*.nmconnection")):
            os.unlink(p)
        for item in wifi:
            name = str(item.get("name") or "")
            if not re.fullmatch(r"[A-Za-z0-9._@-]+\.nmconnection", name):
                warns.append("跳过非法 WiFi 文件: %s" % name)
                continue
            try:
                raw = _b64d(item.get("data")) if item.get("encoding") == "base64" else str(item.get("data") or "").encode("utf-8")
            except Exception:
                warns.append("WiFi 文件解码失败: %s" % name)
                continue
            _write_bytes(os.path.join(NMDIR, name), raw, int(item.get("mode") or 0o600))

    if not ROOT:
        sh("nmcli con reload", 15)
    if not NO_RESTART:
        sh("systemctl restart %s" % VIEWER, 30)
    if wifi_count:
        note = "全部用户配置已还原; 面板正在重启; 若 WiFi 连不上, 用 USB 面板修正, 或长按电源键开配网 AP"
    else:
        note = "全部用户配置已还原; 面板正在重启"
    return {"ok": True, "backup": bak, "files": written,
            "wifi": [w.get("name") for w in (wifi or [])],
            "wifi_count": wifi_count,
            "warnings": warns,
            "note": note}, 0


def cmd_import(args):
    path = args.path
    try:
        raw = _read_bytes(path)
        pkg = json.loads(raw.decode("utf-8"))
    except Exception as e:
        print(json.dumps({"ok": False, "err": "读不了配置包: %s" % e}, ensure_ascii=False))
        return 2

    password = ""
    if is_encrypted(pkg):
        if not getattr(args, "password_stdin", False):
            print(json.dumps({"ok": False, "err": "这是加密备份，需要输入备份口令"}, ensure_ascii=False))
            return 2
        try:
            password = _password_stdin()
            pkg = decrypt_envelope(pkg, password)
        except ValueError as e:
            print(json.dumps({"ok": False, "err": str(e)}, ensure_ascii=False))
            return 2

    meta = pkg.get("meta") or {}
    if int(meta.get("schema") or 0) == FULL_SCHEMA and meta.get("mode") == FULL_MODE:
        res, code = _apply_full(pkg, path, bool(args.dry_run), [])
        print(json.dumps(res, ensure_ascii=False, indent=1))
        return code

    if int(meta.get("schema") or 0) != SCHEMA:
        print(json.dumps({"ok": False, "err": "schema 不匹配 (包 %s, 本机支持 %s/%s)" %
                          (meta.get("schema"), SCHEMA, FULL_SCHEMA)}, ensure_ascii=False))
        return 2

    warns = []
    net = pkg.get("net") or {}
    has_wifi = isinstance(net.get("wifi"), list)
    wifi = list(net.get("wifi") or [])

    if args.dry_run:
        plan = {
            "behavior": list((pkg.get("behavior") or {}).keys()),
            "ui": pkg.get("ui"), "brand": pkg.get("brand"),
            "wifi_replace": ([w.get("ssid") for w in wifi] if has_wifi else "保持不变"),
            "wifi_current": [w.get("ssid") for w in nm_profiles()],
            "ap": (pkg.get("net") or {}).get("ap"),
            "hotspot": (pkg.get("net") or {}).get("hotspot"),
            "cloud": pkg.get("cloud"), "notify": pkg.get("notify"),
            "warnings": warns,
        }
        print(json.dumps({"ok": True, "dry_run": True, "plan": plan}, ensure_ascii=False, indent=1))
        return 0

    bak = backup_current("pre-import")

    for k, v in (pkg.get("behavior") or {}).items():
        if k in BEHAVIOR:
            write_conf_key(k, v)

    st = load_json(SETTINGS, {})
    for k in SETTINGS_KEYS:
        if k in (pkg.get("ui") or {}):
            st[k] = pkg["ui"][k]
    for k in BRAND_KEYS:
        if k in (pkg.get("brand") or {}):
            st[k] = pkg["brand"][k]
    save_json(SETTINGS, st, 0o644)

    ap = load_json(AP_JSON, DEFAULTS["ap"])
    for k in AP_KEYS:
        if k in ((pkg.get("net") or {}).get("ap") or {}):
            ap[k] = pkg["net"]["ap"][k]
    save_json(AP_JSON, ap, 0o644)

    hs = load_json(HOTSPOT, DEFAULTS["hotspot"])
    for k in HOTSPOT_KEYS:
        if k in ((pkg.get("net") or {}).get("hotspot") or {}):
            hs[k] = pkg["net"]["hotspot"][k]
    save_json(HOTSPOT, hs, 0o600)

    cl = load_json(CLOUD, {})
    for grp, keys in CLOUD_KEYS.items():
        for k in keys:
            v = (pkg.get("cloud") or {}).get(grp, {}).get(k)
            if v is not None:
                cl.setdefault(grp, {})[k] = v
    save_json(CLOUD, cl, 0o644)

    nt = load_json(NOTIFY, DEFAULTS["notify"])
    for k in NOTIFY_KEYS:
        if k in (pkg.get("notify") or {}):
            nt[k] = pkg["notify"][k]
    for k in NOTIFY_SECRET_KEYS:
        if k in nt:
            nt[k] = ""
    nt["saved"] = False
    save_json(NOTIFY, nt, 0o600)

    wrote = write_wifi(wifi) if has_wifi else []
    if not ROOT:
        sh("nmcli con reload", 15)
    if not NO_RESTART:
        sh("systemctl restart %s" % VIEWER, 30)
    if wrote:
        note = "配置已还原; 若 WiFi 连不上, 用 USB 面板修正, 或长按电源键开配网 AP"
    else:
        note = "配置已还原"
    print(json.dumps({"ok": True, "backup": bak, "wifi": wrote, "wifi_count": len(wrote),
                      "warnings": warns, "note": note}, ensure_ascii=False))
    return 0


# ---------------- 出厂重置 ----------------

def _clear_dir(path):
    for name in glob.glob(os.path.join(path, "*")):
        try:
            if os.path.isdir(name):
                shutil.rmtree(name, ignore_errors=True)
            else:
                os.unlink(name)
        except OSError:
            pass


def _reset_auth_default():
    """把网页登录恢复成安装初始状态: admin / admin123, 并换新会话密钥。"""
    sec = os.urandom(16).hex()
    body = (
        "# 网页登录凭据 (恢复出厂默认)\n"
        "# 删掉本文件 = 关闭认证, 只有内网使用时才建议这么干\n"
        "user=%s\n"
        "pass=%s\n"
        "ttl=2592000\n"
        "secret=%s\n"
    ) % (AUTH_DEFAULT_USER, AUTH_DEFAULT_PASS, sec)
    os.makedirs(os.path.dirname(AUTH) or ".", exist_ok=True)
    tmp = AUTH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(body)
    os.chmod(tmp, 0o600)
    os.replace(tmp, AUTH)


def cmd_reset(args):
    lvl = int(args.level)
    if not args.yes:
        print(json.dumps({"ok": False, "err": "需要 --yes 确认"}, ensure_ascii=False))
        return 2
    bak = backup_current("pre-reset-L%d" % lvl)
    for p in glob.glob(os.path.join(NMDIR, "*.nmconnection")):
        cp = configparser.RawConfigParser(strict=False)
        try:
            cp.read(p, encoding="utf-8")
        except Exception:
            continue
        if cp.get("connection", "type", fallback="") == "wifi":
            os.unlink(p)
    # 品牌回到内置默认 (烧饼 + 内置 Tesla 标), 自定义图标文件不留在设备上
    save_json(SETTINGS, dict(DEFAULTS["settings"], brand_name="", brand_logo=""), 0o644)
    _clear_dir(BRAND_DIR)
    save_json(AP_JSON, DEFAULTS["ap"], 0o644)
    save_json(HOTSPOT, DEFAULTS["hotspot"], 0o600)
    nt = dict(DEFAULTS["notify"])
    for k in NOTIFY_SECRET_KEYS:
        nt[k] = ""
    nt["saved"] = False
    save_json(NOTIFY, nt, 0o600)

    # 一级就清掉云盘授权和 Tailscale 身份/状态, 这些都属于用户配置
    save_json(CLOUD, {"aliyun": {"enabled": False, "dir": "TeslaCam", "auto": False},
                      "tailscale": {"enabled": False}}, 0o644)
    if not ROOT:
        sh("systemctl stop tailscaled 2>/dev/null", 20)
    for p in (TAILSCALE_KEY, TAILSCALE_STATE, CLOUD_UPLOAD):
        if os.path.exists(p):
            os.unlink(p)
    _clear_dir(TAILSCALE_DIR)

    warns = []
    if lvl >= 2:
        _clear_dir(SKIN_DIR)
        _clear_dir(CACHE_DIR)
        try:
            _reset_auth_default()
        except OSError as ex:
            warns.append("登录口令恢复失败: %s" % str(ex)[:80])

    if not ROOT:
        sh("nmcli con reload", 15)
    if not NO_RESTART:
        sh("systemctl restart %s" % VIEWER, 30)
    note = ("已清空用户配置 (含云盘授权和 Tailscale 身份), 登录口令保留"
            if lvl < 2 else
            "已清空用户配置, 登录口令已恢复为 admin / admin123")
    print(json.dumps({"ok": True, "level": lvl, "backup": bak, "warnings": warns,
                      "note": note}, ensure_ascii=False))
    return 0


# ---------------- 手动回滚 ----------------

def cmd_rollback(args):
    cands = sorted(glob.glob(os.path.join(BACKUP_DIR, "*")), key=os.path.getmtime)
    bak = cands[-1] if cands else ""
    if not bak:
        print(json.dumps({"ok": False, "err": "没有可用备份"}, ensure_ascii=False))
        return 2
    dest = {
        "tesla-sentry.conf": CONF, "settings.json": SETTINGS,
        "ap.json": AP_JSON, "hotspot.json": HOTSPOT, "cloud.json": CLOUD,
        "cloud_upload.json": CLOUD_UPLOAD, "notify.json": NOTIFY, "auth.conf": AUTH,
        "tailscale.key": TAILSCALE_KEY, "tailscale.state": TAILSCALE_STATE,
        "powerkey.json": POWERKEY,
    }
    for name, dst in dest.items():
        src = os.path.join(bak, name)
        if os.path.exists(src):
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
    srcnm = os.path.join(bak, "system-connections")
    if os.path.isdir(srcnm):
        for p in glob.glob(os.path.join(NMDIR, "*.nmconnection")):
            os.unlink(p)
        for p in glob.glob(os.path.join(srcnm, "*.nmconnection")):
            shutil.copy2(p, os.path.join(NMDIR, os.path.basename(p)))
            os.chmod(os.path.join(NMDIR, os.path.basename(p)), 0o600)
    srcb = os.path.join(bak, "brand")
    if os.path.isdir(srcb):
        shutil.copytree(srcb, BRAND_DIR, dirs_exist_ok=True)
    if not ROOT:
        sh("nmcli con reload", 15)
    if not NO_RESTART:
        sh("systemctl restart %s" % VIEWER, 30)
    if not sh("ip -4 route show default 2>/dev/null"):
        sh("sh /opt/tesla-sentry/tsf-ap.sh up", 60)
        note = "回滚完成, 无网 -> 已起配网 AP"
    else:
        note = "回滚完成, 网络已恢复"
    print(json.dumps({"ok": True, "backup": bak, "note": note}, ensure_ascii=False))
    return 0


def main():
    ap = argparse.ArgumentParser(description="tesla-sentry 全量配置备份 / 还原")
    sub = ap.add_subparsers(dest="cmd")

    e = sub.add_parser("export")
    e.add_argument("--out", default="")
    e.add_argument("--password-stdin", action="store_true")
    e.add_argument("--created", default="")
    e.set_defaults(func=cmd_export)

    i = sub.add_parser("import")
    i.add_argument("path")
    i.add_argument("--dry-run", action="store_true")
    i.add_argument("--no-restart", action="store_true")
    i.add_argument("--password-stdin", action="store_true")
    i.set_defaults(func=cmd_import)

    r = sub.add_parser("reset")
    r.add_argument("--level", choices=["1", "2"], default="1")
    r.add_argument("--yes", action="store_true")
    r.add_argument("--no-restart", action="store_true")
    r.set_defaults(func=cmd_reset)

    b = sub.add_parser("rollback")
    b.set_defaults(func=cmd_rollback)

    args = ap.parse_args()
    global NO_RESTART
    NO_RESTART = bool(getattr(args, "no_restart", False))
    if not getattr(args, "func", None):
        ap.print_help()
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
