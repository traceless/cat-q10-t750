#!/usr/bin/env python3
"""Cat Q10 控制台回归验证：HTTP、API、关键数据与服务状态"""
import argparse
import asyncio
import json
import shlex
import sys

import asyncssh

OK = 0
FAIL = 0


def check(ok, label, detail=""):
    global OK, FAIL
    if ok:
        OK += 1
        print("  [PASS] " + label + ((" — " + detail) if detail else ""))
    else:
        FAIL += 1
        print("  [FAIL] " + label + ((" — " + detail) if detail else ""))
    return ok


async def connect(args):
    return await asyncssh.connect(
        args.host, 22, username=args.user, password=args.password,
        known_hosts=None, config=None, login_timeout=20, connect_timeout=20,
        server_host_key_algs=["ssh-rsa", "ssh-ed25519", "ecdsa-sha2-nistp256"],
        kex_algs="+diffie-hellman-group14-sha1,diffie-hellman-group1-sha1")


async def run(conn, cmd):
    r = await conn.run(cmd, check=False)
    return ((r.stdout or "") + (r.stderr or "")).strip(), r.exit_status


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="192.168.1.1")
    ap.add_argument("--user", default="root")
    ap.add_argument("--password", default="admin")
    ap.add_argument("--web-password", default="admin")
    args = ap.parse_args()

    conn = await connect(args)
    try:
        print("== 前端 ==")
        for path, want in (("/app/", "200"), ("/console/", "404"), ("/", "200")):
            out, _ = await run(conn, "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1" + path)
            check(out == want, path, "HTTP " + out)

        print("== 鉴权 ==")
        out, _ = await run(
            conn, "curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1/cgi-bin/api.lua?m=whoami'")
        check(out == "401", "未登录拦截", "HTTP " + out)

        login, _ = await run(
            conn, "curl -s -c /tmp/cq10_verify.jar -H 'Content-Type: application/json' -d "
            + shlex.quote(json.dumps({"username": "admin", "password": args.web_password}))
            + " 'http://127.0.0.1/cgi-bin/api.lua?m=login'")
        check('"ok":true' in login, "登录", login[:100])

        print("== 接口数据 ==")
        status, _ = await run(
            conn, "curl -s -b /tmp/cq10_verify.jar 'http://127.0.0.1/cgi-bin/api.lua?m=status'")
        try:
            d = json.loads(status)
        except Exception:
            d = {}
        check(bool(d.get("ok")), "status ok", status[:80])
        check(bool((d.get("sim") or {}).get("operator")), "运营商", str((d.get("sim") or {}).get("operator")))
        check(isinstance((d.get("ca") or {}).get("list"), list), "载波列表", json.dumps(d.get("ca"), ensure_ascii=False)[:100])
        check(bool((d.get("cell") or {}).get("band")), "服务小区频段", str((d.get("cell") or {}).get("band")))

        audit, _ = await run(
            conn, "curl -s -b /tmp/cq10_verify.jar 'http://127.0.0.1/cgi-bin/api.lua?m=audit'")
        check('"ok":true' in audit, "审计日志", audit[:80])
        csv, _ = await run(
            conn, "curl -s -b /tmp/cq10_verify.jar 'http://127.0.0.1/cgi-bin/api.lua?m=audit_csv' | head -1")
        check(csv.startswith("时间"), "审计 CSV 导出", csv[:60])
        check("login.ok" in audit, "登录审计记录")

        print("== 后台服务 ==")
        for label, pat in (("流量采样", "traffic_daemon.lua"), ("短信同步", "sms_sync.sh")):
            out, _ = await run(conn, "pgrep -f " + pat)
            check(bool(out), label, out.split("\n")[0] if out else "未运行")

        print("== LuCI 入口 ==")
        out, _ = await run(
            conn, "curl -s -b /tmp/cq10_verify.jar -o /dev/null -w '%{http_code}' "
            "'http://127.0.0.1/cgi-bin/luci/admin/catq10'")
        check(out in ("200", "302"), "LuCI 菜单", "HTTP " + out)

        await run(conn, "rm -f /tmp/cq10_verify.jar")
        print("\n结果：%d 通过，%d 失败" % (OK, FAIL))
        return 0 if FAIL == 0 else 1
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
