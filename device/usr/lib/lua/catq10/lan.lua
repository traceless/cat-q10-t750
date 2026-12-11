-- Cat Q10 控制台：局域网地址与 DHCP 设置
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"

local M = {}

local function ip2n(ip)
	if type(ip) ~= "string" then return nil end
	local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	if not a then return nil end
	a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
	if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
	return ((a * 256 + b) * 256 + c) * 256 + d
end

local function n2ip(n)
	return string.format("%d.%d.%d.%d",
		math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
		math.floor(n / 256) % 256, n % 256)
end

local function is_private_ip(n)
	local a = math.floor(n / 16777216) % 256
	local b = math.floor(n / 65536) % 256
	if a == 10 then return true end
	if a == 192 and b == 168 then return true end
	if a == 172 and b >= 16 and b <= 31 then return true end
	return false
end

function M.lan()
	local ip = util.trim(util.sh("uci -q get network.lan.ipaddr"))
	local mask = util.trim(util.sh("uci -q get network.lan.netmask"))
	if mask == "" then mask = "255.255.255.0" end
	local ignore = util.trim(util.sh("uci -q get dhcp.lan.ignore"))
	local start = tonumber((util.trim(util.sh("uci -q get dhcp.lan.start")))) or 100
	local limit = tonumber((util.trim(util.sh("uci -q get dhcp.lan.limit")))) or 150
	if limit < 1 then limit = 1 end
	local leasetime = util.trim(util.sh("uci -q get dhcp.lan.leasetime"))
	if leasetime == "" then leasetime = "12h" end

	local pool_start, pool_end
	local n, net = ip2n(ip), ip2n(mask)
	if n and net then
		local block = 4294967296 - net
		if block > 0 and block < 4294967296 then
			local base = n - (n % block)
			pool_start = n2ip(base + start)
			pool_end = n2ip(base + start + limit - 1)
		end
	end

	http.out({
		ok = true,
		ipaddr = ip,
		netmask = mask,
		dhcp = (ignore ~= "1"),
		pool_start = pool_start,
		pool_end = pool_end,
		leasetime = leasetime
	})
end

function M.lan_set(a)
	local body = a.body
	local ip = util.trim(body.ipaddr or "")
	local mask = body.netmask or "255.255.255.0"
	local dhcp = body.dhcp and true or false
	local leasetime = body.leasetime or "12h"

	if mask ~= "255.255.255.0" and mask ~= "255.255.0.0" then
		http.fail("子网掩码仅支持 255.255.255.0 或 255.255.0.0", 400)
		return
	end
	local n = ip2n(ip)
	if not n then http.fail("IP 地址格式不正确", 400) return end
	if n < 16777216 or n > 4286513663 then
		http.fail("IP 地址超出私有网段范围", 400)
		return
	end
	if not is_private_ip(n) then
		http.fail("仅支持私有网段（10.x / 172.16-31.x / 192.168.x）", 400)
		return
	end

	local net = ip2n(mask)
	local block = 4294967296 - net
	local base = n - (n % block)
	local bcast = base + block - 1
	if n == base or n == bcast then
		http.fail("IP 地址不能是网络地址或广播地址", 400)
		return
	end

	local ps, pe
	if dhcp then
		ps = ip2n(util.trim(body.pool_start or ""))
		pe = ip2n(util.trim(body.pool_end or ""))
		if not ps or not pe then http.fail("DHCP 地址池格式不正确", 400) return end
		if ps < base + 1 or pe > bcast - 1 then
			http.fail("DHCP 地址池必须位于当前网段内", 400)
			return
		end
		if ps > pe then http.fail("地址池起始地址不能大于结束地址", 400) return end
		if ps <= n and n <= pe then
			http.fail("地址池不能包含路由器自身地址", 400)
			return
		end
		if pe - ps + 1 > 1000 then
			http.fail("DHCP 地址池过大（上限 1000 个）", 400)
			return
		end
	end

	local lt_ok = false
	for _, v in ipairs({ "1h", "6h", "12h", "24h", "168h" }) do
		if leasetime == v then lt_ok = true end
	end
	if not lt_ok then leasetime = "12h" end

	local old_ip = util.trim(util.sh("uci -q get network.lan.ipaddr"))
	local cmds = {
		"uci set network.lan.proto=static",
		"uci set network.lan.ipaddr=" .. util.shq(ip),
		"uci set network.lan.netmask=" .. util.shq(mask),
		"uci set dhcp.lan.ignore=" .. (dhcp and "0" or "1")
	}
	if dhcp then
		local startoff = ps - base
		local limitn = pe - ps + 1
		cmds[#cmds + 1] = "uci set dhcp.lan.start=" .. tostring(startoff)
		cmds[#cmds + 1] = "uci set dhcp.lan.limit=" .. tostring(limitn)
		cmds[#cmds + 1] = "uci set dhcp.lan.leasetime=" .. util.shq(leasetime)
	end
	cmds[#cmds + 1] = "uci commit network"
	cmds[#cmds + 1] = "uci commit dhcp"

	if not util.run_ok(table.concat(cmds, " && ")) then
		http.fail("写入局域网配置失败", 500)
		return
	end

	local changed = (old_ip ~= ip)
	if changed then
		os.execute("( sleep 5; /sbin/reload_config ) >/dev/null 2>&1 &")
	else
		os.execute("( /sbin/reload_config ) >/dev/null 2>&1 &")
	end

	session.audit("lan.set", "ip=" .. ip .. " mask=" .. mask .. " dhcp=" .. tostring(dhcp) ..
		(dhcp and (" pool=" .. util.trim(body.pool_start or "") .. "-" .. util.trim(body.pool_end or "")) or ""))

	http.out({
		ok = true,
		changed = changed,
		old_ip = old_ip,
		new_ip = ip,
		delay = changed and 5 or 0,
		message = changed and "配置已保存，5 秒后生效" or "配置已保存"
	})
end

return M
