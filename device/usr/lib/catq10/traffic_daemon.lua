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
