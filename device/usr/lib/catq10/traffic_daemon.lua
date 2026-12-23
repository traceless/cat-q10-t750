#!/usr/bin/lua
-- Cat Q10 流量采样守护：按配置间隔累计 ccmni 流量并执行月度限额

local T = require "catq10.traffic"

local function sleep(sec)
	local ok, nixio = pcall(require, "nixio")
	if ok and nixio and nixio.nanosleep then
		nixio.nanosleep(sec, 0)
	else
		os.execute("sleep " .. tostring(sec))
	end
end

-- 开机取证：把守护启动瞬间的状态文件情况写到 /data（跨重启保留），
-- 用来定位「断电重启后流量归零」到底发生在哪一步
local function trace(msg)
	local path = "/data/catq10/boot-trace.log"
	local f = io.open(path, "r")
	if f then
		local sz = f:seek("end")
		f:close()
		if sz and sz > 65536 then os.remove(path) end
	end
	f = io.open(path, "a")
	if f then
		f:write(string.format("%s %s\n", os.date("%Y-%m-%d %H:%M:%S"), msg))
		f:close()
	end
end

do
	local function statline(p)
		local f = io.open(p, "r")
		if not f then return p:match("[^/]+$") .. "=missing" end
		local body = f:read("*a") or ""
		f:close()
		return string.format("%s=%dB", p:match("[^/]+$"), #body)
	end
	local st = T.load_state()
	trace(string.format("daemon start | %s | %s | total=%s raw=%s iface=%s updated=%s dev=%s",
		statline("/data/catq10/traffic_state.json"),
		statline("/data/catq10/traffic_state.json.bak"),
		tostring(st.total), tostring(st.raw_total), tostring(st.iface),
		tostring(st.updated), T.wan_device()))
end

while true do
	local cfg = T.config()
	if T.lock(3000) then
		local ok, st = pcall(function()
			local s = T.load_state()
			T.sample(cfg, s)
			T.evaluate(cfg, s)
			T.maybe_save(s, cfg)
			return s
		end)
		T.unlock()
		if not ok then
			os.execute("logger -t catq10-traffic 'sample failed'")
		end
	end
	T.heartbeat()
	sleep(cfg.sample)
end
