-- Cat Q10 控制台：WAN IPv6 状态与手动重置
-- 背景：mipc 只在 PDP 激活时读一次 modem 上报的 IPv6 地址，若此时 modem 尚未就绪
-- （只报 fe80::），板子会一直没有公网 IPv6；该链路既没有 RA 也没有 DHCPv6，
-- 客户端侧无法补救，只能重新拨号让 PDP 重新交付地址。
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"
local jsonc = require "luci.jsonc"

local M = {}

local STATE_FILE = "/tmp/cq10_ipv6.state"
local MANUAL_FILE = "/tmp/cq10_ipv6.manual"
local CONF_FILE = "/data/catq10/ipv6.json"
local LOCK_DIR = "/var/lock/cq10_wan_redial.lock"

local function guard_enabled()
	local ok, t = pcall(jsonc.parse, util.rf(CONF_FILE))
	if ok and type(t) == "table" and t.guard == false then return false end
	return true
end

local function wan_dev()
	local d = util.sh("ubus call network.interface.wan status", 5)
	return d:match('"l3_device"%s*:%s*"([^"]+)"') or ""
end

local function wan_up()
	local d = util.sh("ubus call network.interface.wan status", 5)
	return d:match('"up"%s*:%s*true') ~= nil
end

-- deprecated 地址不算可用 IPv6
local function wan_global(dev)
	if dev == "" then return "" end
	local out = util.sh("ip -6 addr show dev " .. util.shq(dev) .. " scope global", 5)
	for line in out:gmatch("[^\r\n]+") do
		local a = line:match("inet6%s+([%x:]+)/")
		if a and not line:match("deprecated") then return a end
	end
	return ""
end

-- LAN 上分到的公网前缀（跳过 fd/fe 开头的 ULA 与链路本地，跳过 deprecated）
local function lan_prefix()
	local out = util.sh("ip -6 addr show dev br-lan scope global", 5)
	for line in out:gmatch("[^\r\n]+") do
		local a = line:match("inet6%s+([%x:]+)/64")
		if a and not line:match("deprecated") and not a:lower():match("^f[cd]") then
			return a .. "/64"
		end
	end
	return ""
end

local function read_state()
	local t = {}
	for line in util.rf(STATE_FILE):gmatch("[^\r\n]+") do
		local k, v = line:match("^(%w+)=(%d+)$")
		if k then t[k] = tonumber(v) end
	end
	return t
end

function M.ipv6_status()
	local dev = wan_dev()
	local addr = wan_global(dev)
	local st = read_state()
	local manual = tonumber(util.rf(MANUAL_FILE)) or 0
	local last = math.max(st.last_redial or 0, manual)
	http.out({
		ok = true,
		wan_dev = dev,
		wan_up = wan_up(),
		wan_addr = addr,
		wan_ok = addr ~= "",
		lan_prefix = lan_prefix(),
		guard = {
			running = util.sh("ps w | grep ipv6_guard | grep -v grep", 5) ~= "",
			enabled = guard_enabled(),
			miss = st.miss or 0,
			redials_1h = st.redials_1h or 0,
			last_redial = last
		}
	})
end

function M.ipv6_guard_set(a)
	local on = a.body.enabled
	if type(on) ~= "boolean" then http.fail("enabled 必须是布尔值", 400) return end
	local f = io.open(CONF_FILE, "w")
	if not f then http.fail("写入配置失败", 500) return end
	f:write(jsonc.stringify({ guard = on }))
	f:close()
	session.audit("ipv6.guard", on and "on" or "off")
	http.out({ ok = true, enabled = on })
end

function M.ipv6_reset()
	-- 与后台守护共用同一把锁，避免并发 ifup 产生多个拨号实例
	if not util.lock_dir(LOCK_DIR, 180) then
		http.fail("正在重拨，请稍候再试", 429)
		return
	end
	-- ifup 本身很快返回，真正的拨号在 netifd 里异步进行
	util.run_ok("(ifup wan >/dev/null 2>&1 &)")
	local f = io.open(MANUAL_FILE, "w")
	if f then
		f:write(tostring(os.time()))
		f:close()
	end
	util.unlock_dir(LOCK_DIR)
	session.audit("ipv6.reset", "ifup wan")
	http.out({ ok = true, started = os.time() })
end

return M
