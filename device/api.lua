#!/usr/bin/lua
-- Cat Q10 控制台后端（M0）
-- 入口：/cgi-bin/api.lua?m=<whoami|login|logout|status>
-- 鉴权：复用 LuCI 的 ubus session（sysauth Cookie）
-- 说明：不依赖 luci.http 的请求上下文，直接按 CGI 规范读写

local util = require "luci.util"
local jsonc = require "luci.jsonc"
local sys = require "luci.sys"

local CRICLI = "/usr/bin/cricli"
local ATCLI = "/usr/bin/atcli"

-- ---------------------------------------------------------------- 工具

local function env(k)
	return os.getenv(k) or ""
end

local function sh(cmd, secs)
	local full = cmd .. " 2>/dev/null"
	if secs then
		-- 后台看门狗：命令超过 secs 秒未结束则强杀，避免 modem 无响应拖死 CGI
		full = "( " .. cmd .. " ) 2>/dev/null & P=$!; " ..
			"( sleep " .. secs .. "; kill -9 $P 2>/dev/null ) >/dev/null 2>&1 & W=$!; " ..
			"wait $P; kill $W 2>/dev/null"
	end
	local f = io.popen(full)
	if not f then return "" end
	local out = f:read("*a") or ""
	f:close()
	return out
end

local function rf(path)
	local f = io.open(path, "r")
	if not f then return "" end
	local s = f:read("*a") or ""
	f:close()
	return (s:gsub("%s+$", ""))
end

local function cricli(cmd)
	return sh(CRICLI .. " " .. cmd)
end

-- 简单的 /tmp 文件缓存（CGI 每次请求都是新进程）
local function cache_read(key)
	local f = io.open("/tmp/cq10_cache_" .. key, "r")
	if not f then return nil, nil end
	local s = f:read("*a") or ""
	f:close()
	local ts, body = s:match("^(%d+)\n(.*)$")
	if not ts then return nil, nil end
	return tonumber(ts), body
end

local function cache_write(key, body)
	local f = io.open("/tmp/cq10_cache_" .. key, "w")
	if not f then return end
	f:write(tostring(os.time()), "\n", body)
	f:close()
end

-- 两次 /proc/stat 采样求 CPU 使用率（首次调用返回 nil）
local function cpu_usage()
	local cpu = rf("/proc/stat"):match("^cpu%s+([^\r\n]+)")
	if not cpu then return nil end
	local vals = {}
	for v in cpu:gmatch("%d+") do vals[#vals + 1] = tonumber(v) end
	local idle = (vals[4] or 0) + (vals[5] or 0)
	local total = 0
	for i = 1, math.min(8, #vals) do total = total + vals[i] end

	local _, prev = cache_read("cpu")
	cache_write("cpu", idle .. " " .. total)

	if not prev then return nil end
	local pidle, ptotal = prev:match("^(%d+)%s+(%d+)")
	pidle, ptotal = tonumber(pidle), tonumber(ptotal)
	if not ptotal or total <= ptotal then return nil end
	local usage = (1 - (idle - pidle) / (total - ptotal)) * 100
	if usage < 0 then usage = 0 elseif usage > 100 then usage = 100 end
	return math.floor(usage + 0.5)
end

local function tonum(v)
	return tonumber(v)
end

local function trim(s)
	return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function getcookie(name)
	local c = env("HTTP_COOKIE")
	for k, v in c:gmatch("([^;=]+)=([^;]*)") do
		if trim(k) == name then return v end
	end
	return nil
end

-- ---------------------------------------------------------------- 输出

local REASON = {
	[200] = "OK", [400] = "Bad Request", [401] = "Unauthorized",
	[403] = "Forbidden", [404] = "Not Found", [405] = "Method Not Allowed",
	[409] = "Conflict", [500] = "Internal Server Error"
}

local function out_raw(s)
	io.write("Content-Type: application/json; charset=utf-8\r\n")
	io.write("Cache-Control: no-store\r\n")
	io.write("X-Content-Type-Options: nosniff\r\n")
	io.write("X-Frame-Options: SAMEORIGIN\r\n")
	io.write("\r\n")
	io.write(s)
end

local function out(tbl, code)
	if code then
		io.write(string.format("Status: %d %s\r\n", code, REASON[code] or "Error"))
	end
	out_raw(jsonc.stringify(tbl))
end

local function fail(msg, code)
	out({ ok = false, error = msg }, code or 400)
end

-- ---------------------------------------------------------------- 会话

local sid = getcookie("sysauth")
local sdat

if sid then
	local ok, r = pcall(function()
		return util.ubus("session", "get", { ubus_rpc_session = sid })
	end)
	if ok then sdat = r end
end

local authed = type(sdat) == "table" and type(sdat.values) == "table"
	and type(sdat.values.token) == "string"

local user = authed and sdat.values.username or nil
local csrf = authed and sdat.values.token or nil

-- ---------------------------------------------------------------- 请求

local function read_body()
	local len = tonumber(env("CONTENT_LENGTH"))
	if not len or len <= 0 then return {} end
	local raw = io.stdin:read(len)
	if not raw or raw == "" then return {} end
	local ok, data = pcall(jsonc.parse, raw)
	if ok and type(data) == "table" then return data end
	return {}
end

local function method_is(m)
	return env("REQUEST_METHOD"):upper() == m
end

-- uhttpd 不向 CGI 透传自定义请求头，因此 POST 体统一只读一次，CSRF 走 body 字段
local req_body = {}
if method_is("POST") then req_body = read_body() end

local m = env("QUERY_STRING"):match("m=([%w_]+)") or ""

-- ---------------------------------------------------------------- 数据采集

local function parse_ecell(raw)
	raw = raw or sh(ATCLI .. " 'AT+ECELL'")
	local line = raw:match("%+ECELL:%s*([^\r\n]+)")
	if not line then return nil end

	local f, i = {}, 1
	for part in (line .. ","):gmatch("([^,]*),") do
		f[i] = part
		i = i + 1
	end

	local n = tonumber(f[1]) or 0
	local rsrp_raw = tonumber(f[8])
	local sinr_raw = tonumber(f[13])
	local rsrp, sinr

	if rsrp_raw and rsrp_raw ~= 255 then rsrp = rsrp_raw - 156 end
	if sinr_raw and sinr_raw ~= 255 then
		sinr = math.floor((sinr_raw * 0.5 - 23) * 10 + 0.5) / 10
	end

	local list = {}
	for i = 0, n do
		local base = 7 + i * 15
		local p = tonumber(f[base])
		if p then
			local rr = tonumber(f[base + 1])
			local ss = tonumber(f[base + 6])
			list[#list + 1] = {
				pci = p,
				arfcn = tonumber(f[base + 9]),
				rsrp = (rr and rr ~= 255) and (rr - 156) or nil,
				sinr = (ss and ss ~= 255)
					and (math.floor((ss * 0.5 - 23) * 10 + 0.5) / 10) or nil,
				serving = (i == 0)
			}
		end
	end

	return {
		neighbors = n,
		list = list,
		tac_hex = f[4],
		pci = tonumber(f[7]),
		arfcn = tonumber(f[16]),
		rsrp = rsrp,
		sinr = sinr
	}
end

-- 解析 cricli get_ca_meas 的 NR 载波测量表（PCC + SCC1..SCCn 的 RSRP/rank）
local function parse_ca_meas(raw)
	raw = raw or cricli("get_ca_meas")
	local list = {}
	for role, pl, rank, brsrp in raw:gmatch(
		"([%a]+%d*)%s*%-%s*path_loss:%s*(%-?%d+)%s*dbm%s*,%s*(%d+)%s*rank%s*,%s*brsrp:%s*(%-?%d+)%s*%a*%s*,") do
		local low = role:lower()
		list[#list + 1] = {
			role = (low == "pcc") and "PCELL" or role:upper(),
			rsrp = tonumber(brsrp),
			rank = tonumber(rank),
			path_loss = tonumber(pl)
		}
	end
	return list
end

-- 解析 cricli get_cell_info 的主/辅载波频段、PCI、ARFCN、带宽码
local function parse_cell_info(raw)
	raw = raw or cricli("get_cell_info")
	local info = { pcc = {}, sccs = {} }
	info.pcc.band = tonum(raw:match("pcc_band:%s*(%d+)"))
	info.pcc.pci = tonum(raw:match("pcc_pci:%s*(%d+)"))
	info.pcc.arfcn = tonum(raw:match("pcc_arfcn:%s*(%d+)"))
	info.pcc.bw_code = tonum(raw:match("pcc_dl_bandwidth:%s*(%d+)"))
	local cur
	for line in raw:gmatch("[^\r\n]+") do
		if line:find("scc_type:", 1, true) then
			cur = { role = "SCC" .. (#info.sccs + 1) }
			info.sccs[#info.sccs + 1] = cur
		end
		if cur then
			local v = tonum(line:match("scc_band:%s*(%d+)"))
			if v then cur.band = v end
			v = tonum(line:match("scc_pci:%s*(%d+)"))
			if v then cur.pci = v end
			v = tonum(line:match("scc_arfcn:%s*(%d+)"))
			if v then cur.arfcn = v end
			v = tonum(line:match("scc_dl_bandwidth:%s*(%d+)"))
			if v then cur.bw_code = v end
			v = tonum(line:match("scc_state:%s*(%d+)"))
			if v then cur.state = v end
		end
	end
	return info
end

local function read_temp(raw)
	raw = raw or sh('for z in /sys/class/thermal/thermal_zone*; do echo "$(cat $z/type 2>/dev/null)=$(cat $z/temp 2>/dev/null)"; done')
	local t = {}
	for name, val in raw:gmatch("([^=\r\n]+)=([^\r\n]*)") do
		local n = tonumber(val)
		if n then t[trim(name)] = string.format("%.1f", n / 1000) end
	end
	return t
end

local function build_status()
	-- 所有外部命令合成一次 shell 调用，避免每次 popen 的进程启动开销
	local batch = sh("(\n" .. table.concat({
		"echo @@EC@@; " .. ATCLI .. " 'AT+ECELL'",
		"echo @@OP@@; " .. CRICLI .. " operator",
		"echo @@RAT@@; " .. CRICLI .. " rat",
		"echo @@BAND@@; " .. CRICLI .. " band",
		"echo @@CI@@; " .. CRICLI .. " get_cell_info",
		"echo @@CM@@; " .. CRICLI .. " get_ca_meas",
		"echo @@WS@@; " .. CRICLI .. " wwan_stats",
		"echo @@WC@@; " .. CRICLI .. " wwan_config",
		"echo @@ATT@@; " .. CRICLI .. " attach_state",
		"echo @@QOS@@; " .. ATCLI .. " 'AT+C5GQOSRDP=1'",
		"echo @@TEMP@@; for z in /sys/class/thermal/thermal_zone*; do " ..
			"echo \"$(cat $z/type 2>/dev/null)=$(cat $z/temp 2>/dev/null)\"; done",
		"echo @@UNAME@@; uname -r"
	}, "\n") .. "\n)", 25)

	local sec, cur = {}, nil
	for line in batch:gmatch("[^\r\n]+") do
		local k = line:match("^@@([%u_]+)@@$")
		if k then
			cur = k
			sec[k] = {}
		elseif cur then
			table.insert(sec[cur], line)
		end
	end
	local function part(k)
		return table.concat(sec[k] or {}, "\n")
	end

	local cell = parse_ecell(part("EC"))
	local pci = cell and cell.pci or nil
	local arfcn = cell and cell.arfcn or nil
	local tac_hex = ((cell and cell.tac_hex) or ""):gsub("[^%x]", "")
	local tac = tac_hex ~= "" and ("0x" .. tac_hex) or nil

	local op_raw = part("OP")
	local op_name, op_mcc = op_raw:match("([^\r\n]-)%s*%((%d+)%)")
	local rat = trim(part("RAT"):match("RAT:%s*(%w+)") or "")
	local band_raw = part("BAND")
	local band = tonum(band_raw:match("NR5G%s+Band%s+(%d+)"))
		or tonum(band_raw:match("LTE%s+E-?UTRAN Band%s+(%d+)"))
	local bw = band_raw:match("NR5G%s+(%d+%s*MHz)") or band_raw:match("LTE%s+([%d%.]+%s*MHz)")
	bw = bw and trim(bw) or nil

	-- get_ca_meas 只给 RSRP/rank；get_cell_info 给 band/PCI/ARFCN/带宽，按载波序号合并
	local meas = parse_ca_meas(part("CM"))
	local ci = parse_cell_info(part("CI"))
	local ca_list = {}
	local pcc = {
		role = "PCELL",
		rat = rat ~= "" and rat or nil,
		band = ci.pcc.band or band,
		pci = ci.pcc.pci or pci,
		arfcn = ci.pcc.arfcn or arfcn,
		bw = bw and tonum(bw:match("([%d%.]+)"))
	}
	if meas[1] then
		pcc.rsrp = meas[1].rsrp
		pcc.rank = meas[1].rank
		pcc.path_loss = meas[1].path_loss
	end
	ca_list[1] = pcc

	for i, s in ipairs(ci.sccs) do
		local c = {
			role = s.role,
			rat = pcc.rat,
			band = s.band,
			pci = s.pci,
			arfcn = s.arfcn,
			-- 带宽码相同则复用主载波带宽，避免猜错
			bw = (s.bw_code and ci.pcc.bw_code == s.bw_code) and pcc.bw or nil,
			state = s.state
		}
		local m = meas[i + 1]
		if m then
			c.rsrp = m.rsrp
			c.rank = m.rank
			c.path_loss = m.path_loss
		end
		ca_list[#ca_list + 1] = c
	end
	-- get_cell_info 不可用时退回测量表（只有 RSRP）
	if #ci.sccs == 0 and #meas > 1 then
		for i = 2, #meas do ca_list[#ca_list + 1] = meas[i] end
	end

	local att = part("ATT")
	local cs = trim(att:match("CS State:%s*([^\r\n]+)") or "")
	local ps = trim(att:match("PS State:%s*([^\r\n]+)") or "")

	local wstats = part("WS")
	local tx, rx = wstats:match("bytes:%s*%(%s*(%d+)%s*/%s*(%d+)%s*%)")

	-- 客户端转发的下行/上行实时计数在 rndis0；ccmni 计数由 modem 周期性汇总
	local rd_rx = tonum(rf("/sys/class/net/rndis0/statistics/rx_bytes"))
	local rd_tx = tonum(rf("/sys/class/net/rndis0/statistics/tx_bytes"))
	local net_ts = math.floor((tonumber(rf("/proc/uptime"):match("^(%S+)")) or 0) * 1000)

	local wconf = part("WC")
	local ipv4 = wconf:match("IPV4 IP address:%s*([%d%.]+)")
	local ipv6 = wconf:match("IPV6 IP address:%s*([%x:]+)")
	local dns1 = wconf:match("IPV4 Primary DNS:%s*([%d%.]+)")
	local dns2 = wconf:match("IPV4 Secondary DNS:%s*([%d%.]+)")

	local up = tonumber((rf("/proc/uptime"):match("^(%d+)") or "0"))
	local load = trim(rf("/proc/loadavg"):match("^(%S+ %S+ %S+)") or "")
	local meminfo = rf("/proc/meminfo")
	local mem_total = tonumber(meminfo:match("MemTotal:%s*(%d+)") or "")
	local mem_avail = tonumber(meminfo:match("MemAvailable:%s*(%d+)") or "")

	local temps = read_temp(part("TEMP"))
	local battery_cap = tonumber(rf("/sys/class/power_supply/rt9467-charger/capacity"))
	local battery_status = rf("/sys/class/power_supply/rt9467-charger/status")

	local release = rf("/etc/openwrt_release")

	-- 签约速率：AT+C5GQOSRDP=<cid> 返回
	-- +C5GQOSRDP: <cid>,<5QI>,<DL_GBR>,<UL_GBR>,<DL_MBR>,<UL_MBR>,<DL_AMBR>,<UL_AMBR>（kbps）
	local qos = nil
	local qline = part("QOS"):match("%+C5GQOSRDP:([^\r\n]*)")
	if qline then
		local qf, i = {}, 1
		for v in (qline .. ","):gmatch("([^,]*),") do
			qf[i] = v
			i = i + 1
		end
		qos = {
			cid = tonum(qf[1]),
			qi = tonum(qf[2]),
			dl_kbps = tonum(qf[7]),
			ul_kbps = tonum(qf[8])
		}
	end

	return {
		ok = true,
		device = {
			model = rf("/proc/sys/kernel/hostname"),
			project = rf("/proc/cei_project_id"),
			sw = rf("/proc/cei_sw_version"),
			kernel = trim(part("UNAME")),
			openwrt = release:match("DISTRIB_RELEASE='([^']+)'") or "-"
		},
		sim = {
			operator = op_name and trim(op_name) or nil,
			mccmnc = op_mcc
		},
		signal = {
			rat = rat ~= "" and rat or nil,
			rsrp = cell and cell.rsrp or nil,
			snr = cell and cell.sinr or nil
		},
		cell = {
			pci = pci,
			arfcn = arfcn,
			band = band,
			bw = bw,
			tac = tac,
			rat = rat ~= "" and rat or nil
		},
		attach = { cs = cs ~= "" and cs or nil, ps = ps ~= "" and ps or nil },
		net = {
			ipv4 = ipv4,
			ipv6 = ipv6,
			dns1 = dns1,
			dns2 = dns2,
			tx = tonum(tx),
			rx = tonum(rx),
			rd_tx = rd_tx,
			rd_rx = rd_rx,
			ts = net_ts
		},
		neighbor_count = cell and cell.neighbors or nil,
		cells = (cell and cell.list) or {},
		ca = { count = #ca_list, scc = math.max(0, #ca_list - 1), list = ca_list },
		qos = qos,
		uptime = up,
		load = load,
		mem = { total = mem_total, available = mem_avail },
		temp = { soc = temps["soc_max"], md5g = temps["md_5g"] },
		battery = { capacity = battery_cap, status = battery_status ~= "" and battery_status or nil },
		pending = (function()
			local s = rf("/tmp/cq10_pending")
			local id, _, exp = s:match("^(%S+)\t(.-)\t(%d+)")
			if not id then return nil end
			return { id = id, remain = math.max(0, (tonumber(exp) or 0) - os.time()) }
		end)(),
		lock = (function()
			local ok, parsed = pcall(jsonc.parse, rf("/data/catq10/radio_state.json"))
			if ok and type(parsed) == "table" then
				return {
					rat = parsed.last and parsed.last.mode or nil,
					band = parsed.band,
					cell = parsed.cell
				}
			end
			return {}
		end)(),
		server_time = os.date("%Y-%m-%d %H:%M:%S"),
		cpu = cpu_usage(),
		stale = (part("WS") == "" or part("CI") == "")
	}
end

-- ---------------------------------------------------------------- 审计

local AUDIT_FILE = "/data/catq10/audit.log"
local AUDIT_MAX = 100

local function audit(action, detail, who)
	local lines = {}
	for line in rf(AUDIT_FILE):gmatch("[^\r\n]+") do
		lines[#lines + 1] = line
	end
	lines[#lines + 1] = jsonc.stringify({
		ts = os.time(), user = who or user or "-", ip = env("REMOTE_ADDR"),
		action = action, detail = detail or ""
	})
	while #lines > AUDIT_MAX do table.remove(lines, 1) end
	local h = io.open(AUDIT_FILE, "w")
	if h then
		h:write(table.concat(lines, "\n") .. "\n")
		h:close()
	end
end

-- ---------------------------------------------------------------- 处理

if m == "login" then
	if not method_is("POST") then fail("请使用 POST", 405) return end

	local body = req_body
	local u = body.username
	local p = body.password

	if type(u) ~= "string" or type(p) ~= "string" or u == "" or p == "" then
		fail("用户名或密码不能为空", 400)
		return
	end

	local login = util.ubus("session", "login", {
		username = u,
		password = p,
		timeout = 3600
	})

	if type(login) ~= "table" or type(login.ubus_rpc_session) ~= "string" then
		sh("sleep 1")
		audit("login.fail", tostring(u), tostring(u))
		fail("用户名或密码错误", 400)
		return
	end

	local nsid = login.ubus_rpc_session
	local token = (sys.uniqueid and sys.uniqueid(16)) or tostring(os.time())
	util.ubus("session", "set", {
		ubus_rpc_session = nsid,
		values = { token = token }
	})

	io.write("Set-Cookie: sysauth=" .. nsid .. "; path=/; SameSite=Strict; HttpOnly\r\n")
	audit("login.ok", u, u)
	out({ ok = true, user = u, token = token })
	return
end

if not authed then
	out({ ok = false, need_login = true, error = "未登录" }, 401)
	return
end

if m == "logout" then
	if not method_is("POST") then fail("请使用 POST", 405) return end
	util.ubus("session", "destroy", { ubus_rpc_session = sid })
	io.write('Set-Cookie: sysauth=; path=/; expires=Thu, 01 Jan 1970 00:00:00 GMT\r\n')
	out({ ok = true })
	return
end

-- 写操作 CSRF 校验（token 放在 POST body，避免跨站读取）
if method_is("POST") then
	local t = req_body._csrf or env("HTTP_X_CSRF_TOKEN")
	if t ~= csrf then
		fail("CSRF 校验失败，请刷新页面", 403)
		return
	end
end

-- ---------------------------------------------------------------- 控制接口

local RAT_BITS = { lte = 16, nr = 64, both = 80 }
local STATE_FILE = "/data/catq10/radio_state.json"
local PENDING_FILE = "/tmp/cq10_pending"

local function load_state()
	local ok, parsed = pcall(jsonc.parse, rf(STATE_FILE))
	if ok and type(parsed) == "table" then return parsed end
	return {}
end

local function save_state(state)
	local f = io.open(STATE_FILE, "w")
	if f then
		f:write(jsonc.stringify(state))
		f:close()
	end
end

local function pending_read()
	local f = io.open(PENDING_FILE, "r")
	if not f then return nil end
	local s = f:read("*a") or ""
	f:close()
	local id, cmd, exp = s:match("^(%S+)\t(.-)\t(%d+)")
	if not id then return nil end
	return { id = id, cmd = cmd, expiry = tonumber(exp) }
end

local function clear_pending()
	os.remove(PENDING_FILE)
end

local function begin_pending(cmd)
	local id = (sys.uniqueid and sys.uniqueid(16))
		or (tostring(os.time()) .. tostring(math.random(100000)))
	local expiry = os.time() + 90
	local f = io.open(PENDING_FILE, "w")
	if f then
		f:write(id .. "\t" .. cmd .. "\t" .. expiry)
		f:close()
	end
	local script = "( sleep 90; P=$(cat /tmp/cq10_pending 2>/dev/null | cut -f1); " ..
		"if [ \"$P\" = \"" .. id .. "\" ]; then " .. cmd .. " >/dev/null 2>&1; " ..
		"rm -f /tmp/cq10_pending; fi ) >/dev/null 2>&1 &"
	os.execute(script)
	return id, expiry
end

local function pref_bits()
	local line = cricli("get_pref_rat"):match("Preferred RAT:%s*([^\r\n]+)") or ""
	local bits = 0
	if line:find("UMTS") then bits = bits + 8 end
	if line:find("LTE") then bits = bits + 16 end
	if line:find("NR5G") then bits = bits + 64 end
	if bits == 0 then bits = 88 end
	return bits
end

local function parse_band_section(out, lte_key, nr_key)
	local lte, nr, sec = {}, {}, nil
	for line in out:gmatch("[^\r\n]+") do
		if line:find(lte_key, 1, true) then
			sec = "lte"
		elseif line:find(nr_key, 1, true) then
			sec = "nr"
		elseif sec == "lte" then
			local b = line:match("LTE EUTRAN Band%s+(%d+)")
			if b then lte[#lte + 1] = tonumber(b) end
		elseif sec == "nr" then
			local b = line:match("NR5G Band%s+(%d+)")
			if b then nr[#nr + 1] = tonumber(b) end
		end
	end
	return lte, nr
end

local function enabled_bands()
	return parse_band_section(cricli("get_band_mode"), "LTE band enabled:", "NR5G band enabled:")
end

local function supported_bands()
	return parse_band_section(cricli("band_cap"), "LTE band capability:", "NR5G band capability:")
end

local function join_bands(list)
	local t = {}
	for _, v in ipairs(list) do t[#t + 1] = tostring(v) end
	return table.concat(t, ",")
end

local function quote_bands(list)
	return "'" .. join_bands(list) .. "'"
end

local function sanitize_bands(input, allowed)
	local result, seen = {}, {}
	if type(input) ~= "table" then return result end
	local ok = true
	for _, v in ipairs(input) do
		local n = tonumber(v)
		if not n or not allowed[n] then
			ok = false
			break
		end
		if not seen[n] then
			seen[n] = true
			result[#result + 1] = n
		end
	end
	if not ok then return nil end
	table.sort(result)
	return result
end

if m == "rat" then
	local body = req_body
	local mode = body.mode
	local target = RAT_BITS[mode]
	if not target then fail("mode 必须是 lte / nr / both", 400) return end

	local prev = pref_bits()
	local res = cricli("set_pref_rat " .. target)
	if not res:match("rc:%s*0") then
		fail("切换失败: " .. trim(res), 500)
		return
	end

	local state = load_state()
	state.last = { prev = prev, target = target, mode = mode, ts = os.time() }
	save_state(state)
	audit("rat.set", mode)

	local id, expiry = begin_pending("/usr/bin/cricli set_pref_rat " .. prev)
	out({
		ok = true, mode = mode, target = target, prev = prev,
		pending_id = id, revert_in = 90, expiry = expiry
	})
	return
end

if m == "bands" then
	local en_lte, en_nr = enabled_bands()
	local cap_lte, cap_nr = supported_bands()
	out({
		ok = true,
		enabled = { lte = en_lte, nr = en_nr },
		supported = { lte = cap_lte, nr = cap_nr }
	})
	return
end

-- ---------------------------------------------------------------- WiFi

local IW = "/usr/sbin/iw"
local WIFI_CONFIG = "/etc/wireless/wifi_config.txt"

local function wifi_sections()
	local cfg, types = {}, {}
	local out = sh("uci show wireless")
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
	for line in rf("/tmp/dhcp.leases"):gmatch("[^\r\n]+") do
		local mac, ip = line:match("^%S+%s+(%S+)%s+(%S+)")
		if mac then map[mac:lower()] = ip end
	end
	for ip, mac in sh("ip -4 neigh show"):gmatch("([%d%.]+)%s+dev%s+%S+%s+lladdr%s+([%x:]+)") do
		if map[mac:lower()] == nil then map[mac:lower()] = ip end
	end
	return map
end

local function wifi_band_info(cfg, types)
	local wc = rf(WIFI_CONFIG)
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
				local info = sh(IW .. " dev " .. name .. " info")
				local actual_ssid = info:match("ssid%s+([^\r\n]+)")
				local actual_ch = tonumber(info:match("channel%s+(%d+)"))
				local width = tonumber(info:match("width:%s*(%d+)%s*MHz"))

				local clients = {}
				local ips = ip_by_mac()
				local dump = sh(IW .. " dev " .. name .. " station dump")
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

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function run_ok(cmd)
	local rc = os.execute(cmd)
	return rc == 0 or rc == true
end

if m == "wifi" then
	local cfg, types = wifi_sections()
	local start = io.open("/tmp/cq10_wifi_reload.start", "r")
	local done = io.open("/tmp/cq10_wifi_reload.done", "r")
	if start then start:close() end
	if done then done:close() end
	out({
		ok = true,
		bands = wifi_band_info(cfg, types),
		reloading = (start ~= nil and done == nil)
	})
	return
end

if m == "wifi_set" then
	local body = req_body
	local band = body.band
	local allowed_ch = ALLOWED_CHANNELS[band]
	local allowed_ht = ALLOWED_HTMODE[band]
	if not allowed_ch or not allowed_ht then fail("band 必须是 2g 或 5g", 400) return end

	local info = wifi_lookup(band)
	if not info then fail("未找到无线配置", 500) return end

	local ssid = body.ssid
	local key = body.key
	local hidden = body.hidden and "1" or "0"
	local disabled = body.enabled and "0" or "1"
	local channel = tonumber(body.channel)
	local htmode = body.htmode

	if type(ssid) ~= "string" or #ssid < 1 or #ssid > 32 or ssid:find("[\r\n]") then
		fail("SSID 长度必须为 1–32 字节且不能包含换行", 400)
		return
	end
	if type(key) ~= "string" or #key < 8 or #key > 63 or key:find("[\r\n]") then
		fail("WiFi 密码长度必须为 8–63 位", 400)
		return
	end
	if not channel or not allowed_ch[channel] then
		fail("信道不合法", 400)
		return
	end
	if type(htmode) ~= "string" or not allowed_ht[htmode] then
		fail("频宽模式不合法", 400)
		return
	end

	local cmds = {
		"uci set wireless." .. info.device .. ".channel=" .. tostring(channel),
		"uci set wireless." .. info.device .. ".htmode=" .. shq(htmode),
		"uci set wireless." .. info.section .. ".ssid=" .. shq(ssid),
		"uci set wireless." .. info.section .. ".key=" .. shq(key),
		"uci set wireless." .. info.section .. ".hidden=" .. hidden,
		"uci set wireless." .. info.section .. ".disabled=" .. disabled,
		"uci commit wireless"
	}

	if not run_ok(table.concat(cmds, " && ")) then
		fail("写入无线配置失败", 500)
		return
	end
	audit("wifi.set", band .. " enabled=" .. tostring(body.enabled) ..
		" ssid=" .. ssid .. " ch=" .. channel .. " ht=" .. htmode .. " hidden=" .. hidden)

	sh("rm -f /tmp/cq10_wifi_reload.done; touch /tmp/cq10_wifi_reload.start")
	os.execute("( /sbin/wifi reload >/tmp/cq10_wifi_reload.log 2>&1; " ..
		"touch /tmp/cq10_wifi_reload.done ) >/dev/null 2>&1 &")

	out({ ok = true, message = "配置已保存，WiFi 正在重启", reloading = true })
	return
end

-- ---------------------------------------------------------------- 局域网（LAN）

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

if m == "lan" then
	local ip = trim(sh("uci -q get network.lan.ipaddr"))
	local mask = trim(sh("uci -q get network.lan.netmask"))
	if mask == "" then mask = "255.255.255.0" end
	local ignore = trim(sh("uci -q get dhcp.lan.ignore"))
	local start = tonumber((trim(sh("uci -q get dhcp.lan.start")))) or 100
	local limit = tonumber((trim(sh("uci -q get dhcp.lan.limit")))) or 150
	if limit < 1 then limit = 1 end
	local leasetime = trim(sh("uci -q get dhcp.lan.leasetime"))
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

	out({
		ok = true,
		ipaddr = ip,
		netmask = mask,
		dhcp = (ignore ~= "1"),
		pool_start = pool_start,
		pool_end = pool_end,
		leasetime = leasetime
	})
	return
end

if m == "lan_set" then
	local body = req_body
	local ip = trim(body.ipaddr or "")
	local mask = body.netmask or "255.255.255.0"
	local dhcp = body.dhcp and true or false
	local leasetime = body.leasetime or "12h"

	if mask ~= "255.255.255.0" and mask ~= "255.255.0.0" then
		fail("子网掩码仅支持 255.255.255.0 或 255.255.0.0", 400)
		return
	end
	local n = ip2n(ip)
	if not n then fail("IP 地址格式不正确", 400) return end
	if n < 16777216 or n > 4286513663 then
		fail("IP 地址超出私有网段范围", 400)
		return
	end
	if not is_private_ip(n) then
		fail("仅支持私有网段（10.x / 172.16-31.x / 192.168.x）", 400)
		return
	end

	local net = ip2n(mask)
	local block = 4294967296 - net
	local base = n - (n % block)
	local bcast = base + block - 1
	if n == base or n == bcast then
		fail("IP 地址不能是网络地址或广播地址", 400)
		return
	end

	local ps, pe
	if dhcp then
		ps = ip2n(trim(body.pool_start or ""))
		pe = ip2n(trim(body.pool_end or ""))
		if not ps or not pe then fail("DHCP 地址池格式不正确", 400) return end
		if ps < base + 1 or pe > bcast - 1 then
			fail("DHCP 地址池必须位于当前网段内", 400)
			return
		end
		if ps > pe then fail("地址池起始地址不能大于结束地址", 400) return end
		if ps <= n and n <= pe then
			fail("地址池不能包含路由器自身地址", 400)
			return
		end
		if pe - ps + 1 > 1000 then
			fail("DHCP 地址池过大（上限 1000 个）", 400)
			return
		end
	end

	local lt_ok = false
	for _, v in ipairs({ "1h", "6h", "12h", "24h", "168h" }) do
		if leasetime == v then lt_ok = true end
	end
	if not lt_ok then leasetime = "12h" end

	local old_ip = trim(sh("uci -q get network.lan.ipaddr"))
	local cmds = {
		"uci set network.lan.proto=static",
		"uci set network.lan.ipaddr=" .. shq(ip),
		"uci set network.lan.netmask=" .. shq(mask),
		"uci set dhcp.lan.ignore=" .. (dhcp and "0" or "1")
	}
	if dhcp then
		local startoff = ps - base
		local limitn = pe - ps + 1
		cmds[#cmds + 1] = "uci set dhcp.lan.start=" .. tostring(startoff)
		cmds[#cmds + 1] = "uci set dhcp.lan.limit=" .. tostring(limitn)
		cmds[#cmds + 1] = "uci set dhcp.lan.leasetime=" .. shq(leasetime)
	end
	cmds[#cmds + 1] = "uci commit network"
	cmds[#cmds + 1] = "uci commit dhcp"

	if not run_ok(table.concat(cmds, " && ")) then
		fail("写入局域网配置失败", 500)
		return
	end

	local changed = (old_ip ~= ip)
	if changed then
		os.execute("( sleep 5; /sbin/reload_config ) >/dev/null 2>&1 &")
	else
		os.execute("( /sbin/reload_config ) >/dev/null 2>&1 &")
	end

	audit("lan.set", "ip=" .. ip .. " mask=" .. mask .. " dhcp=" .. tostring(dhcp) ..
		(dhcp and (" pool=" .. trim(body.pool_start or "") .. "-" .. trim(body.pool_end or "")) or ""))

	out({
		ok = true,
		changed = changed,
		old_ip = old_ip,
		new_ip = ip,
		delay = changed and 5 or 0,
		message = changed and "配置已保存，5 秒后生效" or "配置已保存"
	})
	return
end

-- ---------------------------------------------------------------- 短信

local AT_LOCK = "/var/lock/dlink-cellular.t750"
local ok_nixio, nixio = pcall(require, "nixio")

local function at_now()
	if nixio and nixio.gettimeofday then
		local t = nixio.gettimeofday()
		if type(t) == "table" then return t.sec + t.usec / 1000000 end
		return t
	end
	return os.time()
end

local function at_sleep(sec)
	if nixio and nixio.nanosleep then
		local s = math.floor(sec)
		local ns = math.floor((sec - s) * 1000000000)
		nixio.nanosleep(s, ns)
	else
		os.execute("sleep " .. tostring(sec))
	end
end

local function at_lock(timeout_ms)
	local deadline = at_now() + (timeout_ms or 5000) / 1000
	local tries = 0
	repeat
		local r = os.execute("mkdir " .. AT_LOCK .. " 2>/dev/null")
		if r == 0 or r == true then return true end
		tries = tries + 1
		if tries % 40 == 0 then
			local p = io.popen("stat -c %Y " .. AT_LOCK .. " 2>/dev/null")
			local mt = p and tonumber(p:read("*l") or "") or nil
			if p then p:close() end
			if mt and os.time() - mt > 45 then
				os.execute("rmdir " .. AT_LOCK .. " 2>/dev/null")
			end
		end
		at_sleep(0.05)
	until at_now() >= deadline
	return false
end

local function at_unlock()
	os.execute("rmdir " .. AT_LOCK .. " 2>/dev/null")
end

local function at_open()
	if not ok_nixio then return nil end
	local s = nixio.socket("inet", "stream")
	if not s then return nil end
	s:setblocking(true)
	local okc = s:connect("127.0.0.1", 17171)
	s:setblocking(false)
	if not okc then s:close() return nil end
	return s
end

local function at_pump(s, timeout_ms)
	local buf, start, last = "", at_now(), at_now()
	while at_now() - start < (timeout_ms or 2000) / 1000 do
		local d = s:recv(8192)
		if d and #d > 0 then
			buf = buf .. d
			last = at_now()
			local tail = buf:sub(-24)
			if tail:find("OK\r\n", 1, true) or tail:find("ERROR", 1, true)
				or tail:find(">", 1, true) then break end
		else
			if buf ~= "" and (at_now() - last) > 0.25 then break end
			at_sleep(0.01)
		end
	end
	return buf
end

local function at_cmd(s, cmd, timeout_ms)
	s:send(cmd .. "\r")
	return at_pump(s, timeout_ms or 2000)
end

local function to_ucs2_hex(str)
	local out, i, len = {}, 1, #str
	while i <= len do
		local c = str:byte(i)
		local cp, n
		if c < 0x80 then cp, n = c, 1
		elseif c < 0xE0 then cp, n = (c % 0x20) * 0x40 + ((str:byte(i + 1) or 0) % 0x40), 2
		elseif c < 0xF0 then
			cp, n = (c % 0x10) * 0x1000 + ((str:byte(i + 1) or 0) % 0x40) * 0x40
				+ ((str:byte(i + 2) or 0) % 0x40), 3
		else cp, n = 0xFFFD, 4 end
		if cp > 0xFFFF then cp = 0xFFFD end
		out[#out + 1] = string.format("%04X", cp)
		i = i + n
	end
	return table.concat(out)
end

local function is_ascii(str)
	return not str:find("[\128-\255]")
end

local function ucs2_hex_utf8(hex)
	local out = {}
	for i = 1, #hex - 3, 4 do
		local cp = tonumber(hex:sub(i, i + 3), 16)
		if cp then
			if cp < 0x80 then
				out[#out + 1] = string.char(cp)
			elseif cp < 0x800 then
				out[#out + 1] = string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
			else
				out[#out + 1] = string.char(0xE0 + math.floor(cp / 0x1000),
					0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
			end
		end
	end
	return table.concat(out)
end

-- 通过 AT 通道发送短信；返回 ok, 错误文本
local function at_send_sms(number, text)
	if not at_lock(10000) then return false, "AT 通道忙" end
	local s = at_open()
	if not s then at_unlock() return false, "AT 通道不可用" end
	at_pump(s, 150)
	local stale = at_pump(s, 300)
	if stale:find(">", 1, true) then
		s:send(string.char(27))
		at_pump(s, 800)
	end
	local body, num_field
	if is_ascii(text) then
		at_cmd(s, 'AT+CSCS="GSM"', 1500)
		body, num_field = text, number
	else
		at_cmd(s, 'AT+CSCS="UCS2"', 1500)
		body, num_field = to_ucs2_hex(text), number
	end
	at_cmd(s, "AT+CMGF=1", 3000)
	at_cmd(s, "AT+CSMP=17,167,0," .. (is_ascii(text) and "0" or "8"), 3000)
	local prompt = at_cmd(s, 'AT+CMGS="' .. num_field .. '"', 6000)
	local resp = prompt
	if prompt:find(">", 1, true) then
		s:send(body .. string.char(26) .. "\r")
		resp = at_pump(s, 30000)
		if not resp:find("OK", 1, true) and not resp:find("ERROR", 1, true) then
			resp = resp .. at_pump(s, 15000)
		end
		if not resp:find("OK", 1, true) and resp:find(">", 1, true) then
			s:send(string.char(27))
			at_pump(s, 800)
		end
	end
	s:close()
	at_unlock()
	if resp:find("ERROR", 1, true) then return false, "modem 返回 ERROR" end
	if resp:find("OK", 1, true) or resp:find("+CMGS", 1, true) then return true end
	return false, "未收到发送回执"
end

local SMS_DB = "/data/misc/smsDB.db"

local function sqlite(sql)
	return sh("sqlite3 " .. shq(SMS_DB) .. " " .. shq(sql))
end

local SMS_ERR = {
	[1] = "modem 无响应",
	[2] = "短信消息队列未就绪（固件 WMS 异常或 SIM 未开通短信）",
	[3] = "参数错误",
	[4] = "存储已满"
}

-- cricli 把 UCS2 代理对（emoji 等）按 CESU-8 写进库（ED A0.. / ED B0..），
-- 浏览器无法解码；这里转成标准 4 字节 UTF-8。
local function fix_surrogates(s)
	if not s:find("\237[\160-\175]") then return s end
	local out, i, n = {}, 1, #s
	while i <= n do
		local b1, b2, b3 = s:byte(i, i + 2)
		local b4, b5, b6 = s:byte(i + 3, i + 5)
		if b1 == 0xED and b2 and b3 and b2 >= 0xA0 and b2 <= 0xAF
			and b4 == 0xED and b5 and b5 >= 0xB0 and b5 <= 0xBF and b6 then
			local hi = ((b1 % 0x10) * 0x1000) + ((b2 % 0x40) * 0x40) + (b3 % 0x40)
			local lo = ((b4 % 0x10) * 0x1000) + ((b5 % 0x40) * 0x40) + (b6 % 0x40)
			local cp = 0x10000 + (hi - 0xD800) * 0x400 + (lo - 0xDC00)
			out[#out + 1] = string.char(
				0xF0 + math.floor(cp / 0x40000),
				0x80 + math.floor(cp / 0x1000) % 0x40,
				0x80 + math.floor(cp / 0x40) % 0x40,
				0x80 + cp % 0x40)
			i = i + 6
		else
			out[#out + 1] = string.char(b1)
			i = i + 1
		end
	end
	return table.concat(out)
end

if m == "sms" then
	local raw = sh("sqlite3 -separator '|~|' " .. shq(SMS_DB) .. " " ..
		shq("select ID,PHONE,DATETIME,READ,replace(replace(CONTENT,char(10),' '),char(13),' ') from sms order by ID desc limit 100;"))
	local list, unread = {}, 0
	for line in raw:gmatch("[^\r\n]+") do
		local id, phone, dt, read, content = line:match("^(%d+)|~|(.-)|~|(.-)|~|(%d+)|~|(.*)$")
		if id then
			local rd = (read == "1")
			if not rd then unread = unread + 1 end
			list[#list + 1] = {
				id = tonumber(id), phone = phone, datetime = dt,
				read = rd, content = fix_surrogates(content)
			}
		end
	end
		-- 说明：这里只读本地库。modem 的 get_msg_list 由 sms_sync.lua 低频同步，
		-- 页面 20 秒轮询若直接查 modem，会把厂商 WMS 打挂（error 2）
		-- 长短信分片合并：同号码、同时间且 ID 相邻的分片拼为一条
	local groups = {}
	for i = 1, #list do
		local cur = list[i]
		local g = groups[#groups]
		local cid = tonumber(cur.id)
		local pid = g and tonumber(g[#g].id)
		if g and cid and pid and pid - cid == 1
			and g[1].phone == cur.phone and g[1].datetime == cur.datetime then
			g[#g + 1] = cur
		else
			groups[#groups + 1] = { cur }
		end
	end

	local merged = {}
	for _, g in ipairs(groups) do
		if #g == 1 then
			local m = g[1]
			merged[#merged + 1] = {
				id = m.id, ids = { m.id }, phone = m.phone,
				datetime = m.datetime, read = m.read, content = m.content
			}
		else
			-- 分片到达顺序不固定：长分片在前、短尾片在后，同长按 ID 倒序
			table.sort(g, function(a, b)
				local la, lb = #(a.content or ""), #(b.content or "")
				if la ~= lb then return la > lb end
				return (tonumber(a.id) or 0) > (tonumber(b.id) or 0)
			end)
			local parts, ids, rd = {}, {}, true
			for _, seg in ipairs(g) do
				parts[#parts + 1] = seg.content or ""
				ids[#ids + 1] = seg.id
				rd = rd and seg.read
			end
			merged[#merged + 1] = {
				id = ids[1], ids = ids, phone = g[1].phone,
				datetime = g[1].datetime, read = rd,
				content = table.concat(parts)
			}
		end
	end

	unread = 0
	for _, msg in ipairs(merged) do
		if not msg.read then unread = unread + 1 end
	end

	out({ ok = true, messages = merged, unread = unread })
	return
end

-- 手动触发 SIM 短信同步（限频 20 秒），结果写入 smsDB.db
if m == "sms_sync" then
	local LAST = "/tmp/cq10_sms_last"
	local f = io.open(LAST, "r")
	local last = f and tonumber(f:read("*l") or "") or nil
	if f then f:close() end
	local now = os.time()
	if last and now - last < 20 then
		out({ ok = true, skipped = true })
		return
	end
	local w = io.open(LAST, "w")
	if w then w:write(tostring(now)) w:close() end
	sh("/usr/bin/lua /usr/lib/catq10/sms_sync.lua", 25)
	local ok = true
	local res = cricli("sms_capacity")
	if tonumber(res:match("error:%s*(%d+)")) ~= 0 then ok = false end
	out({ ok = ok, message = ok and "已同步" or "modem 短信服务未就绪，请稍后重试" })
	return
end

if m == "sms_send" then
	local body = req_body
	local number = trim(tostring(body.number or "")):gsub("[%s%-]", "")
	local text = body.text

	if not number:match("^%+?%d%d+$") or #number > 20 then
		fail("手机号格式不正确", 400)
		return
	end
	local nchars = 0
	if type(text) == "string" then
		_, nchars = text:gsub("[^\128-\191]", "")
	end
	if type(text) ~= "string" or nchars < 1 or nchars > 70 or text:find("[%z\1-\31]") then
		fail("短信内容需为 1–70 个字符且不能包含控制字符", 400)
		return
	end

	local at_ok, at_err = at_send_sms(number, text)
	if at_ok then
		audit("sms.send", number .. " via at")
		out({ ok = true, message = "短信已通过 AT 通道提交发送" })
		return
	end

	local res = cricli("send_sms " .. shq(number) .. " " .. shq(text))
	local err = tonumber(res:match("error:%s*(%d+)"))
	if err ~= 0 then
		audit("sms.send_fail", number .. " at=" .. tostring(at_err) .. " error=" .. tostring(err))
		fail("短信发送失败：AT " .. tostring(at_err) .. "；厂商接口 " ..
			(SMS_ERR[err] or ("error " .. tostring(err))), 500)
		return
	end
	audit("sms.send", number .. " via cricli")
	out({ ok = true, message = "短信已提交发送" })
	return
end

if m == "sms_read" then
	local id = tostring(req_body.id or "")
	if id:match("^at%d+$") then out({ ok = true }) return end
	local nid = tonumber(id)
	if not nid then fail("id 无效", 400) return end
	sqlite("update sms set READ=1 where ID=" .. nid .. ";")
	out({ ok = true })
	return
end

if m == "sms_delete" then
	local id = tostring(req_body.id or "")
	local at_idx = id:match("^at(%d+)$")
	if at_idx then
		local res = cricli("del_sms " .. tonumber(at_idx))
		local err = tonumber(res:match("error:%s*(%d+)"))
		if err ~= 0 then fail("删除 SIM 短信失败", 500) return end
		out({ ok = true })
		return
	end
	local nid = tonumber(id)
	if not nid then fail("id 无效", 400) return end
	sqlite("delete from sms where ID=" .. nid .. ";")
	out({ ok = true })
	return
end

-- ---------------------------------------------------------------- SMSC / USSD

if m == "smsc" then
	if not at_lock(3000) then fail("AT 通道忙", 503) return end
	local s = at_open()
	if not s then at_unlock() fail("AT 通道不可用", 500) return end
	at_pump(s, 150)
	local r = at_cmd(s, "AT+CSCA?", 3000)
	s:close()
	at_unlock()
	local addr = r:match('CSCA:%s*"([^"]*)"')
	if not addr then fail("读取短信中心失败", 500) return end
	out({ ok = true, address = addr })
	return
end

if m == "smsc_set" then
	local b = req_body
	if b.confirm ~= true then fail("修改短信中心需要二次确认", 400) return end
	local addr = trim(tostring(b.address or ""))
	local digits = addr:sub(1, 1) == "+" and addr:sub(2) or addr
	if not digits:match("^%d+$") or #digits < 3 or #digits > 20 then
		fail("短信中心号码格式不正确", 400) return
	end
	if not at_lock(5000) then fail("AT 通道忙", 503) return end
	local s = at_open()
	if not s then at_unlock() fail("AT 通道不可用", 500) return end
	at_pump(s, 150)
	local before = at_cmd(s, "AT+CSCA?", 3000)
	local current = before:match('CSCA:%s*"([^"]*)"')
	if not current then
		s:close() at_unlock() fail("读取当前短信中心失败", 500) return
	end
	local expected = trim(tostring(b.expected or ""))
	if expected ~= "" and expected ~= current then
		s:close() at_unlock() fail("短信中心已被其他操作修改，请刷新后重试", 409) return
	end
	if current == addr then
		s:close() at_unlock() out({ ok = true, address = current }) return
	end
	local tosca = addr:sub(1, 1) == "+" and 145 or 129
	local resp = at_cmd(s, string.format('AT+CSCA="%s",%d', addr, tosca), 4000)
	local after = at_cmd(s, "AT+CSCA?", 3000)
	local got = after:match('CSCA:%s*"([^"]*)"')
	s:close()
	at_unlock()
	if resp:find("ERROR", 1, true) then fail("写入短信中心失败", 500) return end
	if got ~= addr then fail("短信中心写入后校验不一致", 500) return end
	audit("sms.smsc", current .. " -> " .. addr)
	out({ ok = true, address = got })
	return
end

local function gsm7_pack(text)
	local octets, acc, bits = {}, 0, 0
	for i = 1, #text do
		acc = acc + (text:byte(i) % 128) * 2 ^ bits
		bits = bits + 7
		if bits >= 8 then
			octets[#octets + 1] = string.format("%02X", acc % 256)
			acc = math.floor(acc / 256)
			bits = bits - 8
		end
	end
	if bits > 0 then octets[#octets + 1] = string.format("%02X", acc % 256) end
	return table.concat(octets)
end

local function gsm7_unpack(hex)
	if not hex:match("^[0-9A-Fa-f]+$") or #hex % 2 ~= 0 then return hex end
	local out, acc, bits = {}, 0, 0
	for i = 1, #hex, 2 do
		acc = acc + tonumber(hex:sub(i, i + 1), 16) * 2 ^ bits
		bits = bits + 8
		while bits >= 7 do
			out[#out + 1] = string.char(acc % 128)
			acc = math.floor(acc / 128)
			bits = bits - 7
		end
	end
	return table.concat(out)
end

if m == "ussd" then
	local b = req_body
	if b.confirm ~= true then fail("USSD 操作需要二次确认", 400) return end
	local code = tostring(b.code or "")
	if not code:match("^[%d%*#]+$") or #code > 32 then fail("USSD 代码格式不正确", 400) return end
	if not at_lock(8000) then fail("AT 通道忙", 503) return end
	local s = at_open()
	if not s then at_unlock() fail("AT 通道不可用", 500) return end
	at_pump(s, 150)
	at_cmd(s, 'AT+CSCS="GSM"', 1500)
	s:send(string.format('AT+CUSD=1,"%s",15\r', gsm7_pack(code)))
	local outbuf, start = "", at_now()
	while at_now() - start < 15 do
		local d = s:recv(8192)
		if d and #d > 0 then
			outbuf = outbuf .. d
			if outbuf:find("ERROR", 1, true) or outbuf:match("%+CUSD:[^\r\n]*\r\n") then break end
		else
			at_sleep(0.01)
		end
	end
	local status, text, dcs = outbuf:match('CUSD:%s*(%d+)%s*,%s*"([^"]*)"%s*,%s*(%d+)')
	if not status then status = outbuf:match("CUSD:%s*(%d+)") end
	if not status and not outbuf:find("ERROR", 1, true) then
		s:send("AT+CUSD=2\r")
		at_pump(s, 2500)
	end
	s:close()
	at_unlock()
	if not status then
		fail(outbuf:find("ERROR", 1, true) and "USSD 提交失败" or "USSD 无网络响应", 500)
		return
	end
	if text and tonumber(dcs) == 15 then
		text = gsm7_unpack(text)
	elseif text and text:match("^[0-9A-Fa-f]+$") and #text % 4 == 0 then
		text = ucs2_hex_utf8(text)
	end
	audit("sms.ussd", code .. " status=" .. tostring(status))
	out({ ok = true, status = tonumber(status), reply = text or "" })
	return
end

-- ---------------------------------------------------------------- QoS / PDP

if m == "qos" then
	local raw = sh("atcli " .. shq("AT+CGCONTRDP"))
	local sessions = {}
	for line in raw:gmatch("[^\r\n]+") do
		if line:find("+CGCONTRDP:", 1, true) then
			local fields = {}
			local payload = line:gsub("^%+CGCONTRDP:%s*", "") .. ","
			for v in payload:gmatch("(.-),") do
				fields[#fields + 1] = trim(v):gsub('^"', ""):gsub('"$', "")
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
	local praw = sh("atcli " .. shq("AT+CGDCONT?"))
	for line in praw:gmatch("[^\r\n]+") do
		local cid, ptype, apn = line:match('%+CGDCONT:%s*(%d+),"([^"]*)","([^"]*)"')
		if cid then
			profiles[#profiles + 1] = { cid = tonumber(cid), type = ptype, apn = apn }
		end
	end
	out({ ok = true, sessions = sessions, profiles = profiles, raw = (raw:sub(1, 2000)) })
	return
end

-- ---------------------------------------------------------------- 短信转发

local FWD_CFG = "/data/catq10/forward.json"
local FWD_STATE = "/data/catq10/forward_state.json"
local FWD_LOG = "/data/catq10/forward.log"

local FWD_TYPE_NAME = { dingtalk = "钉钉", feishu = "飞书", email = "邮件" }

-- 兼容旧版固定三渠道配置，统一转成 channels 列表
local function fwd_norm(cfg)
	if type(cfg) ~= "table" then return { enabled = false, channels = {} } end
	if type(cfg.channels) == "table" then return cfg end
	local list = {}
	for _, name in ipairs({ "dingtalk", "feishu", "email" }) do
		local ch = cfg[name]
		if type(ch) == "table" then
			ch.id = ch.id or ("legacy-" .. name)
			ch.type = name
			ch.name = ch.name or FWD_TYPE_NAME[name]
			list[#list + 1] = ch
		end
	end
	return { enabled = cfg.enabled and true or false, channels = list }
end

if m == "forward" then
	local cfg = fwd_norm(jsonc.parse(rf(FWD_CFG)))
	local st = jsonc.parse(rf(FWD_STATE))
	if type(st) ~= "table" then st = {} end
	local lines = {}
	for line in sh("tail -n 10 " .. FWD_LOG .. " 2>/dev/null"):gmatch("[^\r\n]+") do
		lines[#lines + 1] = line
	end
	out({ ok = true, config = cfg, state = st, log = lines })
	return
end

if m == "forward_set" then
	local cfg = req_body.config
	if type(cfg) ~= "table" or type(cfg.channels) ~= "table" then
		fail("配置格式错误", 400) return
	end
	if #cfg.channels > 20 then fail("最多支持 20 个转发渠道", 400) return end

	local function str(v, max)
		if type(v) ~= "string" then return "" end
		v = trim(v)
		if #v > (max or 500) then return nil end
		return v
	end
	local function is_url(v)
		return v ~= nil and v:match("^https?://%S+$") ~= nil
	end

	local clean = { enabled = cfg.enabled and true or false, channels = {} }
	for i, ch in ipairs(cfg.channels) do
		if type(ch) ~= "table" then fail("渠道格式错误", 400) return end
		local ctype = ch.type
		if ctype ~= "dingtalk" and ctype ~= "feishu" and ctype ~= "email" then
			fail("不支持的渠道类型", 400) return
		end
		local id = str(ch.id, 40) or ""
		if id == "" or not id:match("^[%w_%-]+$") then id = "ch" .. i end
		local name = str(ch.name, 60) or ""
		if name == "" then name = FWD_TYPE_NAME[ctype] .. " " .. i end
		local item = { id = id, type = ctype, name = name, enabled = ch.enabled and true or false }

		if ctype == "email" then
			local host = str(ch.host, 200)
			local from = str(ch.from, 200)
			local to = str(ch.to, 500)
			local user = str(ch.user, 200)
			local pass = str(ch.pass, 200)
			if not host or not from or not to or not user or not pass then
				fail("邮件配置过长", 400) return
			end
			local port = tonumber(ch.port) or 465
			if port < 1 or port > 65535 then fail("SMTP 端口无效", 400) return end
			local tls = ch.tls
			if tls ~= "ssl" and tls ~= "starttls" and tls ~= "none" then tls = "ssl" end
			item.host, item.port, item.tls = host, port, tls
			item.user, item.pass, item.from, item.to = user, pass, from, to
			if item.enabled and (host == "" or from == "" or to == "") then
				fail("「" .. name .. "」需要填写 SMTP 主机、发件人和收件人", 400) return
			end
		else
			local url = str(ch.url, 500)
			local secret = str(ch.secret, 200)
			if not url or not secret then fail("Webhook 或密钥过长", 400) return end
			item.url, item.secret = url, secret
			if item.enabled and not is_url(url) then
				fail("「" .. name .. "」需要填写 http(s) Webhook 地址", 400) return
			end
		end
		clean.channels[#clean.channels + 1] = item
	end

	local f = io.open(FWD_CFG, "w")
	if not f then fail("保存转发配置失败", 500) return end
	f:write(jsonc.stringify(clean))
	f:close()
	os.execute("chmod 600 " .. FWD_CFG)

	local names = {}
	for _, ch in ipairs(clean.channels) do
		if ch.enabled then names[#names + 1] = ch.name end
	end
	audit("forward.set", (clean.enabled and "on" or "off") ..
		" channels=" .. table.concat(names, ","))
	out({ ok = true, message = "转发配置已保存" })
	return
end

if m == "forward_test" then
	local raw = sh("lua /usr/lib/catq10/forward.lua --test")
	local res = jsonc.parse(raw)
	if type(res) ~= "table" then
		fail("测试失败：" .. raw:sub(1, 200), 500)
		return
	end
	audit("forward.test", res.ok and "ok" or (res.error or "failed"))
	out(res)
	return
end

-- ---------------------------------------------------------------- 系统信息

local function kv(s)
	local t = {}
	for k, v in (s or ""):gmatch("([%w_]+)%s*=%s*'([^']*)'") do t[k] = v end
	return t
end

local function netdev()
	local t = {}
	for line in rf("/proc/net/dev"):gmatch("[^\r\n]+") do
		local name, rb, rp, tb, tp = line:match("^%s*([%w_%-]+):%s*(%d+)%s+(%d+)%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+(%d+)%s+(%d+)")
		if name then
			t[name] = { rx_bytes = tonumber(rb), rx_packets = tonumber(rp),
				tx_bytes = tonumber(tb), tx_packets = tonumber(tp) }
		end
	end
	return t
end

local function df(path)
	local raw = sh("df -k " .. path .. " | tail -1")
	local total, used, avail = raw:match("^%S+%s+(%d+)%s+(%d+)%s+(%d+)")
	if not total then return nil end
	return { total = tonumber(total) * 1024, used = tonumber(used) * 1024,
		available = tonumber(avail) * 1024 }
end

if m == "system" then
	local rel = kv(rf("/etc/openwrt_release"))
	local mem = {}
	for line in rf("/proc/meminfo"):gmatch("[^\r\n]+") do
		local k, v = line:match("^(%w+):%s*(%d+)")
		if k then mem[k] = tonumber(v) * 1024 end
	end
	local up = tonumber(rf("/proc/uptime"):match("^([%d%.]+)")) or 0
	local la = rf("/proc/loadavg")
	local l1, l5, l15 = la:match("^(%S+)%s+(%S+)%s+(%S+)")
	local nd = netdev()
	local wconf = cricli("wwan_config")
	local wan_ip = wconf:match("IPV4 IP address:%s*([%d%.]+)")
	local wan_ipv6 = wconf:match("IPV6 IP address:%s*([%x:]+)")
	local dns = {}
	for ip in rf("/etc/resolv.conf"):gmatch("nameserver%s+([%d%.]+)") do dns[#dns + 1] = ip end

	out({
		ok = true,
		model = trim((rf("/proc/device-tree/model"):gsub("%z", ""))),
		release = rel.DISTRIB_RELEASE, revision = rel.DISTRIB_REVISION,
		arch = rel.DISTRIB_ARCH, kernel = trim(sh("uname -r")),
		uptime = math.floor(up), load = { tonumber(l1), tonumber(l5), tonumber(l15) },
		memory = { total = mem.MemTotal, available = mem.MemAvailable },
		storage = { data = df("/data"), tmp = df("/tmp") },
		wan = { ip = wan_ip, ipv6 = wan_ipv6, dns = dns,
			traffic = nd["ccmni2"], stats = trim(cricli("wwan_stats")) },
		wifi = { ["2g"] = nd["muap0"], ["5g"] = nd["uap0"] },
		imsi = trim(cricli("imsi"):match("IMSI:%s*(%d+)") or ""),
		iccid = trim(cricli("iccid"):match("ICCID:%s*(%w+)") or ""),
		imei = sh("atcli 'AT+CGSN' 2>/dev/null"):match("(%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d)") or ""
	})
	return
end

if m == "logs" then
	local raw = sh("logread -l 150")
	local lines = {}
	for line in raw:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
	out({ ok = true, lines = lines })
	return
end

if m == "imei_set" then
	local body = req_body
	local imei = tostring(body.imei or ""):gsub("%s", "")
	if not imei:match("^%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d$") then
		fail("IMEI 必须是 15 位数字", 400) return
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
	if sum % 10 ~= 0 then fail("IMEI 校验位不正确，请检查后重试", 400) return end
	local res = sh("atcli 'AT+EGMR=1,7,\"" .. imei .. "\"' 2>&1")
	if not res:match("OK") or res:match("ERROR") then
		local msg = res:match("(%+CME ERROR[^\r\n]*)") or res:match("(ERROR[^\r\n]*)") or "modem 无响应"
		audit("imei.set_fail", imei .. " " .. msg)
		fail("IMEI 写入失败：" .. msg .. "（需 modem IMEI 写补丁）", 500)
		return
	end
	audit("imei.set", imei)
	out({ ok = true, imei = imei, message = "IMEI 已写入，重启设备后生效" })
	return
end

if m == "reboot" then
	audit("system.reboot", "")
	os.execute("( sleep 1; reboot ) >/dev/null 2>&1 &")
	out({ ok = true, message = "设备正在重启" })
	return
end

-- ---------------------------------------------------------------- 流量统计

local ok_traffic, traffic = pcall(require, "catq10.traffic")

if m == "traffic" then
	if not ok_traffic then fail("流量模块不可用", 500) return end
	local cfg = traffic.config()
	local st
	if traffic.lock(3000) then
		st = traffic.load_state()
		traffic.sample(cfg, st)
		traffic.evaluate(cfg, st)
		traffic.save_state(st)
		traffic.unlock()
	else
		st = traffic.load_state()
	end
	out(traffic.usage(cfg, st))
	return
end

if m == "traffic_set" then
	if not ok_traffic then fail("流量模块不可用", 500) return end
	local b = req_body
	local cfg = traffic.config()
	cfg.enabled = b.enabled and true or false
	if b.quota_mb ~= nil then
		local q = tonumber(b.quota_mb)
		if not q or q < 0 or q > 1048576 then fail("套餐额度无效", 400) return end
		cfg.quota_mb = math.floor(q)
	end
	if b.billing_day ~= nil then
		local d = tonumber(b.billing_day)
		if not d or d < 1 or d > 28 then fail("账单日需为 1-28", 400) return end
		cfg.billing_day = math.floor(d)
	end
	if b.sample ~= nil then
		local s = tonumber(b.sample)
		if not s or s < 10 or s > 600 then fail("采样间隔需为 10-600 秒", 400) return end
		cfg.sample = math.floor(s)
	end
	cfg.cutoff = b.cutoff and true or false
	if cfg.enabled and cfg.cutoff and cfg.quota_mb > 0 and b.confirm ~= true then
		fail("启用超限断网需要二次确认", 400)
		return
	end
	traffic.save_config(cfg)
	audit("traffic.set", string.format("enabled=%s quota=%dMB billing=%d cutoff=%s",
		tostring(cfg.enabled), cfg.quota_mb, cfg.billing_day, tostring(cfg.cutoff)))
	out({ ok = true, config = cfg })
	return
end

if m == "traffic_reset" then
	if not ok_traffic then fail("流量模块不可用", 500) return end
	if req_body.confirm ~= true then fail("重置流量统计需要二次确认", 400) return end
	local st = traffic.reset()
	audit("traffic.reset", "reset counters")
	out({ ok = true, state = st })
	return
end

-- ---------------------------------------------------------------- 测速

local SPEED_JSON = "/tmp/cq10_speed.json"
local SPEED_DONE = "/tmp/cq10_speed.done"
local SPEED_META = "/tmp/cq10_speed.meta"

local SPEED_NODES = {
	tuna = { name = "清华镜像", host = "mirrors.tuna.tsinghua.edu.cn",
		url = "https://mirrors.tuna.tsinghua.edu.cn/ubuntu/ls-lR.gz" },
	ustc = { name = "中科大镜像", host = "mirrors.ustc.edu.cn",
		url = "https://mirrors.ustc.edu.cn/ubuntu/ls-lR.gz" },
	aliyun = { name = "阿里云镜像", host = "mirrors.aliyun.com",
		url = "https://mirrors.aliyun.com/ubuntu/ls-lR.gz" },
	huawei = { name = "华为云镜像", host = "mirrors.huaweicloud.com",
		url = "https://mirrors.huaweicloud.com/ubuntu/ls-lR.gz" }
}

local function speed_running()
	local a = io.open(SPEED_META, "r")
	local d = io.open(SPEED_DONE, "r")
	local running = (a ~= nil and d == nil)
	if a then a:close() end
	if d then d:close() end
	return running
end

if m == "speed_start" then
	if speed_running() then fail("已有测速任务在运行", 409) return end
	local body = req_body
	local mode = (body.mode == "iperf") and "iperf" or "http"
	local host = tostring(body.host or "")
	local port = tonumber(body.port) or 5201
	local dur = tonumber(body.duration) or 5
	local dir = (body.direction == "up") and "up" or "down"
	local node = tostring(body.node or "tuna")
	local node_info = SPEED_NODES[node] or SPEED_NODES.tuna
	node = SPEED_NODES[node] and node or "tuna"

	if dur < 3 or dur > 15 then fail("时长不合法", 400) return end
	local streams = tonumber(body.streams) or 4
	if streams < 1 then streams = 1 elseif streams > 4 then streams = 4 end
	if mode == "iperf" then
		if not host:match("^[%w%.%-:]+$") or #host > 100 then
			fail("测速服务器地址不合法", 400)
			return
		end
		if port < 1 or port > 65535 then fail("端口不合法", 400) return end
	else
		host = (dir == "up") and "speed.cloudflare.com" or node_info.host
		port = 0
	end

	os.remove(SPEED_JSON)
	os.remove(SPEED_DONE)
	local f = io.open(SPEED_META, "w")
	if f then
		f:write(host .. "\t" .. port .. "\t" .. dir .. "\t" .. dur .. "\t" .. os.time() .. "\t" .. mode .. "\t" .. node .. "\t" .. streams)
		f:close()
	end

	local script
	if mode == "http" then
		-- 多流并发：下行跨镜像、上行多连接，尽量打满带宽；单流受单服务器限速影响大
		local urls = { node_info.url }
		for _, k in ipairs({ "tuna", "ustc", "aliyun", "huawei" }) do
			if k ~= node and #urls < streams then
				table.insert(urls, SPEED_NODES[k].url)
			end
		end
		while #urls < streams do table.insert(urls, node_info.url) end

		local jobs = {}
		if dir == "up" then
			script = "dd if=/dev/zero of=/tmp/cq10_speed.up bs=1024 count=8192 2>/dev/null; "
			for i = 1, streams do
				jobs[#jobs + 1] = "curl -s -o /dev/null -w '%{size_upload} %{time_total}\\n' " ..
					"--max-time " .. (dur + 5) .. " -X POST --data-binary @/tmp/cq10_speed.up " ..
					"'https://speed.cloudflare.com/__up' >/tmp/cq10_spd_" .. i .. " 2>&1 &"
			end
		else
			script = ""
			for i = 1, streams do
				jobs[#jobs + 1] = "curl -s -o /dev/null -w '%{size_download} %{time_total}\\n' " ..
					"--max-time " .. (dur + 5) .. " " .. shq(urls[i]) ..
					" >/tmp/cq10_spd_" .. i .. " 2>&1 &"
			end
		end
		script = "rm -f /tmp/cq10_spd_*; " .. script .. table.concat(jobs, " ") .. " wait; " ..
			"awk '{b+=$1; if($2>t)t=$2} END {print b, t}' /tmp/cq10_spd_* >" .. SPEED_JSON .. " 2>&1; " ..
			"rm -f /tmp/cq10_spd_* /tmp/cq10_speed.up"
		script = script .. "; touch " .. SPEED_DONE
		os.execute("( " .. script .. " ) >/dev/null 2>&1 &")
	else
		local rev = (dir == "down") and " -R" or ""
		script = "rm -f " .. SPEED_DONE .. "; " ..
			"iperf3 -c " .. shq(host) .. " -p " .. port .. " -t " .. dur .. rev ..
			" -J >" .. SPEED_JSON .. " 2>&1 & P=$!; i=0; " ..
			"while kill -0 $P 2>/dev/null && [ $i -lt " .. (dur + 12) .. " ]; do sleep 1; i=$((i+1)); done; " ..
			"kill -9 $P 2>/dev/null; touch " .. SPEED_DONE
		os.execute("( " .. script .. " ) >/dev/null 2>&1 &")
	end

	out({ ok = true, running = true, mode = mode, host = host, port = port, direction = dir, node = node, streams = streams })
	return
end

if m == "speed_latency" then
	local node = tostring(req_body.node or "tuna")
	local info = SPEED_NODES[node]
	if not info then fail("测速节点不存在", 400) return end
	local raw = sh("ping -c 8 -W 1 " .. shq(info.host))
	local times, lost = {}, nil
	for t in raw:gmatch("time=([%d%.]+)%s*ms") do times[#times + 1] = tonumber(t) end
	lost = tonumber(raw:match("(%d+)%% packet loss"))
	if #times == 0 then
		out({ ok = false, host = info.host, name = info.name, error = "Ping 无响应", loss = lost or 100 })
		return
	end
	local sum, mn, mx = 0, times[1], times[1]
	local jitter, prev = 0, nil
	for _, t in ipairs(times) do
		sum = sum + t
		if t < mn then mn = t end
		if t > mx then mx = t end
		if prev then jitter = jitter + math.abs(t - prev) end
		prev = t
	end
	out({
		ok = true, host = info.host, name = info.name,
		avg = sum / #times, min = mn, max = mx,
		jitter = jitter / math.max(1, #times - 1),
		loss = lost or 0, samples = #times
	})
	return
end

if m == "speed_status" then
	local running = speed_running()
	local meta = rf(SPEED_META)
	local host, port, dir, dur, started, mode, node, streams =
		meta:match("([^\t]*)\t(%d+)\t(%w+)\t(%d+)\t(%d+)\t(%w*)\t([%w]*)\t?(%d*)")
	mode = mode or "iperf"
	local result = {
		ok = true, running = running, mode = mode,
		host = host,
		port = tonumber(port), direction = dir,
		duration = tonumber(dur), started = tonumber(started),
		node = (node ~= "" and node) or "tuna",
		streams = tonumber(streams) or 1
	}

	if not running and rf(SPEED_JSON) ~= "" then
		if mode == "http" then
			-- 多流结果：总字节数 + 最长耗时
			local bytes, secs = rf(SPEED_JSON):match("^(%d+)%s+([%d%.]+)")
			if bytes and tonumber(bytes) > 0 and (tonumber(secs) or 0) > 0 then
				result[dir == "up" and "upload" or "download"] = tonumber(bytes) * 8 / tonumber(secs)
				result.bytes = tonumber(bytes)
			else
				local speed, size = rf(SPEED_JSON):match("^(%d+%.?%d*)%s+(%d+)")
				if speed and tonumber(speed) > 0 then
					result[dir == "up" and "upload" or "download"] = tonumber(speed) * 8
					result.bytes = tonumber(size)
				else
					result.error = "测速失败（网络不可达或被中断）"
				end
			end
		else
			local ok, j = pcall(jsonc.parse, rf(SPEED_JSON))
			if ok and type(j) == "table" then
				local e = j["end"] or {}
				local sr = e.sum_received or {}
				local ss = e.sum_sent or {}
				result.download = sr.bits_per_second
				result.upload = ss.bits_per_second
				result.bytes = sr.bytes or ss.bytes
				result.error = j.error or e.error
			else
				result.error = "测速结果解析失败（可能超时被中断）"
			end
		end
	end
	out(result)
	return
end

if m == "band_lock" then
	local body = req_body
	local cap_lte, cap_nr = supported_bands()
	local allowed_lte, allowed_nr = {}, {}
	for _, v in ipairs(cap_lte) do allowed_lte[v] = true end
	for _, v in ipairs(cap_nr) do allowed_nr[v] = true end

	local lte = sanitize_bands(body.lte or {}, allowed_lte)
	local nr = sanitize_bands(body.nr or {}, allowed_nr)
	if not lte or not nr then fail("包含设备不支持的频段", 400) return end
	if #lte == 0 and #nr == 0 then fail("请至少选择一个频段", 400) return end

	local prev_lte, prev_nr = enabled_bands()
	if #prev_lte == 0 then prev_lte = cap_lte end
	if #prev_nr == 0 then prev_nr = cap_nr end

	local res = cricli("set_band_mode '' " .. quote_bands(lte) .. " " .. quote_bands(nr))
	if not res:match("rc:%s*0") then
		fail("频段锁定失败: " .. trim(res), 500)
		return
	end

	local state = load_state()
	state.band = { lte = lte, nr = nr, ts = os.time() }
	save_state(state)
	audit("band.lock", "LTE=" .. table.concat(lte, ",") .. " NR=" .. table.concat(nr, ","))

	local id, expiry = begin_pending(
		"/usr/bin/cricli set_band_mode '' " .. quote_bands(prev_lte) .. " " .. quote_bands(prev_nr))
	out({
		ok = true, lte = lte, nr = nr, pending_id = id,
		revert_in = 90, expiry = expiry
	})
	return
end

if m == "band_unlock" then
	local cap_lte, cap_nr = supported_bands()
	local res = cricli("set_band_mode '' " .. quote_bands(cap_lte) .. " " .. quote_bands(cap_nr))
	if not res:match("rc:%s*0") then
		fail("恢复失败: " .. trim(res), 500)
		return
	end
	clear_pending()
	local state = load_state()
	state.band = nil
	save_state(state)
	audit("band.unlock", "restore all bands")
	out({ ok = true, message = "已恢复全部频段", lte = cap_lte, nr = cap_nr })
	return
end

if m == "cell_lock" then
	local body = req_body
	local pci = tonumber(body.pci)
	local arfcn = tonumber(body.arfcn)
	local band = tonumber(body.band)
	local rat = tostring(body.rat or "NR5G")

	if not pci or not arfcn then fail("pci / arfcn 无效", 400) return end

	local args
	if rat == "LTE" then
		args = "'1," .. pci .. "," .. arfcn .. "' '0'"
	else
		if not band then fail("NR 小区需要 band", 400) return end
		args = "'0' '1," .. pci .. "," .. arfcn .. "," .. band .. "'"
	end

	local res = cricli("cell_band_whitelist " .. args)
	if not res:match("rc:%s*0") then
		fail("小区锁定失败: " .. trim(res), 500)
		return
	end

	local state = load_state()
	state.cell = { pci = pci, arfcn = arfcn, band = band, rat = rat, ts = os.time() }
	save_state(state)
	audit("cell.lock", rat .. " pci=" .. pci .. " arfcn=" .. arfcn .. (band and (" band=" .. band) or ""))

	local id, expiry = begin_pending("/usr/bin/cricli cell_band_whitelist '0' '0'")
	out({
		ok = true, pci = pci, arfcn = arfcn, band = band,
		pending_id = id, revert_in = 90, expiry = expiry
	})
	return
end

if m == "lock_confirm" then
	local body = req_body
	local id = tostring(body.id or "")
	local p = pending_read()
	if not p then fail("没有待确认的变更", 410) return end
	if p.id ~= id then fail("任务已过期或已被还原", 410) return end
	clear_pending()
	audit("lock.confirm", "id=" .. id)
	out({ ok = true, message = "已保持当前配置" })
	return
end

if m == "lock_cancel" then
	local p = pending_read()
	if not p then out({ ok = true, message = "没有待还原任务" }) return end
	clear_pending()
	sh(p.cmd)
	audit("lock.cancel", p.cmd)
	out({ ok = true, message = "已还原到变更前配置" })
	return
end

if m == "cell_unlock" then
	local res = cricli("cell_band_whitelist '0' '0'")
	if not res:match("rc:%s*0") then
		fail("解除失败: " .. trim(res), 500)
		return
	end
	clear_pending()
	local state = load_state()
	state.cell = nil
	save_state(state)
	audit("cell.unlock", "")
	out({ ok = true, message = "已解除小区/频点锁定" })
	return
end

if m == "at" then
	local body = req_body
	local cmd = body.cmd
	if type(cmd) ~= "string" or #cmd > 200 or not cmd:match('^AT[%w%s%+%,%=%?%.%-%_%:%"%@%/]*$') then
		fail("只允许 AT 指令，且不能包含 ; | & $ ` ' ( ) < > 等字符", 400)
		return
	end
	local res = sh(ATCLI .. " '" .. cmd .. "'")
	out({ ok = true, cmd = cmd, output = res })
	return
end

if m == "audit" then
	local entries = {}
	for line in rf(AUDIT_FILE):gmatch("[^\r\n]+") do
		local ok, e = pcall(jsonc.parse, line)
		if ok and type(e) == "table" then table.insert(entries, 1, e) end
	end
	while #entries > AUDIT_MAX do table.remove(entries) end
	out({ ok = true, entries = entries })
	return
end

if m == "audit_csv" then
	local function c(v)
		v = tostring(v or ""):gsub('"', '""'):gsub("[\r\n]+", " ")
		return '"' .. v .. '"'
	end
	local rows = { "时间,用户,动作,详情,IP" }
	for line in rf(AUDIT_FILE):gmatch("[^\r\n]+") do
		local ok, e = pcall(jsonc.parse, line)
		if ok and type(e) == "table" then
			rows[#rows + 1] = table.concat({
				c(os.date("%Y-%m-%d %H:%M:%S", tonumber(e.ts) or os.time())),
				c(e.user), c(e.action), c(e.detail), c(e.ip)
			}, ",")
		end
	end
	io.write("Content-Type: text/csv; charset=utf-8\r\n")
	io.write('Content-Disposition: attachment; filename="catq10-audit.csv"\r\n')
	io.write("Cache-Control: no-store\r\n\r\n")
	io.write(table.concat(rows, "\n") .. "\n")
	return
end

if m == "whoami" then
	out({ ok = true, user = user, token = csrf })
	return
end

if m == "status" then
	local ts, body = cache_read("status")
	if ts and os.time() - ts < 2 then
		out_raw(body)
		return
	end

	-- 单飞：同一时刻只放一个请求去读 modem，其余请求直接复用旧缓存，
	-- 避免多标签页 / 多客户端同时轮询把 AT、CRI 通道打满
	local LOCK = "/tmp/cq10_status.lock"
	local got = false
	for i = 1, 40 do
		local r = os.execute("mkdir " .. LOCK .. " 2>/dev/null")
		if r == 0 or r == true then
			got = true
			break
		end
		if body then
			out_raw(body)
			return
		end
		-- 清理异常退出残留的锁（超过 30 秒）
		if i % 20 == 0 then
			local p = io.popen("stat -c %Y " .. LOCK .. " 2>/dev/null")
			local mt = p and tonumber(p:read("*l") or "") or nil
			if p then p:close() end
			if mt and os.time() - mt > 30 then
				os.execute("rmdir " .. LOCK .. " 2>/dev/null")
			end
		end
		os.execute("sleep 0.05")
	end
	if got then
		local ok, res = pcall(build_status)
		os.execute("rmdir " .. LOCK .. " 2>/dev/null")
		if ok and type(res) == "table" then
			local js = jsonc.stringify(res)
			cache_write("status", js)
			out_raw(js)
			return
		end
		local _, last = cache_read("status")
		if last then
			out_raw(last)
			return
		end
		fail("读取设备状态失败: " .. tostring(res), 500)
		return
	end
	-- 完全没有缓存且迟迟抢不到锁：退化为直接构建，避免页面空白
	local ok, res = pcall(build_status)
	if ok and type(res) == "table" then
		local js = jsonc.stringify(res)
		cache_write("status", js)
		out_raw(js)
		return
	end
	fail("读取设备状态失败: " .. tostring(res), 500)
	return
end

fail("未知接口: " .. m, 404)
