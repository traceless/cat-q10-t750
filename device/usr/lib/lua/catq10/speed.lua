-- Cat Q10 控制台：测速（HTTP 多流 / iperf3）与延迟测试
local util = require "catq10.util"
local http = require "catq10.http"
local jsonc = require "luci.jsonc"

local M = {}

local SPEED_BASE = "/tmp/cq10_speed"
local SPEED_DONE = SPEED_BASE .. ".done"
local SPEED_META = SPEED_BASE .. ".meta"
local SPEED_LAT = SPEED_BASE .. ".lat"
local SPEED_SAMPLES = SPEED_BASE .. ".samples"
local SPEED_PING = SPEED_BASE .. ".ping"
local HIST_FILE = "/data/catq10/speed_history.json"
local HIST_SEEN = SPEED_BASE .. ".seen"
local HIST_MAX = 20
local SAMPLE_MS = 200      -- 目标采样间隔
local SAMPLE_SLEEP_MS = 80 -- 实际下发的 sleep（文件读取本身有开销，约合 200ms 一次）
local STEADY_SKIP = 2      -- 丢弃前 2 秒慢启动

-- 统一用 /proc/uptime 的秒级浮点时间，采样与任务起点同一时间基准
local function uptime_now()
	local f = io.open("/proc/uptime", "r")
	if not f then return os.time() end
	local line = f:read("*l") or ""
	f:close()
	return tonumber(line:match("^([%d%.]+)")) or os.time()
end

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

local function history_read()
	local ok, list = pcall(jsonc.parse, util.rf(HIST_FILE))
	if ok and type(list) == "table" then return list end
	return {}
end

local function history_append(rec)
	local list = history_read()
	table.insert(list, 1, rec)
	-- 列表是新→旧，超出上限时删掉末尾（最旧）的记录
	while #list > HIST_MAX do table.remove(list) end
	local f = io.open(HIST_FILE, "w")
	if f then
		f:write(jsonc.stringify(list))
		f:close()
	end
end

-- 读 WAN 口累计字节数，供前端计算瞬时速率（实时曲线）
local function wan_counters()
	local dev = util.sh("ip route show default 2>/dev/null"):match("dev%s+(%S+)")
	if not dev then return nil end
	local h = io.open("/proc/net/dev", "r")
	if not h then return nil end
	local rx, tx
	for line in h:lines() do
		local name, rest = line:match("^%s*([%w%.%-]+):%s*(.*)$")
		if name == dev then
			local f = {}
			for v in rest:gmatch("%d+") do f[#f + 1] = tonumber(v) end
			rx, tx = f[1], f[9]
			break
		end
	end
	h:close()
	if not rx then return nil end
	return { dev = dev, rx = rx, tx = tx, ts = uptime_now() }
end

local function speed_running()
	local meta = util.rf(SPEED_META)
	if meta == "" then return false end
	local d = io.open(SPEED_DONE, "r")
	if d then d:close() return false end
	-- 脚本异常退出不会写完成标记，超过预计时长后视为已结束，避免永久卡住
	local dir, dur, started = meta:match("\t([%w]+)\t(%d+)\t([%d%.]+)\t")
	local limit = (tonumber(dur) or 10) * ((dir == "both") and 2 or 1) + 40
	if tonumber(started) and (uptime_now() - tonumber(started)) > limit then return false end
	return true
end

local function phase_file(phase)
	return SPEED_BASE .. "." .. phase .. ".json"
end

-- 单相位结果解析：返回 bps（HTTP 模式分母是设定时长，iperf 用自身结果）
local function read_phase_bps(mode, phase, dur)
	local path = phase_file(phase)
	if util.rf(path) == "" then return nil end
	if mode == "http" then
		local bytes, secs = util.rf(path):match("^(%d+)%s+([%d%.]+)")
		if bytes and tonumber(bytes) > 0 and (tonumber(secs) or 0) > 0 then
			return tonumber(bytes) * 8 / tonumber(secs)
		end
		return nil
	end
	local ok, j = pcall(jsonc.parse, util.rf(path))
	if not ok or type(j) ~= "table" then return nil end
	local e = j["end"] or {}
	local sr, ss = e.sum_received or {}, e.sum_sent or {}
	if phase == "down" then return sr.bits_per_second end
	return ss.bits_per_second
end

local function load_samples()
	local list = {}
	for line in util.rf(SPEED_SAMPLES):gmatch("[^\n]+") do
		local t, rx, tx = line:match("^([%d%.]+)%s+(%d+)%s+(%d+)")
		if t then list[#list + 1] = { t = tonumber(t), rx = tonumber(rx), tx = tonumber(tx) } end
	end
	return list
end

-- 按相位统计：丢弃前 STEADY_SKIP 秒，返回稳态平均与峰值（bps）
local function phase_stats(samples, started, dur, dir, idx)
	local lo = started + (idx - 1) * dur
	local sum, n, peak = 0, 0, 0
	for i = 2, #samples do
		local a, b = samples[i - 1], samples[i]
		local dt = b.t - a.t
		local rel = a.t - lo
		if dt > 0 and rel >= 0 and rel < dur then
			local bytes = (dir == "up") and (b.tx - a.tx) or (b.rx - a.rx)
			local mbps = bytes > 0 and bytes * 8 / dt / 1e6 or 0
			if mbps > peak then peak = mbps end
			if rel >= STEADY_SKIP then
				sum = sum + mbps
				n = n + 1
			end
		end
	end
	if n == 0 then return nil, (peak > 0 and peak * 1e6 or nil) end
	return sum / n * 1e6, peak * 1e6
end

-- 200ms 采样进程（独立 lua 脚本，sleep 间隔由 nixio 控制）
local SAMPLER = "/usr/lib/lua/catq10/speed_sampler.lua"

-- HTTP 相位：循环拉/推直到时长用完，按实际字节数 ÷ 设定时长 计算
local function http_phase_script(dir, urls, dur, streams, outfile)
	local jobs = {}
	local head = "F=/tmp/cq10_spd_; rm -f ${F}*; DUR=" .. dur ..
		"; now() { cut -d. -f1 /proc/uptime; }; END=$(( $(now) + DUR )); "
	if dir == "up" then
		head = head .. "dd if=/dev/zero of=/tmp/cq10_speed.up bs=1M count=16 2>/dev/null; "
		for i = 1, streams do
			jobs[#jobs + 1] = "( while [ $(now) -lt $END ]; do " ..
				"curl -s -o /dev/null -w '%{size_upload} %{time_total}\\n' -m $(( END - $(now) + 2 )) " ..
				"-X POST --data-binary @/tmp/cq10_speed.up 'https://speed.cloudflare.com/__up' " ..
				">>${F}" .. i .. " 2>&1; done ) &"
		end
		return head .. table.concat(jobs, " ") .. " wait; " ..
			"awk -v DUR=" .. dur .. " '{b+=$1} END {print b, DUR}' ${F}* >" .. outfile .. " 2>&1; " ..
			"rm -f ${F}* /tmp/cq10_speed.up"
	end
	for i = 1, streams do
		jobs[#jobs + 1] = "( while [ $(now) -lt $END ]; do " ..
			"curl -s -o /dev/null -w '%{size_download} %{time_total}\\n' -m $(( END - $(now) + 2 )) " ..
			util.shq(urls[i]) .. " >>${F}" .. i .. " 2>&1; done ) &"
	end
	return head .. table.concat(jobs, " ") .. " wait; " ..
		"awk -v DUR=" .. dur .. " '{b+=$1} END {print b, DUR}' ${F}* >" .. outfile .. " 2>&1; rm -f ${F}*"
end

local function iperf_phase_script(dir, host, port, dur, outfile)
	local rev = (dir == "down") and " -R" or ""
	return "iperf3 -c " .. util.shq(host) .. " -p " .. port .. " -t " .. dur .. rev ..
		" -J >" .. outfile .. " 2>&1 & P=$!; i=0; " ..
		"while kill -0 $P 2>/dev/null && [ $i -lt " .. (dur + 12) .. " ]; do sleep 1; i=$((i+1)); done; " ..
		"kill -9 $P 2>/dev/null; "
end

function M.speed_start(a)
	if speed_running() then http.fail("已有测速任务在运行", 409) return end
	local body = a.body or {}
	local mode = (body.mode == "iperf") and "iperf" or "http"
	local host = tostring(body.host or "")
	local port = tonumber(body.port) or 5201
	local dur = tonumber(body.duration) or 10
	local dir = tostring(body.direction or "down")
	if dir ~= "down" and dir ~= "up" and dir ~= "both" then dir = "down" end
	local node = tostring(body.node or "tuna")
	local node_info = SPEED_NODES[node] or SPEED_NODES.tuna
	node = SPEED_NODES[node] and node or "tuna"

	if dur < 5 or dur > 30 then http.fail("时长不合法", 400) return end
	local streams = tonumber(body.streams) or 4
	if streams < 1 then streams = 1 elseif streams > 4 then streams = 4 end
	if mode == "iperf" then
		if not host:match("^[%w%.%-:]+$") or #host > 100 then
			http.fail("测速服务器地址不合法", 400)
			return
		end
		if port < 1 or port > 65535 then http.fail("端口不合法", 400) return end
	else
		host = (dir == "up") and "speed.cloudflare.com" or node_info.host
		port = 0
	end

	os.remove(SPEED_DONE)
	os.remove(phase_file("down"))
	os.remove(phase_file("up"))
	os.remove(SPEED_PING)
	local f = io.open(SPEED_META, "w")
	if f then
		f:write(host .. "\t" .. port .. "\t" .. dir .. "\t" .. dur .. "\t" ..
			string.format("%.3f", uptime_now()) .. "\t" .. mode .. "\t" .. node .. "\t" .. streams)
		f:close()
	end

	-- 下行 + 上行 时按「先下后上」顺序串行执行
	local phases = (dir == "both") and { "down", "up" } or { dir }
	local urls = {}
	if mode == "http" then
		urls = { node_info.url }
		for _, k in ipairs({ "tuna", "ustc", "aliyun", "huawei" }) do
			if k ~= node and #urls < streams then
				table.insert(urls, SPEED_NODES[k].url)
			end
		end
		while #urls < streams do table.insert(urls, node_info.url) end
	end

	local parts = {}
	for _, ph in ipairs(phases) do
		if mode == "http" then
			parts[#parts + 1] = http_phase_script(ph, urls, dur, streams, phase_file(ph))
		else
			parts[#parts + 1] = iperf_phase_script(ph, host, port, dur, phase_file(ph))
		end
	end
	local total = dur * #phases
	local dev = wan_counters()
	-- 测速同时顺手采一次延迟，供历史记录使用（流量极小）
	local ping_host = (mode == "iperf") and host or node_info.host
	os.execute("( ping -c 5 -W 1 " .. util.shq(ping_host) .. " > " .. SPEED_PING ..
		" 2>&1 & ) >/dev/null 2>&1")
	os.execute("( lua " .. SAMPLER .. " " .. util.shq(dev and dev.dev or "") .. " " ..
		(total + 8) .. " " .. SAMPLE_SLEEP_MS .. " >/dev/null 2>&1 &)")
	os.execute("( " .. table.concat(parts, "; ") .. "; touch " .. SPEED_DONE .. " ) >/dev/null 2>&1 &")

	http.out({ ok = true, running = true, mode = mode, host = host, port = port,
		direction = dir, node = node, streams = streams, duration = dur,
		phases = #phases })
end

function M.speed_samples()
	local meta = util.rf(SPEED_META)
	-- 取第 5 个字段（任务起点，/proc/uptime 秒）
	local started = tonumber(select(5, meta:match("([^\t]*)\t(%d+)\t([%w]+)\t(%d+)\t([%d%.]+)")))
	http.out({ ok = true, started = started or 0, samples = load_samples() })
end

-- 解析 ping 输出，返回平均延迟与抖动（毫秒）
local function parse_ping(path)
	local times = {}
	for t in util.rf(path):gmatch("time=([%d%.]+)%s*ms") do times[#times + 1] = tonumber(t) end
	if #times == 0 then return nil, nil end
	local sum, jit, prev = 0, 0, nil
	for _, t in ipairs(times) do
		sum = sum + t
		if prev then jit = jit + math.abs(t - prev) end
		prev = t
	end
	return sum / #times, jit / math.max(1, #times - 1)
end

function M.speed_latency(a)
	local node = tostring(a.body.node or "tuna")
	local info = SPEED_NODES[node]
	if not info then http.fail("测速节点不存在", 400) return end
	local raw = util.sh("ping -c 8 -W 1 " .. util.shq(info.host))
	local times, lost = {}, nil
	for t in raw:gmatch("time=([%d%.]+)%s*ms") do times[#times + 1] = tonumber(t) end
	lost = tonumber(raw:match("(%d+)%% packet loss"))
	if #times == 0 then
		http.out({ ok = false, host = info.host, name = info.name, error = "Ping 无响应", loss = lost or 100 })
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
	http.out({
		ok = true, host = info.host, name = info.name,
		avg = sum / #times, min = mn, max = mx,
		jitter = jitter / math.max(1, #times - 1),
		loss = lost or 0, samples = #times
	})
	local f = io.open(SPEED_LAT, "w")
	if f then
		f:write(jsonc.stringify({
			ts = os.time(), node = node, name = info.name,
			avg = sum / #times, jitter = jitter / math.max(1, #times - 1), loss = lost or 0
		}))
		f:close()
	end
end

function M.speed_history()
	http.out({ ok = true, entries = history_read() })
end

function M.speed_status()
	local running = speed_running()
	local meta = util.rf(SPEED_META)
	local host, port, dir, dur, started, mode, node, streams =
		meta:match("([^\t]*)\t(%d+)\t([%w]+)\t(%d+)\t([%d%.]+)\t(%w*)\t([%w]*)\t?(%d*)")
	mode = mode or "iperf"
	local phases = (dir == "both") and 2 or 1
	local started_ts = tonumber(started) or 0
	local dur_n = tonumber(dur) or 10
	local result = {
		ok = true, running = running, mode = mode,
		host = host,
		port = tonumber(port), direction = dir,
		duration = dur_n, phases = phases, started = started_ts,
		elapsed = started_ts > 0 and math.max(0, uptime_now() - started_ts) or 0,
		node = (node ~= "" and node) or "tuna",
		streams = tonumber(streams) or 1,
		sample_ms = SAMPLE_MS,
		wan = wan_counters()
	}

	if not running then
		local samples = load_samples()
		local down_bps, down_peak, up_bps, up_peak
		if dir == "down" or dir == "both" then
			down_bps, down_peak = phase_stats(samples, started_ts, dur_n, "down", 1)
		end
		if dir == "up" then
			up_bps, up_peak = phase_stats(samples, started_ts, dur_n, "up", 1)
		elseif dir == "both" then
			up_bps, up_peak = phase_stats(samples, started_ts, dur_n, "up", 2)
		end
		-- 采样缺失时退回 curl/iperf 结果
		if not down_bps and (dir == "down" or dir == "both") then
			down_bps = read_phase_bps(mode, "down", dur_n)
		end
		if not up_bps and (dir == "up" or dir == "both") then
			up_bps = read_phase_bps(mode, "up", dur_n)
		end
		result.download = down_bps
		result.download_peak = down_peak
		result.upload = up_bps
		result.upload_peak = up_peak
		if not (down_bps or up_bps) then
			result.error = "测速失败（网络不可达或被中断）"
		end

		-- 单次任务只记录一条历史，避免轮询重复写入
		if started_ts > 0 and (down_bps or up_bps) then
			if util.rf(HIST_SEEN) ~= string.format("%.3f", started_ts) then
				-- 优先用本次测速期间采集的 ping，其次用上次手动延迟测试
				local lat_avg, lat_jit = parse_ping(SPEED_PING)
				if not lat_avg then
					local ok_lat, lat = pcall(jsonc.parse, util.rf(SPEED_LAT))
					if ok_lat and type(lat) == "table" then
						lat_avg, lat_jit = lat.avg, lat.jitter
					end
				end
				history_append({
					ts = os.time(), mode = mode, node = result.node, host = host,
					direction = dir,
					download = down_bps or 0, upload = up_bps or 0,
					download_peak = down_peak or 0, upload_peak = up_peak or 0,
					latency = lat_avg, jitter = lat_jit
				})
				local f = io.open(HIST_SEEN, "w")
				if f then f:write(string.format("%.3f", started_ts)) f:close() end
			end
		end
	end

	http.out(result)
end

return M
