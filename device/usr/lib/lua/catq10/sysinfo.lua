-- Cat Q10 控制台：系统信息、日志、IMEI、重启、AT 终端、审计、PDP 信息
local util = require "catq10.util"
local at = require "catq10.at"
local http = require "catq10.http"
local session = require "catq10.session"
local jsonc = require "luci.jsonc"

local M = {}

local function kv(s)
	local t = {}
	for k, v in (s or ""):gmatch("([%w_]+)%s*=%s*'([^']*)'") do t[k] = v end
	return t
end

local function netdev()
	local t = {}
	for line in util.rf("/proc/net/dev"):gmatch("[^\r\n]+") do
		local name, rb, rp, tb, tp = line:match("^%s*([%w_%-]+):%s*(%d+)%s+(%d+)%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+(%d+)%s+(%d+)")
		if name then
			t[name] = { rx_bytes = tonumber(rb), rx_packets = tonumber(rp),
				tx_bytes = tonumber(tb), tx_packets = tonumber(tp) }
		end
	end
	return t
end

local function df(path)
	local raw = util.sh("df -k " .. path .. " | tail -1")
	local total, used, avail = raw:match("^%S+%s+(%d+)%s+(%d+)%s+(%d+)")
	if not total then return nil end
	return { total = tonumber(total) * 1024, used = tonumber(used) * 1024,
		available = tonumber(avail) * 1024 }
end

function M.system()
	-- 系统信息基本不变：2 次 cricli + uname + df，缓存 60 秒
	local ts, body = util.cache_read("system")
	if ts and os.time() - ts < 60 then
		http.raw(body)
		return
	end
	local rel = kv(util.rf("/etc/openwrt_release"))
	local mem = {}
	for line in util.rf("/proc/meminfo"):gmatch("[^\r\n]+") do
		local k, v = line:match("^(%w+):%s*(%d+)")
		if k then mem[k] = tonumber(v) * 1024 end
	end
	local up = tonumber(util.rf("/proc/uptime"):match("^([%d%.]+)")) or 0
	local la = util.rf("/proc/loadavg")
	local l1, l5, l15 = la:match("^(%S+)%s+(%S+)%s+(%S+)")
	local nd = netdev()
	local wconf = at.cricli("wwan_config")
	local wan_ip = wconf:match("IPV4 IP address:%s*([%d%.]+)")
	local wan_ipv6 = wconf:match("IPV6 IP address:%s*([%x:]+)")
	local dns = {}
	for ip in util.rf("/etc/resolv.conf"):gmatch("nameserver%s+([%d%.]+)") do dns[#dns + 1] = ip end

	local data = {
		ok = true,
		model = util.trim((util.rf("/proc/device-tree/model"):gsub("%z", ""))),
		release = rel.DISTRIB_RELEASE, revision = rel.DISTRIB_REVISION,
		arch = rel.DISTRIB_ARCH, kernel = util.trim(util.sh("uname -r")),
		uptime = math.floor(up), load = { tonumber(l1), tonumber(l5), tonumber(l15) },
		memory = { total = mem.MemTotal, available = mem.MemAvailable },
		storage = { data = df("/data"), tmp = df("/tmp") },
		wan = { ip = wan_ip, ipv6 = wan_ipv6, dns = dns,
			traffic = nd["ccmni2"], stats = util.trim(at.cricli("wwan_stats")) },
		wifi = { ["2g"] = nd["muap0"], ["5g"] = nd["uap0"] },
		imsi = util.trim(at.cricli("imsi"):match("IMSI:%s*(%d+)") or ""),
		iccid = util.trim(at.cricli("iccid"):match("ICCID:%s*(%w+)") or ""),
		imei = at.atcli("'AT+CGSN'"):match("(%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d)") or ""
	}
	local js = jsonc.stringify(data)
	util.cache_write("system", js)
	http.raw(js)
end

function M.logs()
	local raw = util.sh("logread -l 150")
	local lines = {}
	for line in raw:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
	http.out({ ok = true, lines = lines })
end

function M.imei_set(a)
	local imei = tostring(a.body.imei or ""):gsub("%s", "")
	if not imei:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d$") then
		http.fail("IMEI 必须是 15 位数字", 400) return
	end
	local sum = 0
	for i = #imei, 1, -1 do
		local d = tonumber(imei:sub(i, i))
		if (#imei - i) % 2 == 1 then
			d = d * 2
			if d > 9 then d = d - 9 end
		end
		sum = sum + d
	end
	if sum % 10 ~= 0 then http.fail("IMEI 校验位不正确，请检查后重试", 400) return end
	local res = util.sh("atcli 'AT+EGMR=1,7,\"" .. imei .. "\"' 2>&1")
	if not res:match("OK") or res:match("ERROR") then
		local msg = res:match("(%+CME ERROR[^\r\n]*)") or res:match("(ERROR[^\r\n]*)") or "modem 无响应"
		session.audit("imei.set_fail", imei .. " " .. msg)
		http.fail("IMEI 写入失败：" .. msg .. "（需 modem IMEI 写补丁）", 500)
		return
	end
	session.audit("imei.set", imei)
	util.cache_del("system")
	http.out({ ok = true, imei = imei, message = "IMEI 已写入，重启设备后生效" })
end

function M.reboot()
	session.audit("system.reboot", "")
	os.execute("( sleep 1; reboot ) >/dev/null 2>&1 &")
	http.out({ ok = true, message = "设备正在重启" })
end

function M.at(a)
	local cmd = a.body.cmd
	if type(cmd) ~= "string" or #cmd > 200 or not cmd:match('^AT[%w%s%+%,%=%?%.%-%_%:%"%@%/]*$') then
		http.fail("只允许 AT 指令，且不能包含 ; | & $ ` ' ( ) < > 等字符", 400)
		return
	end
	local res = util.sh(at.ATCLI .. " '" .. cmd .. "'")
	http.out({ ok = true, cmd = cmd, output = res })
end

function M.audit()
	http.out({ ok = true, entries = session.entries() })
end

function M.audit_csv()
	local function c(v)
		v = tostring(v or ""):gsub('"', '""'):gsub("[\r\n]+", " ")
		return '"' .. v .. '"'
	end
	-- entries() 返回新→旧，导出按时间正序（与审计文件同序）
	local list = session.entries()
	local rows = { "时间,用户,动作,详情,IP" }
	for i = #list, 1, -1 do
		local e = list[i]
		rows[#rows + 1] = table.concat({
			c(os.date("%Y-%m-%d %H:%M:%S", tonumber(e.ts) or os.time())),
			c(e.user), c(e.action), c(e.detail), c(e.ip)
		}, ",")
	end
	http.send_csv("catq10-audit.csv", rows)
end

function M.qos()
	local raw = util.sh("atcli " .. util.shq("AT+CGCONTRDP"))
	local sessions = {}
	for line in raw:gmatch("[^\r\n]+") do
		if line:find("+CGCONTRDP:", 1, true) then
			local fields = {}
			local payload = line:gsub("^%+CGCONTRDP:%s*", "") .. ","
			for v in payload:gmatch("(.-),") do
				fields[#fields + 1] = util.trim(v):gsub('^"', ""):gsub('"$', "")
			end
			if #fields >= 3 then
				sessions[#sessions + 1] = {
					cid = tonumber(fields[1]) or fields[1],
					bearer = tonumber(fields[2]) or fields[2],
					apn = fields[3] or "",
					ip = fields[4] or "",
					subnet = fields[5] or "",
					gateway = fields[6] or "",
					dns1 = fields[7] or "",
					dns2 = fields[8] or ""
				}
			end
		end
	end
	local profiles = {}
	local praw = util.sh("atcli " .. util.shq("AT+CGDCONT?"))
	for line in praw:gmatch("[^\r\n]+") do
		local cid, ptype, apn = line:match('%+CGDCONT:%s*(%d+),"([^"]*)","([^"]*)"')
		if cid then
			profiles[#profiles + 1] = { cid = tonumber(cid), type = ptype, apn = apn }
		end
	end
	http.out({ ok = true, sessions = sessions, profiles = profiles, raw = (raw:sub(1, 2000)) })
end

return M
