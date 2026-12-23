#!/usr/bin/lua
-- WAN IPv6 守护：发现板子没有公网 IPv6 时自动重拨（限频），并把状态写出来给 WebUI 读
--
-- 为什么需要：mipc 协议只在 PDP 激活时读一次 modem 上报的 IPv6 地址。若那一刻 modem
-- 的 IPv6 还没就绪（只报 fe80::），板子就一直拿不到公网前缀；该链路没有 RA、
-- 也没有 DHCPv6 服务器，客户端侧无法补救，只能重新拨号。
--
-- 安全约束：
--   1. 只在 wan 真正 up 且拿到 l3_device 时才判定 IPv6 缺失；wan 自己在重试时不插手，
--      避免和 netifd 的重拨叠加成重试风暴。
--   2. 与 WebUI 手动重置共用 /var/lock/cq10_wan_redial.lock，避免并发 ifup。
--   3. 排除 deprecated 地址，避免旧前缀被误判为“IPv6 正常”。
--   4. 可在 WebUI 关闭守护；关闭后只上报状态，不自动重拨。
local util = require "catq10.util"
local jsonc = require "luci.jsonc"

local INTERVAL = 120      -- 正常检查间隔（秒）
local MISS_TRIGGER = 2    -- 连续缺失几次后重拨
local HOUR_LIMIT = 3      -- 每小时最多重拨次数，避免反复断网
local COOLDOWN = 45       -- 重拨后等待多久再检查
local MAX_WAIT = 600      -- 限频后的最长等待
local STATE = "/tmp/cq10_ipv6.state"
local CONF = "/data/catq10/ipv6.json"
local LOCK = "/var/lock/cq10_wan_redial.lock"
local MANUAL = "/tmp/cq10_ipv6.manual"

local function log(msg)
	os.execute("logger -t catq10-ipv6 " .. util.shq(msg))
end

local function sleep(sec)
	local ok, nixio = pcall(require, "nixio")
	if ok and nixio and nixio.nanosleep then
		nixio.nanosleep(sec, 0)
	else
		os.execute("sleep " .. tostring(sec))
	end
end

local function enabled()
	local ok, t = pcall(jsonc.parse, util.rf(CONF))
	if ok and type(t) == "table" and t.guard == false then return false end
	return true
end

-- 返回 wan 是否 up、当前 l3 设备名
local function wan_status()
	local d = util.sh("ubus call network.interface.wan status", 5)
	return d:match('"up"%s*:%s*true') ~= nil,
		d:match('"l3_device"%s*:%s*"([^"]+)"') or ""
end

-- deprecated 地址仍然会被 ip -6 addr 列出来，不能当作可用 IPv6
local function has_v6(dev)
	if dev == "" then return false end
	local out = util.sh("ip -6 addr show dev " .. util.shq(dev) .. " scope global", 5)
	for line in out:gmatch("[^\r\n]+") do
		if line:match("inet6%s+[%x:]+/") and not line:match("deprecated") then
			return true
		end
	end
	return false
end

local redials = {}
local miss = 0
local fail_streak = 0

local function prune(now)
	local kept = {}
	for _, t in ipairs(redials) do
		if now - t < 3600 then kept[#kept + 1] = t end
	end
	redials = kept
end

local function last_redial()
	prune(os.time())
	local last = #redials > 0 and redials[#redials] or 0
	local manual = tonumber(util.rf(MANUAL)) or 0
	return math.max(last, manual)
end

local function save_state(m)
	local now = os.time()
	prune(now)
	local f = io.open(STATE, "w")
	if not f then return end
	f:write("enabled=" .. (enabled() and 1 or 0) .. "\n")
	f:write("miss=" .. m .. "\n")
	f:write("redials_1h=" .. #redials .. "\n")
	f:write("last_redial=" .. last_redial() .. "\n")
	f:write("fail_streak=" .. fail_streak .. "\n")
	f:close()
end

while true do
	local wait = INTERVAL
	local on = enabled()
	local up, dev = wan_status()

	if not on then
		miss = 0
		fail_streak = 0
	elseif not up then
		-- wan 正在重试或未拨号：交给 netifd，守护不额外 ifup
		miss = 0
		fail_streak = 0
	elseif has_v6(dev) then
		if miss > 0 or fail_streak > 0 then log("ipv6 recovered on " .. dev) end
		miss = 0
		fail_streak = 0
	else
		miss = miss + 1
		log("ipv6 missing on " .. dev .. " (miss=" .. miss .. ")")

		if miss >= MISS_TRIGGER then
			local now = os.time()
			local last = last_redial()
			if now - last < 30 then
				log("recent redial, wait for result")
				wait = COOLDOWN
			elseif #redials < HOUR_LIMIT then
				if util.lock_dir(LOCK, 180) then
					-- 拿到锁后再确认一次：期间可能被 WebUI 关闭或 wan 已经掉了
					local on2 = enabled()
					local up2 = wan_status()
					if on2 and up2 then
						table.insert(redials, now)
						fail_streak = fail_streak + 1
						log("re-dial wan to recover ipv6 (" .. #redials .. " in 1h)")
						os.execute("(ifup wan >/dev/null 2>&1 &)")
						miss = 0
						wait = COOLDOWN
					else
						wait = INTERVAL
					end
					util.unlock_dir(LOCK)
				else
					log("another redial in progress, skip")
					wait = COOLDOWN
				end
			else
				-- 限频后逐步拉长检查间隔，避免每小时固定打断 3 次
				local mult = 2 ^ math.min(fail_streak, 3)
				wait = math.min(MAX_WAIT, INTERVAL * mult)
				log("ipv6 still missing, rate limited (" .. #redials .. "/h), next check in " .. wait .. "s")
			end
		end
	end

	save_state(miss)
	sleep(wait)
end
