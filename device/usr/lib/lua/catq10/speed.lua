-- Cat Q10 控制台：测速（HTTP 多流 / iperf3）与延迟测试
local util = require "catq10.util"
local http = require "catq10.http"
local jsonc = require "luci.jsonc"

local M = {}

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

function M.speed_start(a)
	if speed_running() then http.fail("已有测速任务在运行", 409) return end
	local body = a.body
	local mode = (body.mode == "iperf") and "iperf" or "http"
	local host = tostring(body.host or "")
	local port = tonumber(body.port) or 5201
	local dur = tonumber(body.duration) or 5
	local dir = (body.direction == "up") and "up" or "down"
	local node = tostring(body.node or "tuna")
	local node_info = SPEED_NODES[node] or SPEED_NODES.tuna
	node = SPEED_NODES[node] and node or "tuna"

	if dur < 3 or dur > 15 then http.fail("时长不合法", 400) return end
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
					"--max-time " .. (dur + 5) .. " " .. util.shq(urls[i]) ..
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
			"iperf3 -c " .. util.shq(host) .. " -p " .. port .. " -t " .. dur .. rev ..
			" -J >" .. SPEED_JSON .. " 2>&1 & P=$!; i=0; " ..
			"while kill -0 $P 2>/dev/null && [ $i -lt " .. (dur + 12) .. " ]; do sleep 1; i=$((i+1)); done; " ..
			"kill -9 $P 2>/dev/null; touch " .. SPEED_DONE
		os.execute("( " .. script .. " ) >/dev/null 2>&1 &")
	end

	http.out({ ok = true, running = true, mode = mode, host = host, port = port,
		direction = dir, node = node, streams = streams })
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
end

function M.speed_status()
	local running = speed_running()
	local meta = util.rf(SPEED_META)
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

	if not running and util.rf(SPEED_JSON) ~= "" then
		if mode == "http" then
			-- 多流结果：总字节数 + 最长耗时
			local bytes, secs = util.rf(SPEED_JSON):match("^(%d+)%s+([%d%.]+)")
			if bytes and tonumber(bytes) > 0 and (tonumber(secs) or 0) > 0 then
				result[dir == "up" and "upload" or "download"] = tonumber(bytes) * 8 / tonumber(secs)
				result.bytes = tonumber(bytes)
			else
				local speed, size = util.rf(SPEED_JSON):match("^(%d+%.?%d*)%s+(%d+)")
				if speed and tonumber(speed) > 0 then
					result[dir == "up" and "upload" or "download"] = tonumber(speed) * 8
					result.bytes = tonumber(size)
				else
					result.error = "测速失败（网络不可达或被中断）"
				end
			end
		else
			local ok, j = pcall(jsonc.parse, util.rf(SPEED_JSON))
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
	http.out(result)
end

return M
