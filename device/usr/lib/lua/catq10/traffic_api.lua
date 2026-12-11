-- Cat Q10 控制台：流量统计接口（数据逻辑在 catq10.traffic）
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"
local jsonc = require "luci.jsonc"

local M = {}

local ok_traffic, traffic = pcall(require, "catq10.traffic")

-- 配额采样与断网判定由 catq10-traffic 守护进程按 sample 间隔执行，
-- 接口只读结果；首页 60 秒刷新一次，缓存 90 秒保证跨过轮询边界
local CACHE_TTL = 90

function M.traffic()
	if not ok_traffic then http.fail("流量模块不可用", 500) return end
	local ts, body = util.cache_read("traffic")
	if ts and os.time() - ts < CACHE_TTL then
		http.raw(body)
		return
	end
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
	local data = traffic.usage(cfg, st)
	local js = jsonc.stringify(data)
	util.cache_write("traffic", js)
	http.raw(js)
end

function M.traffic_set(a)
	if not ok_traffic then http.fail("流量模块不可用", 500) return end
	local b = a.body
	local cfg = traffic.config()
	cfg.enabled = b.enabled and true or false
	if b.quota_mb ~= nil then
		local q = tonumber(b.quota_mb)
		if not q or q < 0 or q > 1048576 then http.fail("套餐额度无效", 400) return end
		cfg.quota_mb = math.floor(q)
	end
	if b.billing_day ~= nil then
		local d = tonumber(b.billing_day)
		if not d or d < 1 or d > 28 then http.fail("账单日需为 1-28", 400) return end
		cfg.billing_day = math.floor(d)
	end
	if b.sample ~= nil then
		local s = tonumber(b.sample)
		if not s or s < 10 or s > 600 then http.fail("采样间隔需为 10-600 秒", 400) return end
		cfg.sample = math.floor(s)
	end
	cfg.cutoff = b.cutoff and true or false
	if cfg.enabled and cfg.cutoff and cfg.quota_mb > 0 and b.confirm ~= true then
		http.fail("启用超限断网需要二次确认", 400)
		return
	end
	traffic.save_config(cfg)
	util.cache_del("traffic")
	session.audit("traffic.set", string.format("enabled=%s quota=%dMB billing=%d cutoff=%s",
		tostring(cfg.enabled), cfg.quota_mb, cfg.billing_day, tostring(cfg.cutoff)))
	http.out({ ok = true, config = cfg })
end

function M.traffic_reset(a)
	if not ok_traffic then http.fail("流量模块不可用", 500) return end
	if a.body.confirm ~= true then http.fail("重置流量统计需要二次确认", 400) return end
	local st = traffic.reset()
	util.cache_del("traffic")
	session.audit("traffic.reset", "reset counters")
	http.out({ ok = true, state = st })
end

return M
