-- Cat Q10 控制台：设备状态聚合（build_status）与单飞缓存
local util = require "catq10.util"
local at = require "catq10.at"
local http = require "catq10.http"
local jsonc = require "luci.jsonc"

local M = {}

-- 两次 /proc/stat 采样求 CPU 使用率（首次调用返回 nil）
local function cpu_usage()
	local cpu = util.rf("/proc/stat"):match("^cpu%s+([^\r\n]+)")
	if not cpu then return nil end
	local vals = {}
	for v in cpu:gmatch("%d+") do vals[#vals + 1] = tonumber(v) end
	local idle = (vals[4] or 0) + (vals[5] or 0)
	local total = 0
	for i = 1, math.min(8, #vals) do total = total + vals[i] end

	local _, prev = util.cache_read("cpu")
	util.cache_write("cpu", idle .. " " .. total)

	if not prev then return nil end
	local pidle, ptotal = prev:match("^(%d+)%s+(%d+)")
	pidle, ptotal = tonumber(pidle), tonumber(ptotal)
	if not ptotal or total <= ptotal then return nil end
	local usage = (1 - (idle - pidle) / (total - ptotal)) * 100
	if usage < 0 then usage = 0 elseif usage > 100 then usage = 100 end
	return math.floor(usage + 0.5)
end

local function read_temp(raw)
	raw = raw or util.sh('for z in /sys/class/thermal/thermal_zone*; do echo "$(cat $z/type 2>/dev/null)=$(cat $z/temp 2>/dev/null)"; done')
	local t = {}
	for name, val in raw:gmatch("([^=\r\n]+)=([^\r\n]*)") do
		local n = tonumber(val)
		if n then t[util.trim(name)] = string.format("%.1f", n / 1000) end
	end
	return t
end

local function sections(raw)
	local sec, cur = {}, nil
	for line in raw:gmatch("[^\r\n]+") do
		local k = line:match("^@@([%u_]+)@@$")
		if k then
			cur = k
			sec[k] = {}
		elseif cur then
			table.insert(sec[cur], line)
		end
	end
	return function(k)
		return table.concat(sec[k] or {}, "\n")
	end
end

function M.build()
	-- 慢变数据（运营商、频段、小区信息、CA 测量、附着状态、IP/DNS）20 秒采集一次；
	-- cricli wwan_config / wwan_stats 单次约 0.3 秒，是耗时大头
	local SLOW_TTL = 20
	local slow
	local slow_ts, slow_body = util.cache_read("status_slow")
	if slow_ts and os.time() - slow_ts < SLOW_TTL then
		local okp, parsed = pcall(jsonc.parse, slow_body)
		if okp and type(parsed) == "table" then slow = parsed end
	end
	if not slow then
		local sraw = util.sh("(\n" .. table.concat({
			"echo @@OP@@; " .. at.CRICLI .. " operator",
			"echo @@BAND@@; " .. at.CRICLI .. " band",
			"echo @@CI@@; " .. at.CRICLI .. " get_cell_info",
			"echo @@CM@@; " .. at.CRICLI .. " get_ca_meas",
			"echo @@ATT@@; " .. at.CRICLI .. " attach_state",
			"echo @@WC@@; " .. at.CRICLI .. " wwan_config"
		}, "\n") .. "\n)", 20)
		local sp = sections(sraw)
		slow = {
			op = sp("OP"), band = sp("BAND"), ci = sp("CI"),
			cm = sp("CM"), att = sp("ATT"), wc = sp("WC")
		}
		util.cache_write("status_slow", jsonc.stringify(slow))
	end

	-- 签约速率只在 PDP 重建时才变，单独缓存 60 秒，避免每次轮询都占一次 AT 事务
	local QOS_TTL = 60
	local QOS_FAIL_TTL = 120
	local qos_ts, qos_body = util.cache_read("qos")
	local qos_fresh = qos_ts and (os.time() - qos_ts < QOS_TTL)
	-- 切制式/锁频后 AT 层会丢失 cid 1 的 QoS 登记，查询持续报错；
	-- 失败状态缓存 2 分钟，避免每次轮询都空耗一次 AT 事务
	local qos_fail_ts = util.cache_read("qos_fail")
	local qos_skip = (not qos_fresh) and qos_fail_ts
		and (os.time() - qos_fail_ts < QOS_FAIL_TTL)

	-- modem 汇总计数更新不频繁，单独缓存 10 秒；实时转发速率仍靠 rndis0 计数
	local WS_TTL = 10
	local ws_ts, ws_body = util.cache_read("status_ws")
	local ws_cached
	if ws_ts and os.time() - ws_ts < WS_TTL then
		local okw, parsed = pcall(jsonc.parse, ws_body)
		if okw and type(parsed) == "string" then ws_cached = parsed end
	end

	local batch = util.sh("(\n" .. table.concat({
		"echo @@EC@@; " .. at.ATCLI .. " 'AT+ECELL'",
		"echo @@RAT@@; " .. at.CRICLI .. " rat",
		ws_cached and "echo @@WS@@; true"
			or ("echo @@WS@@; " .. at.CRICLI .. " wwan_stats"),
		(qos_fresh or qos_skip) and "echo @@QOS@@; true"
			or ("echo @@QOS@@; " .. at.ATCLI .. " 'AT+C5GQOSRDP=1'"),
		"echo @@TEMP@@; for z in /sys/class/thermal/thermal_zone*; do " ..
			"echo \"$(cat $z/type 2>/dev/null)=$(cat $z/temp 2>/dev/null)\"; done",
		"echo @@UNAME@@; uname -r"
	}, "\n") .. "\n)", 25)

	local part = sections(batch)

	local cell = at.parse_ecell(part("EC"))
	local pci = cell and cell.pci or nil
	local arfcn = cell and cell.arfcn or nil
	local tac_hex = ((cell and cell.tac_hex) or ""):gsub("[^%x]", "")
	local tac = tac_hex ~= "" and ("0x" .. tac_hex) or nil

	local op_raw = slow.op or ""
	local op_name, op_mcc = op_raw:match("([^\r\n]-)%s*%((%d+)%)")
	local rat = util.trim(part("RAT"):match("RAT:%s*(%w+)") or "")
	local band_raw = slow.band or ""
	local band = util.tonum(band_raw:match("NR5G%s+Band%s+(%d+)"))
		or util.tonum(band_raw:match("LTE%s+E-?UTRAN Band%s+(%d+)"))
	local bw = band_raw:match("NR5G%s+(%d+%s*MHz)") or band_raw:match("LTE%s+([%d%.]+%s*MHz)")
	bw = bw and util.trim(bw) or nil

	-- get_ca_meas 只给 RSRP/rank；get_cell_info 给 band/PCI/ARFCN/带宽，按载波序号合并
	local meas = at.parse_ca_meas(slow.cm)
	local ci = at.parse_cell_info(slow.ci)
	local ca_list = {}
	local pcc = {
		role = "PCELL",
		rat = rat ~= "" and rat or nil,
		band = ci.pcc.band or band,
		pci = ci.pcc.pci or pci,
		arfcn = ci.pcc.arfcn or arfcn,
		bw = bw and util.tonum(bw:match("([%d%.]+)"))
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
		local mm = meas[i + 1]
		if mm then
			c.rsrp = mm.rsrp
			c.rank = mm.rank
			c.path_loss = mm.path_loss
		end
		ca_list[#ca_list + 1] = c
	end
	-- get_cell_info 不可用时退回测量表（只有 RSRP）
	if #ci.sccs == 0 and #meas > 1 then
		for i = 2, #meas do ca_list[#ca_list + 1] = meas[i] end
	end

	local att = slow.att or ""
	local cs = util.trim(att:match("CS State:%s*([^\r\n]+)") or "")
	local ps = util.trim(att:match("PS State:%s*([^\r\n]+)") or "")

	local wstats = ws_cached or part("WS")
	if not ws_cached and wstats ~= "" then
		util.cache_write("status_ws", jsonc.stringify(wstats))
	end
	local tx, rx = wstats:match("bytes:%s*%(%s*(%d+)%s*/%s*(%d+)%s*%)")

	-- LAN 侧实时计数：下行 = 各 LAN 口 tx 之和（设备发给客户端），
	-- 上行 = rx 之和；USB(rndis0)、WiFi(muap0/uap0)、有线(eth0) 一并计入
	local LAN_IFS = { "eth0", "rndis0", "muap0", "uap0" }
	local lan_down, lan_up = 0, 0
	for _, ifn in ipairs(LAN_IFS) do
		lan_down = lan_down + (util.tonum(util.rf("/sys/class/net/" .. ifn .. "/statistics/tx_bytes")) or 0)
		lan_up = lan_up + (util.tonum(util.rf("/sys/class/net/" .. ifn .. "/statistics/rx_bytes")) or 0)
	end
	local net_ts = math.floor((tonumber(util.rf("/proc/uptime"):match("^(%S+)")) or 0) * 1000)

	local wconf = slow.wc or ""
	local ipv4 = wconf:match("IPV4 IP address:%s*([%d%.]+)")
	local ipv6 = wconf:match("IPV6 IP address:%s*([%x:]+)")
	local dns1 = wconf:match("IPV4 Primary DNS:%s*([%d%.]+)")
	local dns2 = wconf:match("IPV4 Secondary DNS:%s*([%d%.]+)")

	local up = tonumber((util.rf("/proc/uptime"):match("^(%d+)") or "0"))
	local load = util.trim(util.rf("/proc/loadavg"):match("^(%S+ %S+ %S+)") or "")
	local meminfo = util.rf("/proc/meminfo")
	local mem_total = tonumber(meminfo:match("MemTotal:%s*(%d+)") or "")
	local mem_avail = tonumber(meminfo:match("MemAvailable:%s*(%d+)") or "")

	local temps = read_temp(part("TEMP"))
	local battery_cap = tonumber(util.rf("/sys/class/power_supply/rt9467-charger/capacity"))
	local battery_status = util.rf("/sys/class/power_supply/rt9467-charger/status")

	local release = util.rf("/etc/openwrt_release")

	local qos
	if qos_fresh then
		local ok, parsed = pcall(jsonc.parse, qos_body)
		if ok and type(parsed) == "table" then qos = parsed end
	elseif not qos_skip then
		qos = at.parse_qos(part("QOS"))
		if qos then
			local body = jsonc.stringify(qos)
			util.cache_write("qos", body)
			util.cache_write("qos_last", body)
			util.cache_del("qos_fail")
		else
			util.cache_write("qos_fail", "1")
		end
	end

	-- 当前网络查不到时退回最后一次成功值，标记 stale，前端据此提示
	if not qos then
		local _, last_body = util.cache_read("qos_last")
		local ok, parsed = pcall(jsonc.parse, last_body or "")
		if ok and type(parsed) == "table" then
			parsed.stale = true
			qos = parsed
		end
	end

	return {
		ok = true,
		device = {
			model = util.rf("/proc/sys/kernel/hostname"),
			project = util.rf("/proc/cei_project_id"),
			sw = util.rf("/proc/cei_sw_version"),
			kernel = util.trim(part("UNAME")),
			openwrt = release:match("DISTRIB_RELEASE='([^']+)'") or "-"
		},
		sim = {
			operator = op_name and util.trim(op_name) or nil,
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
			tx = util.tonum(tx),
			rx = util.tonum(rx),
			lan_down = lan_down,
			lan_up = lan_up,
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
			local s = util.rf("/tmp/cq10_pending")
			local id, _, exp = s:match("^(%S+)\t(.-)\t(%d+)")
			if not id then return nil end
			return { id = id, remain = math.max(0, (tonumber(exp) or 0) - os.time()) }
		end)(),
		lock = (function()
			local ok, parsed = pcall(jsonc.parse, util.rf("/data/catq10/radio_state.json"))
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
		stale = (wstats == "" or (slow.ci or "") == "")
	}
end

function M.handle()
	-- 前端 5 秒轮询，整包缓存 3 秒：多客户端同时轮询时直接命中
	-- fresh=1 用于首屏第二次采样：跳过缓存，让速率尽快有差值可算
	local fresh = util.env("QUERY_STRING"):find("fresh=1", 1, true) ~= nil
	local ts, body = util.cache_read("status")
	if not fresh and ts and os.time() - ts < 3 then
		http.raw(body)
		return
	end

	-- 单飞：同一时刻只放一个请求去读 modem，其余请求直接复用旧缓存，
	-- 避免多标签页 / 多客户端同时轮询把 AT、CRI 通道打满
	local LOCK = "/tmp/cq10_status.lock"

	-- 锁的创建时间写在 LOCK/ts 里：busybox 的 stat 不支持 %Y，不能靠 mtime 判断
	local function lock_stale()
		local f = io.open(LOCK .. "/ts", "r")
		if not f then return true end
		local t = tonumber(f:read("*l") or "")
		f:close()
		return not t or os.time() - t > 20
	end
	-- 进循环前先清掉陈旧锁：否则有缓存时会在下面直接返回旧数据，
	-- 页面就会一直停在最后一次成功采集上
	if lock_stale() then
		os.execute("rm -rf " .. LOCK .. " 2>/dev/null")
	end

	local got = false
	for i = 1, 40 do
		local r = os.execute("mkdir " .. LOCK .. " 2>/dev/null")
		if r == 0 or r == true then
			got = true
			local f = io.open(LOCK .. "/ts", "w")
			if f then f:write(tostring(os.time())) f:close() end
			break
		end
		-- 只有缓存还比较新才直接返回；超过 30 秒的旧数据宁可等重建
		if body and ts and os.time() - ts < 30 then
			http.raw(body)
			return
		end
		-- 清理异常退出残留的锁（超过 20 秒）
		if i % 20 == 0 and lock_stale() then
			os.execute("rm -rf " .. LOCK .. " 2>/dev/null")
		end
		os.execute("sleep 0.05")
	end
	if got then
		local ok, res = pcall(M.build)
		os.execute("rm -rf " .. LOCK .. " 2>/dev/null")
		if ok and type(res) == "table" then
			local js = jsonc.stringify(res)
			util.cache_write("status", js)
			http.raw(js)
			return
		end
		local _, last = util.cache_read("status")
		if last then
			http.raw(last)
			return
		end
		http.fail("读取设备状态失败: " .. tostring(res), 500)
		return
	end
	-- 完全没有缓存且迟迟抢不到锁：退化为直接构建，避免页面空白
	local ok, res = pcall(M.build)
	if ok and type(res) == "table" then
		local js = jsonc.stringify(res)
		util.cache_write("status", js)
		http.raw(js)
		return
	end
	http.fail("读取设备状态失败: " .. tostring(res), 500)
end

-- 路由按 method 名取函数
M.status = M.handle

return M
