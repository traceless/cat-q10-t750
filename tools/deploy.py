#!/usr/bin/env python3
# Cat Q10 控制台部署脚本（M0）
import argparse
import asyncio
import hashlib
import json
import os
import posixpath
import re
import shlex
import sys
import tempfile

import asyncssh

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

WEB_DIR = os.path.join(ROOT, "web")
API_LUA = os.path.join(ROOT, "device", "api.lua")
API_MOD_DIR = os.path.join(ROOT, "device", "usr", "lib", "lua", "catq10")
MENU_JSON = os.path.join(ROOT, "device", "menu.d", "60_catq10.json")
VIEW_JS = os.path.join(ROOT, "device", "luci-static", "view", "catq10", "console.js")
FWD_LUA = os.path.join(ROOT, "device", "usr", "lib", "catq10", "forward.lua")
FWD_INIT = os.path.join(ROOT, "device", "etc", "init.d", "catq10forward")
TRAFFIC_DAEMON = os.path.join(ROOT, "device", "usr", "lib", "catq10", "traffic_daemon.lua")
TRAFFIC_INIT = os.path.join(ROOT, "device", "etc", "init.d", "catq10traffic")
IMS_INIT = os.path.join(ROOT, "device", "etc", "init.d", "catq10ims")
SMS_SYNC = os.path.join(ROOT, "device", "usr", "lib", "catq10", "sms_sync.sh")
SMS_SYNC_LUA = os.path.join(ROOT, "device", "usr", "lib", "catq10", "sms_sync.lua")
SMS_INIT = os.path.join(ROOT, "device", "etc", "init.d", "catq10sms")
# 原厂 /sbin/sms_handler 会调用固件里不存在的 cricli light_msg_list，把 WMS 打挂；
# 这里用补丁版覆盖（只记一行 kmsg），短信由 sms_sync.lua 通过 get_msg_list 处理
SMS_HANDLER = os.path.join(ROOT, "device", "sbin", "sms_handler")
IPV6_GUARD = os.path.join(ROOT, "device", "usr", "lib", "catq10", "ipv6_guard.lua")
IPV6_INIT = os.path.join(ROOT, "device", "etc", "init.d", "catq10ipv6")

DST_WEB = "/www_app"
DST_APP_LINK = "/www_phoneapp/app"
DST_LEGACY_WEB = "/www_phoneapp/console"
DST_API = "/www/cgi-bin/api.lua"
DST_API_MOD_DIR = "/usr/lib/lua/catq10"
DST_MENU = "/usr/share/luci/menu.d/60_catq10.json"
DST_VIEW = "/www/luci-static/resources/view/catq10/console.js"
DST_FWD_LUA = "/usr/lib/catq10/forward.lua"
DST_FWD_INIT = "/etc/init.d/catq10forward"
DST_TRAFFIC_DAEMON = "/usr/lib/catq10/traffic_daemon.lua"
DST_TRAFFIC_INIT = "/etc/init.d/catq10traffic"
DST_IMS_INIT = "/etc/init.d/catq10ims"
DST_SMS_SYNC = "/usr/lib/catq10/sms_sync.sh"
DST_SMS_SYNC_LUA = "/usr/lib/catq10/sms_sync.lua"
DST_SMS_INIT = "/etc/init.d/catq10sms"
DST_SMS_HANDLER = "/sbin/sms_handler"
DST_IPV6_GUARD = "/usr/lib/catq10/ipv6_guard.lua"
DST_IPV6_INIT = "/etc/init.d/catq10ipv6"
# 旧版手工放置的 hotplug：每次 wan up 会 killall odhcp6c，可能把 wan6/共享 ccmni 打 down；
# 本链路没有 RA/DHCPv6，该脚本无收益，部署时统一清除
DST_HOTPLUG_IPV6 = "/etc/hotplug.d/iface/30-catq10-ipv6"

# 部署前备份，回滚时优先从备份恢复
BACKUP_DIR = "/data/catq10/backup/last"
BACKUP_PATHS = [DST_WEB, DST_API, DST_API_MOD_DIR, DST_MENU, DST_VIEW, DST_FWD_LUA, DST_FWD_INIT,
                DST_TRAFFIC_DAEMON, DST_TRAFFIC_INIT, DST_IMS_INIT,
                DST_SMS_SYNC, DST_SMS_SYNC_LUA, DST_SMS_INIT, DST_SMS_HANDLER,
                DST_IPV6_GUARD, DST_IPV6_INIT]


async def ensure_dir(sftp, path):
    parts = [p for p in path.split("/") if p]
    cur = ""
    for p in parts:
        cur += "/" + p
        try:
            await sftp.stat(cur)
        except Exception:
            await sftp.mkdir(cur)


async def put_file(sftp, local, remote, mode=0o644):
    await ensure_dir(sftp, posixpath.dirname(remote))
    await sftp.put(local, remote)
    await sftp.chmod(remote, int(mode))


async def put_tree(sftp, local_dir, remote_dir):
    count = 0
    for dirpath, _, filenames in os.walk(local_dir):
        rel = os.path.relpath(dirpath, local_dir)
        rdir = remote_dir if rel == "." else posixpath.join(
            remote_dir, rel.replace(os.sep, "/"))
        await ensure_dir(sftp, rdir)
        for fn in filenames:
            if fn.startswith(".") or fn.startswith("._"):
                continue
            lp = os.path.join(dirpath, fn)
            rp = posixpath.join(rdir, fn)
            await sftp.put(lp, rp)
            await sftp.chmod(rp, 0o644)
            count += 1
    return count


WEBUI_BASE_VERSION = "1.0.0"  # 大版本号，功能发布时手动改这里


def webui_version():
    """WebUI 版本号：V<大版本>-r<自该版本 tag 以来的提交数>，工作区脏时加 +。

    发版流程：改 WEBUI_BASE_VERSION -> git tag v<新版本> -> 部署，构建号会从 r1 重新计数。
    """
    import subprocess

    def git(*args):
        return subprocess.check_output(
            ["git"] + list(args), cwd=ROOT, stderr=subprocess.DEVNULL).decode().strip()

    try:
        try:
            # 自当前大版本 tag 起的提交数；tag 所在的提交算 r1
            n = int(git("rev-list", "--count", "v%s..HEAD" % WEBUI_BASE_VERSION)) + 1
        except Exception:
            n = int(git("rev-list", "--count", "HEAD"))
        dirty = git("status", "--porcelain")
        return "V%s-r%d%s" % (WEBUI_BASE_VERSION, n, "+" if dirty else "")
    except Exception:
        return "V%s" % WEBUI_BASE_VERSION


def stamp_index():
    """给 index.html 里的 css/js 引用加 ?v=<内容哈希>，配合静态资源的长缓存。

    同时把侧边栏的 WebUI 版本号替换成本次部署的代码版本。
    返回生成了版本戳的临时文件路径，仓库里的 index.html 保持原样。
    """
    path = os.path.join(WEB_DIR, "index.html")
    with open(path, "r", encoding="utf-8") as f:
        html = f.read()

    def repl(m):
        attr, url = m.group(1), m.group(2)
        lp = os.path.join(WEB_DIR, url.replace("/", os.sep))
        try:
            with open(lp, "rb") as fh:
                digest = hashlib.sha1(fh.read()).hexdigest()[:8]
        except OSError:
            return m.group(0)
        return '%s="%s?v=%s"' % (attr, url, digest)

    html = re.sub(r'(href|src)="([^"?]+\.(?:css|js))"', repl, html)

    import datetime
    ver = webui_version()
    when = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
    html = html.replace(
        '<span id="side-version">-</span>',
        '<span id="side-version" title="部署于 %s">%s</span>' % (when, ver))

    fd, tmp = tempfile.mkstemp(prefix="cq10-index-", suffix=".html")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(html)
    return tmp


async def run(conn, cmd, quiet=False):
    r = await conn.run(cmd, check=False)
    out = (r.stdout or "") + (r.stderr or "")
    if not quiet:
        print(out)
    return out, r.exit_status


def check(ok, label, detail=""):
    print(("  [PASS] " if ok else "  [FAIL] ") + label + ((" — " + detail) if detail else ""))
    return ok


async def backup_existing(conn):
    await run(conn, "mkdir -p " + BACKUP_DIR, quiet=True)
    n = 0
    for p in BACKUP_PATHS:
        out, _ = await run(
            conn, "if [ -e %s ]; then cp -a %s %s/ && echo ok; fi" % (p, p, BACKUP_DIR),
            quiet=True)
        if "ok" in out:
            n += 1
    print("  已备份 %d 项到 %s" % (n, BACKUP_DIR))
    return n


async def connect(args):
    return await asyncssh.connect(
        args.host, args.port, username=args.user, password=args.password,
        known_hosts=None, config=None,
        login_timeout=20, connect_timeout=20,
        server_host_key_algs=["ssh-rsa", "ssh-ed25519", "ecdsa-sha2-nistp256"],
        kex_algs="+diffie-hellman-group14-sha1,diffie-hellman-group1-sha1")


async def deploy(conn, args):
    print("== 检查目标文件 ==")
    for f in (WEB_DIR, API_LUA, API_MOD_DIR, MENU_JSON, VIEW_JS, FWD_LUA, FWD_INIT,
              TRAFFIC_DAEMON, TRAFFIC_INIT, IMS_INIT, SMS_SYNC, SMS_INIT,
              SMS_SYNC_LUA, SMS_HANDLER, IPV6_GUARD, IPV6_INIT):
        if not os.path.exists(f):
            print("缺少本地文件: " + f)
            return False

    out, _ = await run(conn, "df -k /overlay | tail -1", quiet=True)
    print("  overlay: " + out.strip())

    print("== 备份现有文件 ==")
    await backup_existing(conn)

    print("== 上传前端 ==")
    index_stamped = stamp_index()
    async with conn.start_sftp_client() as sftp:
        n = await put_tree(sftp, WEB_DIR, DST_WEB)
        print("  已上传 %d 个文件到 %s" % (n, DST_WEB))
        await put_file(sftp, index_stamped, DST_WEB + "/index.html", 0o644)
        await put_file(sftp, API_LUA, DST_API, 0o755)
        await put_file(sftp, MENU_JSON, DST_MENU, 0o644)
        await put_file(sftp, VIEW_JS, DST_VIEW, 0o644)
        await put_file(sftp, FWD_LUA, DST_FWD_LUA, 0o644)
        await put_file(sftp, FWD_INIT, DST_FWD_INIT, 0o755)
        n = await put_tree(sftp, API_MOD_DIR, DST_API_MOD_DIR)
        print("  已上传 %d 个后端模块到 %s" % (n, DST_API_MOD_DIR))
        await put_file(sftp, TRAFFIC_DAEMON, DST_TRAFFIC_DAEMON, 0o644)
        await put_file(sftp, TRAFFIC_INIT, DST_TRAFFIC_INIT, 0o755)
        await put_file(sftp, IMS_INIT, DST_IMS_INIT, 0o755)
        await put_file(sftp, SMS_SYNC, DST_SMS_SYNC, 0o755)
        await put_file(sftp, SMS_SYNC_LUA, DST_SMS_SYNC_LUA, 0o755)
        await put_file(sftp, SMS_INIT, DST_SMS_INIT, 0o755)
        await put_file(sftp, SMS_HANDLER, DST_SMS_HANDLER, 0o755)
        await put_file(sftp, IPV6_GUARD, DST_IPV6_GUARD, 0o644)
        await put_file(sftp, IPV6_INIT, DST_IPV6_INIT, 0o755)

        # 完整性校验：UBIFS 断电/重启可能丢写，表现为文件变成 0 字节
        key_files = [(index_stamped, DST_WEB + "/index.html"),
                     (os.path.join(WEB_DIR, "js", "core.js"), DST_WEB + "/js/core.js"),
                     (API_LUA, DST_API),
                     (os.path.join(API_MOD_DIR, "status.lua"), DST_API_MOD_DIR + "/status.lua")]
        bad = []
        for attempt in (1, 2):
            bad = []
            for lp, rp in key_files:
                try:
                    st = await sftp.stat(rp)
                    rsize = st.size
                except Exception:
                    rsize = -1
                if rsize != os.path.getsize(lp):
                    bad.append((lp, rp))
            if not bad:
                break
            print("  关键文件大小不一致，重传 %d 个" % len(bad))
            for lp, rp in bad:
                await sftp.put(lp, rp)
        if bad:
            print("  [FAIL] 上传完整性校验失败: " + ", ".join(rp for _, rp in bad))
            return False
    os.unlink(index_stamped)
    # uhttpd 不发送 Cache-Control：把静态文件 mtime 提前，浏览器会按 Last-Modified
    # 的 10% 做启发式缓存，从而直接命中；资源更新靠 index.html 里的 ?v= 哈希触发
    await run(conn, "find %s -type f ! -name index.html -exec touch -t 202601010000 {} \\;" % DST_WEB,
              quiet=True)
    # 落盘，避免异常重启后 overlay 丢写
    await run(conn, "sync", quiet=True)
    print("  后端与 LuCI 入口已上传")
    await run(conn, "ln -sfn %s %s" % (DST_WEB, DST_APP_LINK), quiet=True)
    await run(conn, "rm -rf " + DST_LEGACY_WEB, quiet=True)
    print("  入口 /app/ -> %s（已清理旧目录 %s）" % (DST_WEB, DST_LEGACY_WEB))

    print("== 启动流量采样服务 ==")
    await run(conn, "/etc/init.d/catq10traffic enable; "
                    "/etc/init.d/catq10traffic restart >/dev/null 2>&1 || "
                    "/etc/init.d/catq10traffic start >/dev/null 2>&1", quiet=True)
    await run(conn, "/etc/init.d/catq10ims enable; "
                    "/etc/init.d/catq10ims start >/dev/null 2>&1", quiet=True)
    await run(conn, "/etc/init.d/catq10sms enable; "
                    "/etc/init.d/catq10sms restart >/dev/null 2>&1 || "
                    "/etc/init.d/catq10sms start >/dev/null 2>&1", quiet=True)
    print("  完成")

    print("== 启动短信转发服务 ==")
    await run(conn, "/etc/init.d/catq10forward enable; "
                    "/etc/init.d/catq10forward restart >/dev/null 2>&1 || "
                    "/etc/init.d/catq10forward start >/dev/null 2>&1", quiet=True)
    print("  完成")

    print("== 启动 WAN IPv6 守护 ==")
    await run(conn, "/etc/init.d/catq10ipv6 enable; "
                    "/etc/init.d/catq10ipv6 restart >/dev/null 2>&1 || "
                    "/etc/init.d/catq10ipv6 start >/dev/null 2>&1", quiet=True)
    print("  完成")

    print("== 清理 LuCI 缓存 ==")
    await run(conn, "rm -f /tmp/luci-indexcache*; rm -rf /tmp/luci-modulecache; "
                    "mkdir -p /data/catq10; find %s -name '.DS_Store' -delete" % DST_WEB, quiet=True)
    removed, _ = await run(conn, "[ -e %s ] && rm -f %s && echo removed" % (DST_HOTPLUG_IPV6, DST_HOTPLUG_IPV6), quiet=True)
    if "removed" in removed:
        print("  已移除旧版 IPv6 hotplug（会误杀 odhcp6c）")
    else:
        print("  旧版 IPv6 hotplug 不存在")
    print("  完成")

    print("== 验证 ==")
    ok = True

    code, _ = await run(conn, "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/app/", quiet=True)
    ok &= check(code.strip() == "200", "前端 /app/", "HTTP " + code.strip())

    code, _ = await run(conn, "curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1/cgi-bin/api.lua?m=whoami'", quiet=True)
    ok &= check(code.strip() == "401", "API 未登录拦截", "HTTP " + code.strip())

    login, rc = await run(
        conn,
        "curl -s -c /tmp/cq10_verify.jar -H 'Content-Type: application/json' "
        "-d " + shlex.quote(json.dumps({"username": "admin", "password": args.web_password})) + " "
        "'http://127.0.0.1/cgi-bin/api.lua?m=login'",
        quiet=True)
    ok &= check('"ok":true' in login, "API 登录", login.strip()[:120])

    status, _ = await run(conn, "curl -s -b /tmp/cq10_verify.jar 'http://127.0.0.1/cgi-bin/api.lua?m=status'", quiet=True)
    ok &= check('"ok":true' in status, "API 状态数据", status.strip()[:200])

    code, _ = await run(
        conn,
        "curl -s -b /tmp/cq10_verify.jar -o /dev/null -w '%{http_code}' "
        "'http://127.0.0.1/cgi-bin/luci/admin/catq10'",
        quiet=True)
    ok &= check(code.strip() in ("200", "302"), "LuCI 菜单入口", "HTTP " + code.strip())

    await run(conn, "rm -f /tmp/cq10_verify.jar", quiet=True)
    return ok


async def rollback(conn):
    print("== 回滚 ==")
    await run(conn, "/etc/init.d/catq10forward stop >/dev/null 2>&1; "
                    "/etc/init.d/catq10forward disable >/dev/null 2>&1", quiet=True)
    await run(conn, "/etc/init.d/catq10traffic stop >/dev/null 2>&1; "
                    "/etc/init.d/catq10traffic disable >/dev/null 2>&1", quiet=True)
    await run(conn, "/etc/init.d/catq10ims stop >/dev/null 2>&1; "
                    "/etc/init.d/catq10ims disable >/dev/null 2>&1", quiet=True)
    await run(conn, "/etc/init.d/catq10sms stop >/dev/null 2>&1; "
                    "/etc/init.d/catq10sms disable >/dev/null 2>&1", quiet=True)
    await run(conn, "/etc/init.d/catq10ipv6 stop >/dev/null 2>&1; "
                    "/etc/init.d/catq10ipv6 disable >/dev/null 2>&1", quiet=True)

    out, _ = await run(conn, "ls " + BACKUP_DIR, quiet=True)
    names = set(out.split())
    if names:
        for p in BACKUP_PATHS:
            name = posixpath.basename(p)
            if name in names:
                await run(conn, "rm -rf %s; cp -a %s/%s %s" % (p, BACKUP_DIR, name, p),
                          quiet=True)
        print("  已从备份恢复 %d 项（%s）" % (len(names), BACKUP_DIR))
    else:
        print("  无备份，删除已部署的文件")
        for p in (DST_WEB, DST_LEGACY_WEB, "/www/luci-static/resources/view/catq10"):
            await run(conn, "rm -rf " + p, quiet=True)
        await run(conn, "rm -f " + DST_APP_LINK, quiet=True)
        for p in (DST_API, DST_MENU, DST_FWD_LUA, DST_FWD_INIT,
                  DST_TRAFFIC_DAEMON, DST_TRAFFIC_INIT, DST_IMS_INIT,
                  DST_SMS_SYNC, DST_SMS_INIT,
                  DST_IPV6_GUARD, DST_IPV6_INIT, DST_HOTPLUG_IPV6):
            await run(conn, "rm -f " + p, quiet=True)
        await run(conn, "rm -rf " + DST_API_MOD_DIR, quiet=True)
        # sms_handler 属于固件文件，从只读固件还原原版
        await run(conn, "cp -a /rom/sbin/sms_handler " + DST_SMS_HANDLER, quiet=True)

    # 旧版 hotplug 不属于本仓库部署文件，回滚时一并清掉
    await run(conn, "rm -f " + DST_HOTPLUG_IPV6, quiet=True)
    await run(conn, "rm -f /tmp/luci-indexcache*; rm -rf /tmp/luci-modulecache", quiet=True)

    code, _ = await run(conn, "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/app/", quiet=True)
    print("  /app/ 现在返回 HTTP " + code.strip())
    code, _ = await run(conn, "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/cgi-bin/luci", quiet=True)
    print("  LuCI 返回 HTTP " + code.strip())
    print("  回滚完成")
    return True


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="192.168.1.1")
    ap.add_argument("--port", type=int, default=22, help="SSH 端口（默认 22）")
    ap.add_argument("--user", default="root")
    ap.add_argument("--password", default="admin")
    ap.add_argument("--web-password", default="admin", help="WebUI admin 密码，用于部署后验证")
    ap.add_argument("--rollback", action="store_true")
    args = ap.parse_args()

    conn = await connect(args)
    try:
        await run(conn, "cat /proc/cei_project_id; cat /proc/sys/kernel/hostname", quiet=False)
        ok = await (rollback(conn) if args.rollback else deploy(conn, args))
        return 0 if ok else 1
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
