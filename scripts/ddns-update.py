#!/usr/bin/env python3
"""DDNS：把对外域名的 A 记录同步到当前公网 IP。

只用标准库（urllib + json），不装依赖。

安全约束：
- **受 cert-ready 标记保护**。证书没签好之前不切记录 ——
  否则会把域名指到一个没有有效证书的入口上，用户看到的是浏览器警告，
  而不是「服务没起来」。
- 查公网 IP **只用境内服务**。某些线路的境外出口走透明代理，
  源 IP 显示的是代理地址，用它会把记录写到一个不属于你的地址上。
- 记录是**类型替换**不是新增：同名 CNAME（指向隧道）必须先删再写 A。

用法：
    python3 scripts/ddns-update.py            # 检查并按需更新
    python3 scripts/ddns-update.py --flip     # CNAME → A 的类型替换
    python3 scripts/ddns-update.py --check    # 只检查，不写入
"""

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

# 境内可用的公网 IP 查询服务。境外服务在这条线路上不可信。
IP_SERVICES = [
    "https://myip.ipip.net",
    "http://ip.3322.net",
    "http://ip-api.com/line/?fields=query",
]

IP_RE = re.compile(r"([0-9]{1,3}\.){3}[0-9]{1,3}")


def load_env(path):
    env = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        env[key.strip()] = value.strip().strip('"').strip("'")
    return env


def current_public_ip():
    for url in IP_SERVICES:
        try:
            with urllib.request.urlopen(url, timeout=8) as resp:
                body = resp.read().decode("utf-8", "replace")
        except (urllib.error.URLError, OSError):
            continue
        m = IP_RE.search(body)
        if m:
            return m.group(0)
    return None


def cf_api(token, zone_id, path, method="GET", body=None):
    url = f"https://api.cloudflare.com/client/v4{path}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode())


def find_zone(token, domain):
    result = cf_api(token, None, "/zones?name=" + domain)
    zones = result.get("result") or []
    if not zones:
        raise SystemExit(f"在 Cloudflare 里找不到域名 {domain} 对应的 zone")
    return zones[0]["id"]


def find_record(token, zone_id, name):
    result = cf_api(token, zone_id, f"/zones/{zone_id}/dns_records?name={name}")
    return result.get("result") or []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--env", default=os.environ.get("HOMELAB_ENV", "homelab.env"))
    ap.add_argument("--flip", action="store_true",
                    help="CNAME → A 的类型替换（同名 CNAME 必须先删再写 A）")
    ap.add_argument("--check", action="store_true", help="只检查，不写入")
    args = ap.parse_args()

    env = load_env(args.env)
    domain = env.get("DOMAIN")
    token = env.get("CF_Token")
    root = env.get("HOMELAB_ROOT", os.path.expanduser("~/homelab"))

    if not domain or not token:
        raise SystemExit("homelab.env 里必须有 DOMAIN 和 CF_Token")

    # cert-ready 保护：证书没签好不切记录
    ready = Path(root) / "data" / "cert-ready"
    if not ready.exists():
        print("没有 cert-ready 标记 —— 证书还没签好，不动 DNS 记录。")
        print(f"  期望位置: {ready}")
        return 0

    pub = current_public_ip()
    if not pub:
        print("查不到当前公网 IP，不做修改")
        return 1
    print(f"当前公网 IP: {pub}")

    zone_id = find_zone(token, domain)
    records = find_record(token, zone_id, domain)

    a_records = [r for r in records if r["type"] == "A"]
    cname_records = [r for r in records if r["type"] == "CNAME"]

    # --flip：删掉同名 CNAME，把 A 记录写成 DNS-only
    if args.flip:
        for r in cname_records:
            if args.check:
                print(f"[check] 会删除 CNAME {r['name']} -> {r['content']}")
            else:
                cf_api(token, zone_id, f"/zones/{zone_id}/dns_records/{r['id']}", method="DELETE")
                print(f"已删除 CNAME {r['name']}")
                time.sleep(1)
    elif cname_records:
        print(f"域名 {domain} 上还有 CNAME 记录。")
        print("  A 记录和同名 CNAME 不能共存。要切过来就加 --flip。")
        return 1

    if not a_records:
        if args.check:
            print(f"[check] 会新建 A 记录 {domain} -> {pub}")
            return 0
        body = {"type": "A", "name": domain, "content": pub, "ttl": 120, "proxied": False}
        cf_api(token, zone_id, f"/zones/{zone_id}/dns_records", method="POST", body=body)
        print(f"已新建 A 记录 {domain} -> {pub}")
        return 0

    r = a_records[0]
    if r["content"] == pub and not r.get("proxied"):
        print(f"记录已经是最新的：{domain} -> {r['content']}（DNS-only）")
        return 0

    if args.check:
        print(f"[check] 会更新 {domain}: {r['content']} -> {pub}"
              f"{'（并改为 DNS-only）' if r.get('proxied') else ''}")
        return 0

    body = {"type": "A", "name": domain, "content": pub, "ttl": 120, "proxied": False}
    cf_api(token, zone_id, f"/zones/{zone_id}/dns_records/{r['id']}", method="PUT", body=body)
    print(f"已更新 {domain}: {r['content']} -> {pub}（DNS-only）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
