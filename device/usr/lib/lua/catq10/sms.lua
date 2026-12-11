-- Cat Q10 控制台：短信、短信中心与 USSD
local util = require "catq10.util"
local at = require "catq10.at"
local atdev = require "catq10.atdev"
local http = require "catq10.http"
local session = require "catq10.session"
local jsonc = require "luci.jsonc"

local M = {}

-- 页面 20 秒轮询一次，缓存 25 秒可让相邻两次轮询命中一次
local CACHE_TTL = 25

local SMS_DB = "/data/misc/smsDB.db"

local SMS_ERR = {
	[1] = "modem 无响应",
	[2] = "短信消息队列未就绪（固件 WMS 异常或 SIM 未开通短信）",
	[3] = "参数错误",
	[4] = "存储已满"
}

local function sqlite(sql)
	return util.sh("sqlite3 " .. util.shq(SMS_DB) .. " " .. util.shq(sql))
end

-- cricli 把 UCS2 代理对（emoji 等）按 CESU-8 写进库（ED A0.. / ED B0..），
-- 浏览器无法解码；这里转成标准 4 字节 UTF-8。
local function fix_surrogates(s)
	if not s:find("\237[\160-\175]") then return s end
	local out, i, n = {}, 1, #s
	while i <= n do
		local b1, b2, b3 = s:byte(i, i + 2)
		local b4, b5, b6 = s:byte(i + 3, i + 5)
		if b1 == 0xED and b2 and b3 and b2 >= 0xA0 and b2 <= 0xAF
			and b4 == 0xED and b5 and b5 >= 0xB0 and b5 <= 0xBF and b6 then
			local hi = ((b1 % 0x10) * 0x1000) + ((b2 % 0x40) * 0x40) + (b3 % 0x40)
			local lo = ((b4 % 0x10) * 0x1000) + ((b5 % 0x40) * 0x40) + (b6 % 0x40)
			local cp = 0x10000 + (hi - 0xD800) * 0x400 + (lo - 0xDC00)
			out[#out + 1] = string.char(
				0xF0 + math.floor(cp / 0x40000),
				0x80 + math.floor(cp / 0x1000) % 0x40,
				0x80 + math.floor(cp / 0x40) % 0x40,
				0x80 + cp % 0x40)
			i = i + 6
		else
			out[#out + 1] = string.char(b1)
			i = i + 1
		end
	end
	return table.concat(out)
end

function M.sms()
	local ts, body = util.cache_read("sms")
	if ts and os.time() - ts < CACHE_TTL then
		http.raw(body)
		return
	end
	local raw = util.sh("sqlite3 -separator '|~|' " .. util.shq(SMS_DB) .. " " ..
		util.shq("select ID,PHONE,DATETIME,READ,replace(replace(CONTENT,char(10),' '),char(13),' ') from sms order by ID desc limit 100;"))
	local list, unread = {}, 0
	for line in raw:gmatch("[^\r\n]+") do
		local id, phone, dt, read, content = line:match("^(%d+)|~|(.-)|~|(.-)|~|(%d+)|~|(.*)$")
		if id then
			local rd = (read == "1")
			if not rd then unread = unread + 1 end
			list[#list + 1] = {
				id = tonumber(id), phone = phone, datetime = dt,
				read = rd, content = fix_surrogates(content)
			}
		end
	end
	-- 说明：这里只读本地库。modem 的 get_msg_list 由 sms_sync.lua 低频同步，
	-- 页面 20 秒轮询若直接查 modem，会把厂商 WMS 打挂（error 2）
	-- 长短信分片合并：同号码、同时间且 ID 相邻的分片拼为一条
	local groups = {}
	for i = 1, #list do
		local cur = list[i]
		local g = groups[#groups]
		local cid = tonumber(cur.id)
		local pid = g and tonumber(g[#g].id)
		if g and cid and pid and pid - cid == 1
			and g[1].phone == cur.phone and g[1].datetime == cur.datetime then
			g[#g + 1] = cur
		else
			groups[#groups + 1] = { cur }
		end
	end

	local merged = {}
	for _, g in ipairs(groups) do
		if #g == 1 then
			local one = g[1]
			merged[#merged + 1] = {
				id = one.id, ids = { one.id }, phone = one.phone,
				datetime = one.datetime, read = one.read, content = one.content
			}
		else
			-- 分片到达顺序不固定：长分片在前、短尾片在后，同长按 ID 倒序
			table.sort(g, function(a, b)
				local la, lb = #(a.content or ""), #(b.content or "")
				if la ~= lb then return la > lb end
				return (tonumber(a.id) or 0) > (tonumber(b.id) or 0)
			end)
			local parts, ids, rd = {}, {}, true
			for _, seg in ipairs(g) do
				parts[#parts + 1] = seg.content or ""
				ids[#ids + 1] = seg.id
				rd = rd and seg.read
			end
			merged[#merged + 1] = {
				id = ids[1], ids = ids, phone = g[1].phone,
				datetime = g[1].datetime, read = rd,
				content = table.concat(parts)
			}
		end
	end

	unread = 0
	for _, msg in ipairs(merged) do
		if not msg.read then unread = unread + 1 end
	end

	local data = { ok = true, messages = merged, unread = unread }
	local js = jsonc.stringify(data)
	util.cache_write("sms", js)
	http.raw(js)
end

-- 手动触发 SIM 短信同步（限频 20 秒），结果写入 smsDB.db
function M.sms_sync()
	local LAST = "/tmp/cq10_sms_last"
	local f = io.open(LAST, "r")
	local last = f and tonumber(f:read("*l") or "") or nil
	if f then f:close() end
	local now = os.time()
	if last and now - last < 20 then
		http.out({ ok = true, skipped = true })
		return
	end
	local w = io.open(LAST, "w")
	if w then w:write(tostring(now)) w:close() end
	util.sh("/usr/bin/lua /usr/lib/catq10/sms_sync.lua", 25)
	local ok = true
	local res = at.cricli("sms_capacity")
	if tonumber(res:match("error:%s*(%d+)")) ~= 0 then ok = false end
	util.cache_del("sms")
	http.out({ ok = ok, message = ok and "已同步" or "modem 短信服务未就绪，请稍后重试" })
end

function M.sms_send(a)
	local body = a.body
	local number = util.trim(tostring(body.number or "")):gsub("[%s%-]", "")
	local text = body.text

	if not number:match("^%+?%d%d+$") or #number > 20 then
		http.fail("手机号格式不正确", 400)
		return
	end
	local nchars = 0
	if type(text) == "string" then
		_, nchars = text:gsub("[^\128-\191]", "")
	end
	if type(text) ~= "string" or nchars < 1 or nchars > 70 or text:find("[%z\1-\31]") then
		http.fail("短信内容需为 1–70 个字符且不能包含控制字符", 400)
		return
	end

	local at_ok, at_err = atdev.send_sms(number, text)
	if at_ok then
		session.audit("sms.send", number .. " via at")
		http.out({ ok = true, message = "短信已通过 AT 通道提交发送" })
		return
	end

	local res = at.cricli("send_sms " .. util.shq(number) .. " " .. util.shq(text))
	local err = tonumber(res:match("error:%s*(%d+)"))
	if err ~= 0 then
		session.audit("sms.send_fail", number .. " at=" .. tostring(at_err) .. " error=" .. tostring(err))
		http.fail("短信发送失败：AT " .. tostring(at_err) .. "；厂商接口 " ..
			(SMS_ERR[err] or ("error " .. tostring(err))), 500)
		return
	end
	session.audit("sms.send", number .. " via cricli")
	http.out({ ok = true, message = "短信已提交发送" })
end

function M.sms_read(a)
	local id = tostring(a.body.id or "")
	if id:match("^at%d+$") then http.out({ ok = true }) return end
	local nid = tonumber(id)
	if not nid then http.fail("id 无效", 400) return end
	sqlite("update sms set READ=1 where ID=" .. nid .. ";")
	util.cache_del("sms")
	http.out({ ok = true })
end

function M.sms_delete(a)
	local id = tostring(a.body.id or "")
	local at_idx = id:match("^at(%d+)$")
	if at_idx then
		local res = at.cricli("del_sms " .. tonumber(at_idx))
		local err = tonumber(res:match("error:%s*(%d+)"))
		if err ~= 0 then http.fail("删除 SIM 短信失败", 500) return end
		util.cache_del("sms")
		http.out({ ok = true })
		return
	end
	local nid = tonumber(id)
	if not nid then http.fail("id 无效", 400) return end
	sqlite("delete from sms where ID=" .. nid .. ";")
	util.cache_del("sms")
	http.out({ ok = true })
end

function M.smsc()
	if not atdev.lock(3000) then http.fail("AT 通道忙", 503) return end
	local s = atdev.open()
	if not s then atdev.unlock() http.fail("AT 通道不可用", 500) return end
	atdev.pump(s, 150)
	local r = atdev.cmd(s, "AT+CSCA?", 3000)
	s:close()
	atdev.unlock()
	local addr = r:match('CSCA:%s*"([^"]*)"')
	if not addr then http.fail("读取短信中心失败", 500) return end
	http.out({ ok = true, address = addr })
end

function M.smsc_set(a)
	local b = a.body
	if b.confirm ~= true then http.fail("修改短信中心需要二次确认", 400) return end
	local addr = util.trim(tostring(b.address or ""))
	local digits = addr:sub(1, 1) == "+" and addr:sub(2) or addr
	if not digits:match("^%d+$") or #digits < 3 or #digits > 20 then
		http.fail("短信中心号码格式不正确", 400) return
	end
	if not atdev.lock(5000) then http.fail("AT 通道忙", 503) return end
	local s = atdev.open()
	if not s then atdev.unlock() http.fail("AT 通道不可用", 500) return end
	atdev.pump(s, 150)
	local before = atdev.cmd(s, "AT+CSCA?", 3000)
	local current = before:match('CSCA:%s*"([^"]*)"')
	if not current then
		s:close() atdev.unlock() http.fail("读取当前短信中心失败", 500) return
	end
	local expected = util.trim(tostring(b.expected or ""))
	if expected ~= "" and expected ~= current then
		s:close() atdev.unlock() http.fail("短信中心已被其他操作修改，请刷新后重试", 409) return
	end
	if current == addr then
		s:close() atdev.unlock() http.out({ ok = true, address = current }) return
	end
	local tosca = addr:sub(1, 1) == "+" and 145 or 129
	local resp = atdev.cmd(s, string.format('AT+CSCA="%s",%d', addr, tosca), 4000)
	local after = atdev.cmd(s, "AT+CSCA?", 3000)
	local got = after:match('CSCA:%s*"([^"]*)"')
	s:close()
	atdev.unlock()
	if resp:find("ERROR", 1, true) then http.fail("写入短信中心失败", 500) return end
	if got ~= addr then http.fail("短信中心写入后校验不一致", 500) return end
	session.audit("sms.smsc", current .. " -> " .. addr)
	http.out({ ok = true, address = got })
end

function M.ussd(a)
	local b = a.body
	if b.confirm ~= true then http.fail("USSD 操作需要二次确认", 400) return end
	local code = tostring(b.code or "")
	if not code:match("^[%d%*#]+$") or #code > 32 then http.fail("USSD 代码格式不正确", 400) return end
	if not atdev.lock(8000) then http.fail("AT 通道忙", 503) return end
	local s = atdev.open()
	if not s then atdev.unlock() http.fail("AT 通道不可用", 500) return end
	atdev.pump(s, 150)
	atdev.cmd(s, 'AT+CSCS="GSM"', 1500)
	s:send(string.format('AT+CUSD=1,"%s",15\r', atdev.gsm7_pack(code)))
	local outbuf, start = "", atdev.now()
	while atdev.now() - start < 15 do
		local d = s:recv(8192)
		if d and #d > 0 then
			outbuf = outbuf .. d
			if outbuf:find("ERROR", 1, true) or outbuf:match("%+CUSD:[^\r\n]*\r\n") then break end
		else
			atdev.sleep(0.01)
		end
	end
	local status, text, dcs = outbuf:match('CUSD:%s*(%d+)%s*,%s*"([^"]*)"%s*,%s*(%d+)')
	if not status then status = outbuf:match("CUSD:%s*(%d+)") end
	if not status and not outbuf:find("ERROR", 1, true) then
		s:send("AT+CUSD=2\r")
		atdev.pump(s, 2500)
	end
	s:close()
	atdev.unlock()
	if not status then
		http.fail(outbuf:find("ERROR", 1, true) and "USSD 提交失败" or "USSD 无网络响应", 500)
		return
	end
	if text and tonumber(dcs) == 15 then
		text = atdev.gsm7_unpack(text)
	elseif text and text:match("^[0-9A-Fa-f]+$") and #text % 4 == 0 then
		text = atdev.ucs2_hex_utf8(text)
	end
	session.audit("sms.ussd", code .. " status=" .. tostring(status))
	http.out({ ok = true, status = tonumber(status), reply = text or "" })
end

return M
