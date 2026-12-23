-- Cat Q10 流量统计与月度限额公共库（从 T750 插件移植）
-- 状态持久化到 /data/catq10，重启不丢失。

local jsonc = require "luci.jsonc"
local M = {}

local CONFIG = "/data/catq10/traffic.json"
local STATE = "/data/catq10/traffic_state.json"
-- 断电可能导致主状态文件丢失/损坏，保留一份备份；加载时取有效且较新的那份
local STATE_BAK = STATE .. ".bak"
local LOCKDIR = "/var/lock/catq10-traffic.lua"
local CHAIN = "CQ10_QUOTA"
local CHAIN6 = "CQ10_QUOTA6"
local MB = 1024 * 1024

local function sh(cmd)
	local p = io.popen(cmd .. " 2>/dev/null")
	if not p then return "" end
	local o = p:read("*a") or ""
	p:close()
	return o
end

local function ok(cmd)
	local r = os.execute(cmd .. " >/dev/null 2>&1")
	return r == 0 or r == true
end

local function trim(s)
	return ((s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function readfile(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local c = f:read("*a")
	f:close()
	return c
end

local function writefile(path, data)
	local f = io.open(path, "w")
	if not f then return false end
	f:write(data)
	f:close()
	return true
end

local function tonum(v, default)
	local n = tonumber(v)
	if n == nil then return default end
	return n
end

-- ---------------------------------------------------------------- locking

local function sleep_s(seconds)
	local ok_io, nixio = pcall(require, "nixio")
	if ok_io and nixio and nixio.nanosleep then
		local s = math.floor(seconds)
		local ns = math.floor((seconds - s) * 1000000000)
		nixio.nanosleep(s, ns)
	else
		os.execute("sleep " .. tostring(seconds))
	end
end

function M.lock(timeout_ms)
	local deadline = os.time() + math.max(1, math.floor((timeout_ms or 3000) / 1000))
	repeat
		if ok("mkdir " .. LOCKDIR) then return true end
		sleep_s(0.05)
	until os.time() >= deadline
	return false
end

function M.unlock()
	os.execute("rmdir " .. LOCKDIR .. " >/dev/null 2>&1")
end

-- ---------------------------------------------------------------- config

function M.config()
	local t = {}
	local raw = readfile(CONFIG)
	if raw then
		local okp, v = pcall(jsonc.parse, raw)
		if okp and type(v) == "table" then t = v end
	end
	local function num(key, default)
		local n = tonumber(t[key])
		if n == nil then return default end
		return n
	end
	local quota = num("quota_mb", 0)
	local billing = num("billing_day", 1)
	local sample = num("sample", 60)
	return {
		enabled = t.enabled == true or t.enabled == 1 or t.enabled == "1",
		quota_mb = math.max(0, math.min(10485760, math.floor(quota))),
		billing_day = math.max(1, math.min(28, math.floor(billing))),
		cutoff = t.cutoff ~= false,
		sample = math.max(10, math.min(600, math.floor(sample))),
	}
end

function M.save_config(t)
	return writefile(CONFIG, jsonc.stringify(t))
end

-- ---------------------------------------------------------------- state

local function parse_state(path)
	local raw = readfile(path)
	if not raw or raw == "" then return nil end
	local ok_parse, t = pcall(jsonc.parse, raw)
	if not ok_parse or type(t) ~= "table" then return nil end
	-- 没有 raw_total 说明不是可用的累计状态，直接跳过
	if type(t.raw_total) ~= "number" then return nil end
	return t
end

-- 读取累计状态：优先主文件，主文件缺失/损坏时回退到备份。
-- 两份都不可用才会返回空表（等于从 0 开始），并写一条日志方便事后排查。
function M.load_state()
	local a = parse_state(STATE)
	local b = parse_state(STATE_BAK)
	local st, src
	if a and b then
		-- 取较新的一份，避免读到断电前的旧备份
		if tonum(a.updated, 0) >= tonum(b.updated, 0) then st, src = a, "main" else st, src = b, "bak" end
	elseif a then
		st, src = a, "main"
	elseif b then
		st, src = b, "bak"
	end
	if not st then
		os.execute("logger -t catq10-traffic 'state missing or corrupt, counters start from 0'")
		return {}
	end
	if src == "bak" then
		os.execute("logger -t catq10-traffic 'state restored from backup'")
	end
	return st
end

function M.save_state(st)
	st.updated = os.time()
	local data = jsonc.stringify(st)
	local tmp = STATE .. ".tmp"
	if writefile(tmp, data) then
		-- 主文件用 rename 保证原子性，备份直接覆盖写；
		-- 最后 sync，避免断电时最新一次写入还停留在缓存里
		os.rename(tmp, STATE)
		writefile(STATE_BAK, data)
		os.execute("sync")
	end
end

-- 采样心跳写 /tmp（内存），不磨损 flash；页面用它判断采样是否存活
M.HB = "/tmp/cq10_traffic_hb"

function M.heartbeat()
	writefile(M.HB, tostring(os.time()))
end

-- 落盘节流：/data 上是 flash，每 60 秒写一次没有意义。
-- 结构变化（周期/日期/接口/断网状态）立即写；用量每涨 200MB 才写，
-- 且两次写入至少间隔 2 分钟，避免高速下载时频繁写盘；最长 5 分钟强制落一次
-- （断电时最多丢 5 分钟的用量，而不是先前的 20 分钟）。
local SAVE_BYTES = 200 * MB
local SAVE_SECS = 300
local SAVE_MIN_SECS = 120

function M.maybe_save(st, cfg, now)
	now = now or os.time()
	local used = tonum(st.month_used, 0)
	local age = now - tonum(st.saved_at, 0)
	local structural = (not st.saved_at)
		or st.cycle ~= st.saved_cycle
		or st.day ~= st.saved_day
		or st.iface ~= st.saved_iface
		or (st.cutoff == true) ~= (st.saved_cutoff == true)
		or (st.over == true) ~= (st.saved_over == true)
	local dirty = structural
		or (age >= SAVE_MIN_SECS and (used - tonum(st.saved_used, 0)) >= SAVE_BYTES)
		or age >= SAVE_SECS
	if not dirty then return false end
	st.saved_at = now
	st.saved_used = used
	st.saved_cycle = st.cycle
	st.saved_day = st.day
	st.saved_iface = st.iface
	st.saved_cutoff = st.cutoff == true
	st.saved_over = st.over == true
	M.save_state(st)
	return true
end

-- ---------------------------------------------------------------- counters

local function counters(dev)
	if not dev or dev == "" then return nil end
	local rx = tonumber(trim(sh("cat /sys/class/net/" .. dev .. "/statistics/rx_bytes")))
	local tx = tonumber(trim(sh("cat /sys/class/net/" .. dev .. "/statistics/tx_bytes")))
	if not rx or not tx then return nil end
	return rx + tx, rx, tx
end

-- 当前蜂窝承载设备：优先 wan 接口的 l3_device，其次默认路由，最后取计数最大的 ccmni。
function M.wan_device()
	local raw = sh("ubus call network.interface.wan status")
	local ok_parse, t = pcall(jsonc.parse, raw)
	if ok_parse and type(t) == "table" and t.up == true then
		local d = t.l3_device or t.device
		if type(d) == "string" and d:match("^ccmni") then return d end
	end
	local f = io.open("/proc/net/route", "r")
	if f then
		for line in f:lines() do
			local iface, dest = line:match("^(%S+)%s+(%S+)")
			if iface and dest == "00000000" and iface:match("^ccmni") then
				f:close()
				return iface
			end
		end
		f:close()
	end
	local best, bestv = nil, -1
	for dev in sh("ls /sys/class/net"):gmatch("%S+") do
		if dev:match("^ccmni") then
			local v = counters(dev)
			if v and v > bestv then best, bestv = dev, v end
		end
	end
	return best or "ccmni"
end

-- ---------------------------------------------------------------- billing

-- 账单周期键：账单日之前属于上一个自然月。
local function billing_cycle(day, now)
	local t = os.date("*t", now)
	local y, m = t.year, t.month
	if t.day < day then
		m = m - 1
		if m == 0 then m = 12; y = y - 1 end
	end
	return string.format("%04d-%02d", y, m)
end

function M.sample(cfg, st)
	local dev = M.wan_device()
	local total = counters(dev)
	if not total then return st end

	local initialized = type(st.raw_total) == "number"
	local delta = 0
	if not initialized then
		-- 走到这里说明状态文件读不到（首次运行或断电损坏），累计会从 0 重来，必须留痕
		os.execute("logger -t catq10-traffic 'state not initialized (no raw_total), total reset to 0'")
		st.total = 0
	elseif st.iface == dev then
		if total >= st.raw_total then
			delta = total - st.raw_total
		else
			-- 驱动/接口重置，计数器归零后从当前值重新累计。
			delta = total
		end
	end

	st.total = (tonum(st.total, 0)) + delta
	st.raw_total = total
	st.iface = dev

	local now = os.time()
	local cycle = billing_cycle(cfg.billing_day, now)
	if st.cycle ~= cycle then
		st.cycle = cycle
		st.month_base = st.total
	end
	local day = os.date("%Y-%m-%d", now)
	if st.day ~= day then
		st.day = day
		st.day_base = st.total
	end
	st.month_base = tonum(st.month_base, 0)
	st.day_base = tonum(st.day_base, 0)
	st.month_used = math.max(0, st.total - st.month_base)
	st.day_used = math.max(0, st.total - st.day_base)
	st.updated = now
	return st
end

-- ---------------------------------------------------------------- firewall

local function has_command(name)
	return ok("command -v " .. name)
end

local function ensure_chain(family, chain)
	local ipt = family == 6 and "ip6tables" or "iptables"
	os.execute(ipt .. " -N " .. chain .. " >/dev/null 2>&1")
	if not ok(ipt .. " -C FORWARD -j " .. chain) then
		os.execute(ipt .. " -I FORWARD 1 -j " .. chain .. " >/dev/null 2>&1")
	end
	os.execute(ipt .. " -F " .. chain .. " >/dev/null 2>&1")
end

-- on=true 时阻断 LAN 到蜂窝 WAN 的转发；管理后台、短信和内网不受影响。
function M.set_block(on)
	ensure_chain(4, CHAIN)
	if on then
		os.execute("iptables -A " .. CHAIN .. " -i br-lan -o ccmni+ -j REJECT >/dev/null 2>&1")
	end
	if has_command("ip6tables") then
		ensure_chain(6, CHAIN6)
		if on then
			os.execute("ip6tables -A " .. CHAIN6 .. " -i br-lan -o ccmni+ -j REJECT >/dev/null 2>&1")
		end
	end
end

function M.clear_block()
	ensure_chain(4, CHAIN)
	if has_command("ip6tables") then ensure_chain(6, CHAIN6) end
end

local function rule_present(family, chain)
	local ipt = family == 6 and "ip6tables" or "iptables"
	return ok(ipt .. " -C " .. chain .. " -i br-lan -o ccmni+ -j REJECT")
		and ok(ipt .. " -C FORWARD -j " .. chain)
end

function M.evaluate(cfg, st)
	local quota = (tonum(cfg.quota_mb, 0)) * MB
	local over = cfg.enabled and quota > 0 and (tonum(st.month_used, 0)) >= quota
	local block = over and cfg.cutoff
	st.over = over
	-- 每次采样都核对规则是否还在；fw3 重载会清掉自定义链。
	local v4 = rule_present(4, CHAIN)
	local v6 = has_command("ip6tables") and rule_present(6, CHAIN6)
	if block then
		if not v4 or (has_command("ip6tables") and not v6) then
			M.set_block(true)
			st.fw_at = os.time()
		end
	elseif v4 or v6 then
		M.clear_block()
		st.fw_at = os.time()
	end
	st.cutoff = block
	return st, over
end

function M.reset()
	local cfg = M.config()
	local st = M.load_state()
	local dev = M.wan_device()
	local total = counters(dev) or 0
	st.total = 0
	st.raw_total = total
	st.iface = dev
	st.month_base = 0
	st.day_base = 0
	st.month_used = 0
	st.day_used = 0
	st.cycle = billing_cycle(cfg.billing_day, os.time())
	st.day = os.date("%Y-%m-%d")
	st.over = false
	st.cutoff = false
	st.fw_at = os.time()
	M.clear_block()
	M.save_state(st)
	return st
end

function M.usage(cfg, st)
	local quota_bytes = (tonum(cfg.quota_mb, 0)) * MB
	-- 落盘有节流，页面按当前计数补齐尚未写盘的增量，避免限额显示滞后
	local live = 0
	if st.iface and st.iface ~= "" then
		local cur = counters(st.iface)
		local raw = tonum(st.raw_total, 0)
		if cur and raw > 0 and cur >= raw then live = cur - raw end
	end
	local month_used = tonum(st.month_used, 0) + live
	-- 采样存活时间以心跳为准，落盘时间可能落后 10 分钟
	local seen = math.max(tonum(st.updated, 0), tonum(readfile(M.HB) or "", 0))
	return {
		ok = true,
		enabled = cfg.enabled,
		quota_mb = cfg.quota_mb,
		billing_day = cfg.billing_day,
		cutoff_enabled = cfg.cutoff,
		sample = cfg.sample,
		used_total = tonum(st.total, 0) + live,
		month_used = month_used,
		day_used = tonum(st.day_used, 0) + live,
		quota_bytes = quota_bytes,
		iface = st.iface or "",
		updated = seen,
		cycle = st.cycle or "",
		over = cfg.enabled and quota_bytes > 0 and month_used >= quota_bytes,
		cutoff_active = st.cutoff == true,
		stale = (os.time() - seen) > cfg.sample * 3,
	}
end

M.MB = MB
return M
