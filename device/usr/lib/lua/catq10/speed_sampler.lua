-- 测速采样器：后台按固定间隔记录 WAN 口累计字节（时间取 /proc/uptime，0.01s 精度）
-- 用法：lua speed_sampler.lua <接口名> <最大秒数> [间隔毫秒]
local nixio = require "nixio"

local dev = arg[1]
local secs = tonumber(arg[2]) or 30
local interval_ms = tonumber(arg[3]) or 200
local out_path = "/tmp/cq10_speed.samples"

local function uptime()
	local f = io.open("/proc/uptime", "r")
	if not f then return os.time() end
	local line = f:read("*l") or ""
	f:close()
	return tonumber(line:match("^([%d%.]+)")) or os.time()
end

local function counters()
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
	return rx, tx
end

local f = io.open(out_path, "w")
if not f then os.exit(1) end
local deadline = uptime() + secs
while uptime() < deadline do
	local rx, tx = counters()
	if rx then
		-- 字节数可能超过 2^31，必须用 %.0f（Lua 5.1 的 %d 会抛错）
		f:write(string.format("%.2f %.0f %.0f\n", uptime(), rx, tx))
		f:flush()
	end
	nixio.nanosleep(0, interval_ms * 1000000)
end
f:close()
