#!/usr/bin/lua
-- Cat Q10 控制台后端入口
-- 入口：/cgi-bin/api.lua?m=<method>
-- 鉴权：复用 LuCI 的 ubus session（sysauth Cookie）
-- 说明：不依赖 luci.http 的请求上下文，直接按 CGI 规范读写
-- 模块：/usr/lib/lua/catq10/*.lua，按 method 懒加载

-- CGI 的工作目录是 /www/cgi-bin，先显式补上模块搜索路径，避免依赖启动环境
package.path = "/usr/lib/lua/?.lua;/usr/lib/lua/?/init.lua;" .. package.path

local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"

-- method -> 模块名（模块内的函数名与 method 同名）
local ROUTES = {
	whoami = "session",
	status = "status",

	rat = "radio", bands = "radio",
	band_lock = "radio", band_unlock = "radio",
	cell_lock = "radio", cell_unlock = "radio",
	lock_confirm = "radio", lock_cancel = "radio",

	wifi = "wifi", wifi_set = "wifi",
	lan = "lan", lan_set = "lan",

	sms = "sms", sms_sync = "sms", sms_send = "sms",
	sms_read = "sms", sms_delete = "sms",
	smsc = "sms", smsc_set = "sms", ussd = "sms",

	forward = "smsfwd", forward_set = "smsfwd", forward_test = "smsfwd",

	system = "sysinfo", logs = "sysinfo", imei_set = "sysinfo",
	reboot = "sysinfo", at = "sysinfo", qos = "sysinfo",
	audit = "sysinfo", audit_csv = "sysinfo",

	traffic = "traffic_api", traffic_set = "traffic_api", traffic_reset = "traffic_api",

	ipv6fw = "firewall", ipv6fw_set = "firewall",
	ipv6_status = "ipv6", ipv6_reset = "ipv6", ipv6_guard_set = "ipv6",
	passwd_set = "passwd",

	speed_start = "speed", speed_latency = "speed", speed_status = "speed",
	speed_history = "speed", speed_samples = "speed"
}

local m = util.env("QUERY_STRING"):match("m=([%w_]+)") or ""

-- uhttpd 不向 CGI 透传自定义请求头，因此 POST 体统一只读一次，CSRF 走 body 字段
local body = {}
if http.is_method("POST") then body = http.read_body() end

if m == "login" then
	session.login(body)
	return
end

local s = session.state()
if not s.authed then
	http.out({ ok = false, need_login = true, error = "未登录" }, 401)
	return
end

if m == "logout" then
	session.logout()
	return
end

-- 写操作 CSRF 校验（token 放在 POST body，避免跨站读取）
if http.is_method("POST") and not session.require_csrf(body) then
	return
end

local mod_name = ROUTES[m]
if not mod_name then
	http.fail("未知接口: " .. m, 404)
	return
end

local ok, mod = pcall(require, "catq10." .. mod_name)
if not ok or type(mod) ~= "table" then
	http.fail("接口模块加载失败: " .. mod_name .. " (" .. tostring(mod) .. ")", 500)
	return
end

local handler = mod[m]
if type(handler) ~= "function" then
	http.fail("接口未实现: " .. m, 500)
	return
end

handler({ body = body })
