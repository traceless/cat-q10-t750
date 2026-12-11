-- Cat Q10 控制台：会话鉴权（复用 LuCI ubus session）、CSRF 与审计
local util = require "catq10.util"
local http = require "catq10.http"
local jsonc = require "luci.jsonc"
local sys = require "luci.sys"
local luci_util = require "luci.util"

local M = {}

local AUDIT_FILE = "/data/catq10/audit.log"
local AUDIT_MAX = 100

local st

-- 当前请求的会话状态（每请求一个 CGI 进程，模块级缓存即可）
function M.state()
	if st then return st end
	local sid = util.getcookie("sysauth")
	local sdat
	if sid then
		local ok, r = pcall(function()
			return luci_util.ubus("session", "get", { ubus_rpc_session = sid })
		end)
		if ok then sdat = r end
	end
	local authed = type(sdat) == "table" and type(sdat.values) == "table"
		and type(sdat.values.token) == "string"
	st = {
		sid = sid,
		authed = authed,
		user = authed and sdat.values.username or nil,
		csrf = authed and sdat.values.token or nil
	}
	return st
end

function M.audit(action, detail, who)
	local s = M.state()
	local lines = {}
	for line in util.rf(AUDIT_FILE):gmatch("[^\r\n]+") do
		lines[#lines + 1] = line
	end
	lines[#lines + 1] = jsonc.stringify({
		ts = os.time(), user = who or s.user or "-", ip = util.env("REMOTE_ADDR"),
		action = action, detail = detail or ""
	})
	while #lines > AUDIT_MAX do table.remove(lines, 1) end
	local h = io.open(AUDIT_FILE, "w")
	if h then
		h:write(table.concat(lines, "\n") .. "\n")
		h:close()
	end
end

function M.entries()
	local list = {}
	for line in util.rf(AUDIT_FILE):gmatch("[^\r\n]+") do
		local ok, e = pcall(jsonc.parse, line)
		if ok and type(e) == "table" then table.insert(list, 1, e) end
	end
	while #list > AUDIT_MAX do table.remove(list) end
	return list
end

-- 写操作 CSRF 校验（token 放在 POST body，避免跨站读取）
function M.require_csrf(body)
	local s = M.state()
	local t = (body or {})._csrf or util.env("HTTP_X_CSRF_TOKEN")
	if t ~= s.csrf then
		http.fail("CSRF 校验失败，请刷新页面", 403)
		return false
	end
	return true
end

function M.login(body)
	if not http.is_method("POST") then http.fail("请使用 POST", 405) return end

	local u = body.username
	local p = body.password

	if type(u) ~= "string" or type(p) ~= "string" or u == "" or p == "" then
		http.fail("用户名或密码不能为空", 400)
		return
	end

	local login = luci_util.ubus("session", "login", {
		username = u,
		password = p,
		timeout = 3600
	})

	if type(login) ~= "table" or type(login.ubus_rpc_session) ~= "string" then
		util.sh("sleep 1")
		M.audit("login.fail", tostring(u), tostring(u))
		http.fail("用户名或密码错误", 400)
		return
	end

	local nsid = login.ubus_rpc_session
	local token = (sys.uniqueid and sys.uniqueid(16)) or tostring(os.time())
	luci_util.ubus("session", "set", {
		ubus_rpc_session = nsid,
		values = { token = token }
	})

	io.write("Set-Cookie: sysauth=" .. nsid .. "; path=/; SameSite=Strict; HttpOnly\r\n")
	M.audit("login.ok", u, u)
	http.out({ ok = true, user = u, token = token })
end

function M.logout()
	if not http.is_method("POST") then http.fail("请使用 POST", 405) return end
	local s = M.state()
	luci_util.ubus("session", "destroy", { ubus_rpc_session = s.sid })
	io.write('Set-Cookie: sysauth=; path=/; expires=Thu, 01 Jan 1970 00:00:00 GMT\r\n')
	http.out({ ok = true })
end

function M.whoami()
	local s = M.state()
	http.out({ ok = true, user = s.user, token = s.csrf })
end

return M
