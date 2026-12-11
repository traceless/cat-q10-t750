-- Cat Q10 控制台：WiFi 配置与在线客户端
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"

local M = {}

local IW = "/usr/sbin/iw"
local WIFI_CONFIG = "/etc/wireless/wifi_config.txt"

local ALLOWED_CHANNELS = {
	["2g"] = { [0] = true, [1] = true, [2] = true, [3] = true, [4] = true, [5] = true,
		[6] = true, [7] = true, [8] = true, [9] = true, [10] = true, [11] = true },
	["5g"] = { [0] = true, [36] = true, [40] = true, [44] = true, [48] = true,
		[52] = true, [56] = true, [60] = true, [64] = true, [100] = true, [104] = true,
		[108] = true, [112] = true, [116] = true, [120] = true, [124] = true, [128] = true,
		[132] = true, [136] = true, [140] = true, [144] = true, [149] = true, [153] = true,
		[157] = true, [161] = true, [165] = true }
}

local ALLOWED_HTMODE = {
	["2g"] = { HT20 = true, HT40 = true },
	["5g"] = { VHT20 = true, VHT40 = true, VHT80 = true }
}

local function wifi_sections()
	local cfg, types = {}, {}
	local out = util.sh("uci show wireless")
	for line in out:gmatch("[^\r\n]+") do
		local sec, typ = line:match("^wireless%.([%w_%-]+)=([%w_%-]+)$")
		if sec and (typ == "wifi-device" or typ == "wifi-iface") then
			types[sec] = typ
		else
			local s, o, v = line:match("^wireless%.([%w_%-]+)%.([%w_%-]+)='(.*)'$")
			if s then
				cfg[s] = cfg[s] or {}
				cfg[s][o] = v
			end
		end
	end
	return cfg, types
end

local function ip_by_mac()
	local map = {}
	for line in util.rf("/tmp/dhcp.leases"):gmatch("[^\r\n]+") do
		local mac, ip = line:match("^%S+%s+(%S+)%s+(%S+)")
		if mac then map[mac:lower()] = ip end
	end
	for ip, mac in util.sh("ip -4 neigh show"):gmatch("([%d%.]+)%s+dev%s+%S+%s+lladdr%s+([%x:]+)") do
		if map[mac:lower()] == nil then map[mac:lower()] = ip end
	end
	return map
end

local function wifi_band_info(cfg, types)
	local wc = util.rf(WIFI_CONFIG)
	local ifname = {
		["2g"] = wc:match("band_24g_iface=([%w]+)") or "muap0",
		["5g"] = wc:match("band_5g_iface=([%w]+)") or "uap0"
	}
	local bands = {}

	for dev, typ in pairs(types) do
		if typ == "wifi-device" then
			local s = cfg[dev] or {}
			local band = (s.hwmode == "11a") and "5g" or "2g"
			local ifsect
			for nm, t2 in pairs(types) do
				if t2 == "wifi-iface" and cfg[nm] and cfg[nm].device == dev then
					ifsect = nm
				end
			end
			if ifsect then
				local f = cfg[ifsect] or {}
				local name = ifname[band]
				local info = util.sh(IW .. " dev " .. name .. " info")
				local actual_ssid = info:match("ssid%s+([^\r\n]+)")
				local actual_ch = tonumber(info:match("channel%s+(%d+)"))
				local width = tonumber(info:match("width:%s*(%d+)%s*MHz"))

				local clients = {}
				local ips = ip_by_mac()
				local dump = util.sh(IW .. " dev " .. name .. " station dump")
				local cur
				for line in dump:gmatch("[^\r\n]+") do
					local mac = line:match("^Station%s+([%x:]+)")
					if mac then
						cur = { mac = mac, ip = ips[mac:lower()] }
						clients[#clients + 1] = cur
					elseif cur then
						local sig = line:match("signal:%s*(-?%d+)")
						if sig then cur.signal = tonumber(sig) end
						local inact = line:match("inactive time:%s*(%d+)")
						if inact then cur.inactive = tonumber(inact) end
					end
				end

				bands[band] = {
					band = band,
					device = dev,
					iface = name,
					section = ifsect,
					enabled = (f.disabled ~= "1"),
					ssid = f.ssid,
					key = f.key,
					hidden = (f.hidden == "1"),
					encryption = f.encryption,
					channel = tonumber(s.channel) or 0,
					htmode = s.htmode,
					country = s.country,
					actual_ssid = actual_ssid,
					actual_channel = actual_ch,
					actual_width = width,
					clients = clients,
					client_count = #clients
				}
			end
		end
	end
	return bands
end

local function wifi_lookup(band)
	local cfg, types = wifi_sections()
	local info = wifi_band_info(cfg, types)
	return info[band]
end

function M.wifi()
	local cfg, types = wifi_sections()
	local start = io.open("/tmp/cq10_wifi_reload.start", "r")
	local done = io.open("/tmp/cq10_wifi_reload.done", "r")
	if start then start:close() end
	if done then done:close() end
	http.out({
		ok = true,
		bands = wifi_band_info(cfg, types),
		reloading = (start ~= nil and done == nil)
	})
end

function M.wifi_set(a)
	local body = a.body
	local band = body.band
	local allowed_ch = ALLOWED_CHANNELS[band]
	local allowed_ht = ALLOWED_HTMODE[band]
	if not allowed_ch or not allowed_ht then http.fail("band 必须是 2g 或 5g", 400) return end

	local info = wifi_lookup(band)
	if not info then http.fail("未找到无线配置", 500) return end

	local ssid = body.ssid
	local key = body.key
	local hidden = body.hidden and "1" or "0"
	local disabled = body.enabled and "0" or "1"
	local channel = tonumber(body.channel)
	local htmode = body.htmode

	if type(ssid) ~= "string" or #ssid < 1 or #ssid > 32 or ssid:find("[\r\n]") then
		http.fail("SSID 长度必须为 1–32 字节且不能包含换行", 400)
		return
	end
	if type(key) ~= "string" or #key < 8 or #key > 63 or key:find("[\r\n]") then
		http.fail("WiFi 密码长度必须为 8–63 位", 400)
		return
	end
	if not channel or not allowed_ch[channel] then
		http.fail("信道不合法", 400)
		return
	end
	if type(htmode) ~= "string" or not allowed_ht[htmode] then
		http.fail("频宽模式不合法", 400)
		return
	end

	local cmds = {
		"uci set wireless." .. info.device .. ".channel=" .. tostring(channel),
		"uci set wireless." .. info.device .. ".htmode=" .. util.shq(htmode),
		"uci set wireless." .. info.section .. ".ssid=" .. util.shq(ssid),
		"uci set wireless." .. info.section .. ".key=" .. util.shq(key),
		"uci set wireless." .. info.section .. ".hidden=" .. hidden,
		"uci set wireless." .. info.section .. ".disabled=" .. disabled,
		"uci commit wireless"
	}

	if not util.run_ok(table.concat(cmds, " && ")) then
		http.fail("写入无线配置失败", 500)
		return
	end
	session.audit("wifi.set", band .. " enabled=" .. tostring(body.enabled) ..
		" ssid=" .. ssid .. " ch=" .. channel .. " ht=" .. htmode .. " hidden=" .. hidden)

	util.sh("rm -f /tmp/cq10_wifi_reload.done; touch /tmp/cq10_wifi_reload.start")
	os.execute("( /sbin/wifi reload >/tmp/cq10_wifi_reload.log 2>&1; " ..
		"touch /tmp/cq10_wifi_reload.done ) >/dev/null 2>&1 &")

	http.out({ ok = true, message = "配置已保存，WiFi 正在重启", reloading = true })
end

return M
