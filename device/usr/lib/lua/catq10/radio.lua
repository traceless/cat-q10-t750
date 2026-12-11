-- Cat Q10 控制台：网络制式 / 频段 / 小区锁定与 90 秒自动回滚
local util = require "catq10.util"
local at = require "catq10.at"
local http = require "catq10.http"
local session = require "catq10.session"
local jsonc = require "luci.jsonc"
local sys = require "luci.sys"

local M = {}

local RAT_BITS = { lte = 16, nr = 64, both = 80 }
local STATE_FILE = "/data/catq10/radio_state.json"
local PENDING_FILE = "/tmp/cq10_pending"

local function load_state()
	local ok, parsed = pcall(jsonc.parse, util.rf(STATE_FILE))
	if ok and type(parsed) == "table" then return parsed end
	return {}
end

local function save_state(state)
	local f = io.open(STATE_FILE, "w")
	if f then
		f:write(jsonc.stringify(state))
		f:close()
	end
	-- 制式/频段/小区变更后立即失效缓存，前端刷新即可看到新状态
	util.cache_del("status")
	util.cache_del("status_slow")
	util.cache_del("bands")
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
	util.cache_del("status")
	util.cache_del("status_slow")
	util.cache_del("bands")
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
	local line = at.cricli("get_pref_rat"):match("Preferred RAT:%s*([^\r\n]+)") or ""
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
	return parse_band_section(at.cricli("get_band_mode"), "LTE band enabled:", "NR5G band enabled:")
end

local function supported_bands()
	return parse_band_section(at.cricli("band_cap"), "LTE band capability:", "NR5G band capability:")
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

function M.rat(a)
	local body = a.body
	local mode = body.mode
	local target = RAT_BITS[mode]
	if not target then http.fail("mode 必须是 lte / nr / both", 400) return end

	local prev = pref_bits()
	local res = at.cricli("set_pref_rat " .. target)
	if not res:match("rc:%s*0") then
		http.fail("切换失败: " .. util.trim(res), 500)
		return
	end

	local state = load_state()
	state.last = { prev = prev, target = target, mode = mode, ts = os.time() }
	save_state(state)
	session.audit("rat.set", mode)

	local id, expiry = begin_pending("/usr/bin/cricli set_pref_rat " .. prev)
	http.out({
		ok = true, mode = mode, target = target, prev = prev,
		pending_id = id, revert_in = 90, expiry = expiry
	})
end

function M.bands()
	-- 频段能力基本静态，启用列表只在锁定时变；缓存 60 秒，写操作时失效
	local ts, body = util.cache_read("bands")
	if ts and os.time() - ts < 60 then
		http.raw(body)
		return
	end
	local en_lte, en_nr = enabled_bands()
	local cap_lte, cap_nr = supported_bands()
	local data = {
		ok = true,
		enabled = { lte = en_lte, nr = en_nr },
		supported = { lte = cap_lte, nr = cap_nr }
	}
	local js = jsonc.stringify(data)
	util.cache_write("bands", js)
	http.raw(js)
end

function M.band_lock(a)
	local body = a.body
	local cap_lte, cap_nr = supported_bands()
	local allowed_lte, allowed_nr = {}, {}
	for _, v in ipairs(cap_lte) do allowed_lte[v] = true end
	for _, v in ipairs(cap_nr) do allowed_nr[v] = true end

	local lte = sanitize_bands(body.lte or {}, allowed_lte)
	local nr = sanitize_bands(body.nr or {}, allowed_nr)
	if not lte or not nr then http.fail("包含设备不支持的频段", 400) return end
	if #lte == 0 and #nr == 0 then http.fail("请至少选择一个频段", 400) return end

	local prev_lte, prev_nr = enabled_bands()
	if #prev_lte == 0 then prev_lte = cap_lte end
	if #prev_nr == 0 then prev_nr = cap_nr end

	local res = at.cricli("set_band_mode '' " .. quote_bands(lte) .. " " .. quote_bands(nr))
	if not res:match("rc:%s*0") then
		http.fail("频段锁定失败: " .. util.trim(res), 500)
		return
	end

	local state = load_state()
	state.band = { lte = lte, nr = nr, ts = os.time() }
	save_state(state)
	session.audit("band.lock", "LTE=" .. table.concat(lte, ",") .. " NR=" .. table.concat(nr, ","))

	local id, expiry = begin_pending(
		"/usr/bin/cricli set_band_mode '' " .. quote_bands(prev_lte) .. " " .. quote_bands(prev_nr))
	http.out({
		ok = true, lte = lte, nr = nr, pending_id = id,
		revert_in = 90, expiry = expiry
	})
end

function M.band_unlock()
	local cap_lte, cap_nr = supported_bands()
	local res = at.cricli("set_band_mode '' " .. quote_bands(cap_lte) .. " " .. quote_bands(cap_nr))
	if not res:match("rc:%s*0") then
		http.fail("恢复失败: " .. util.trim(res), 500)
		return
	end
	clear_pending()
	local state = load_state()
	state.band = nil
	save_state(state)
	session.audit("band.unlock", "restore all bands")
	http.out({ ok = true, message = "已恢复全部频段", lte = cap_lte, nr = cap_nr })
end

function M.cell_lock(a)
	local body = a.body
	local pci = tonumber(body.pci)
	local arfcn = tonumber(body.arfcn)
	local band = tonumber(body.band)
	local rat = tostring(body.rat or "NR5G")

	if not pci or not arfcn then http.fail("pci / arfcn 无效", 400) return end

	local args
	if rat == "LTE" then
		args = "'1," .. pci .. "," .. arfcn .. "' '0'"
	else
		if not band then http.fail("NR 小区需要 band", 400) return end
		args = "'0' '1," .. pci .. "," .. arfcn .. "," .. band .. "'"
	end

	local res = at.cricli("cell_band_whitelist " .. args)
	if not res:match("rc:%s*0") then
		http.fail("小区锁定失败: " .. util.trim(res), 500)
		return
	end

	local state = load_state()
	state.cell = { pci = pci, arfcn = arfcn, band = band, rat = rat, ts = os.time() }
	save_state(state)
	session.audit("cell.lock", rat .. " pci=" .. pci .. " arfcn=" .. arfcn ..
		(band and (" band=" .. band) or ""))

	local id, expiry = begin_pending("/usr/bin/cricli cell_band_whitelist '0' '0'")
	http.out({
		ok = true, pci = pci, arfcn = arfcn, band = band,
		pending_id = id, revert_in = 90, expiry = expiry
	})
end

function M.lock_confirm(a)
	local id = tostring(a.body.id or "")
	local p = pending_read()
	if not p then http.fail("没有待确认的变更", 410) return end
	if p.id ~= id then http.fail("任务已过期或已被还原", 410) return end
	clear_pending()
	session.audit("lock.confirm", "id=" .. id)
	http.out({ ok = true, message = "已保持当前配置" })
end

function M.lock_cancel()
	local p = pending_read()
	if not p then http.out({ ok = true, message = "没有待还原任务" }) return end
	clear_pending()
	util.sh(p.cmd)
	session.audit("lock.cancel", p.cmd)
	http.out({ ok = true, message = "已还原到变更前配置" })
end

function M.cell_unlock()
	local res = at.cricli("cell_band_whitelist '0' '0'")
	if not res:match("rc:%s*0") then
		http.fail("解除失败: " .. util.trim(res), 500)
		return
	end
	clear_pending()
	local state = load_state()
	state.cell = nil
	save_state(state)
	session.audit("cell.unlock", "")
	http.out({ ok = true, message = "已解除小区/频点锁定" })
end

return M
