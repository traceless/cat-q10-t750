-- Cat Q10 控制台：管理密码修改（root / admin 同步，并更新 rpcd 登录凭据）
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"
local luci_util = require "luci.util"

local M = {}

local SHADOW = "/etc/shadow"
local USERS = { "root", "admin" }
local MIN_LEN = 8

local function ubus_login(user, pass)
	local r = luci_util.ubus("session", "login", {
		username = user, password = pass, timeout = 60
	})
	if type(r) == "table" and type(r.ubus_rpc_session) == "string" then
		return r.ubus_rpc_session
	end
	return nil
end

local function read_file(path)
	local h = io.open(path, "r")
	if not h then return nil end
	local data = h:read("*a")
	h:close()
	return data
end

-- 用 openssl 生成 MD5 crypt 哈希，OpenWrt 的 login / dropbear 均支持 $1$
local function hash_password(pw)
	local h = util.trim(util.sh("openssl passwd -1 " .. util.shq(pw) .. " 2>/dev/null"))
	if h:match("^%$1%$") then return h end
	return nil
end

-- 一次性改写 /etc/shadow 中多个账号的密码字段（保留 inode 与权限）
local function write_shadow(map)
	local data = read_file(SHADOW)
	if not data then return false end
	if data:sub(-1) ~= "\n" then data = data .. "\n" end
	local out, hit = {}, 0
	for line in data:gmatch("([^\n]*)\n") do
		local name = line:match("^([^:]+):")
		if name and map[name] then
			local rest = line:match("^[^:]+:[^:]*:(.*)$")
			line = name .. ":" .. map[name] .. ":" .. (rest or "")
			hit = hit + 1
		end
		out[#out + 1] = line
	end
	local h = io.open(SHADOW, "w")
	if not h then return false end
	h:write(table.concat(out, "\n") .. "\n")
	h:close()
	return hit > 0
end

-- rpcd 的 login section 仅作兼容同步（本固件 Web 认证实际走 /etc/shadow）
local function rpcd_section(user)
	for line in util.sh("uci -q show rpcd"):gmatch("[^\r\n]+") do
		local sec, opt, val = line:match("^rpcd%.([%w_@%[%]]+)%.([%w_]+)='(.*)'$")
		if sec and opt == "username" and val == user then
			return sec
		end
	end
	return "@login[0]"
end

local function set_rpcd_password(sec, value)
	local path = util.shq("rpcd." .. sec .. ".password")
	return util.run_ok("uci set " .. path .. "=" .. util.shq(value) .. " && uci commit rpcd")
end

local function restore_rpcd(sec, bak)
	local path = util.shq("rpcd." .. sec .. ".password")
	if bak ~= "" then
		util.run_ok("uci set " .. path .. "=" .. util.shq(bak) .. " && uci commit rpcd")
	else
		util.run_ok("uci -q delete " .. path .. " && uci commit rpcd")
	end
end

local function restore_shadow(bak)
	if not bak then return end
	local h = io.open(SHADOW, "w")
	if h then h:write(bak) h:close() end
end

function M.passwd_set(a)
	if not http.is_method("POST") then http.fail("请使用 POST", 405) return end

	local body = a.body or {}
	local old, new = body.old, body.new
	if type(old) ~= "string" or type(new) ~= "string" then
		http.fail("参数不完整", 400)
		return
	end

	local s = session.state()
	local user = s.user or "admin"

	if #new < MIN_LEN then
		http.fail("新密码至少 " .. MIN_LEN .. " 位", 400)
		return
	end
	if not new:match("%a") or not new:match("%d") then
		http.fail("新密码需同时包含字母和数字", 400)
		return
	end
	if new == old then
		http.fail("新密码不能与旧密码相同", 400)
		return
	end

	local sid = ubus_login(user, old)
	if not sid then
		util.sh("sleep 1")
		session.audit("passwd.fail", "old password wrong")
		http.fail("当前密码不正确", 400)
		return
	end
	luci_util.ubus("session", "destroy", { ubus_rpc_session = sid })

	local hash = hash_password(new)
	if not hash then
		http.fail("生成密码哈希失败（缺少 openssl）", 500)
		return
	end

	local shadow_bak = read_file(SHADOW)
	if not shadow_bak then
		http.fail("读取 /etc/shadow 失败", 500)
		return
	end
	local rpcd_sec = rpcd_section(user)
	local rpcd_bak = util.trim(util.sh("uci -q get " .. util.shq("rpcd." .. rpcd_sec .. ".password")))

	local map = {}
	for _, u in ipairs(USERS) do map[u] = hash end
	if not write_shadow(map) then
		restore_shadow(shadow_bak)
		http.fail("写入 /etc/shadow 失败", 500)
		return
	end
	-- rpcd 的密码字段必须是 crypt 哈希，明文 $p$ 形式会被拒绝
	if not set_rpcd_password(rpcd_sec, hash) then
		restore_shadow(shadow_bak)
		restore_rpcd(rpcd_sec, rpcd_bak)
		http.fail("写入 rpcd 登录凭据失败", 500)
		return
	end

	-- 用新密码回验，确保不会把设备锁死；失败则回滚
	local check
	for _ = 1, 3 do
		check = ubus_login(user, new)
		if check then break end
		util.sh("sleep 1")
	end
	if not check then
		restore_shadow(shadow_bak)
		restore_rpcd(rpcd_sec, rpcd_bak)
		session.audit("passwd.fail", "verify failed, rolled back")
		http.fail("新密码校验失败，已回滚", 500)
		return
	end
	luci_util.ubus("session", "destroy", { ubus_rpc_session = check })

	session.audit("passwd.set", "shadow=root,admin")
	-- 强制当前会话失效，前端回到登录页
	luci_util.ubus("session", "destroy", { ubus_rpc_session = s.sid })
	io.write('Set-Cookie: sysauth=; path=/; expires=Thu, 01 Jan 1970 00:00:00 GMT\r\n')
	http.out({ ok = true, relogin = true })
end

return M
