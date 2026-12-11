#!/usr/bin/lua
-- Cat Q10 短信转发：轮询 smsDB.db，将新短信推送到钉钉 / 飞书 / 邮件
-- 用法：lua forward.lua            轮询一次，有新短信则转发
--       lua forward.lua --test     向已启用渠道发送测试消息，输出 JSON

local jsonc = require "luci.jsonc"

local CFG_FILE = "/data/catq10/forward.json"
local STATE_FILE = "/data/catq10/forward_state.json"
local LOG_FILE = "/data/catq10/forward.log"
local SMS_DB = "/data/misc/smsDB.db"
local LOCK_DIR = "/tmp/catq10_forward.lock"

local function sh(cmd)
	local h = io.popen(cmd .. " 2>&1")
	if not h then return "" end
	local out = h:read("*a") or ""
	h:close()
	return out
end

local function rf(path)
	local f = io.open(path, "r")
	if not f then return "" end
	local s = f:read("*a") or ""
	f:close()
	return s
end

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- 在指定秒数后强制结束命令，避免 openssl/nc 挂起
local function sh_timeout(cmd, secs)
	local out = "/tmp/cq10_fwd_out"
	os.remove(out)
	local script = "( " .. cmd .. " ) >" .. out .. " 2>&1 & P=$!; S=0; " ..
		"while [ $S -lt " .. secs .. " ] && kill -0 $P 2>/dev/null; do sleep 1; S=$((S+1)); done; " ..
		"kill $P 2>/dev/null; cat " .. out
	local res = sh(script)
	os.remove(out)
	return res
end

local function log(msg)
	local f = io.open(LOG_FILE, "r")
	local sz = 0
	if f then sz = f:seek("end") or 0; f:close() end
	if sz > 200000 then os.rename(LOG_FILE, LOG_FILE .. ".1") end
	local h = io.open(LOG_FILE, "a")
	if h then
		h:write(os.date("%Y-%m-%d %H:%M:%S ") .. msg .. "\n")
		h:close()
	end
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64(s)
	s = tostring(s)
	local out = {}
	for i = 1, #s, 3 do
		local a, b, c = s:byte(i), s:byte(i + 1), s:byte(i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local c1 = math.floor(n / 262144) % 64
		local c2 = math.floor(n / 4096) % 64
		local c3 = math.floor(n / 64) % 64
		local c4 = n % 64
		out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
		out[#out + 1] = b and B64:sub(c3 + 1, c3 + 1) or "="
		out[#out + 1] = c and B64:sub(c4 + 1, c4 + 1) or "="
	end
	return table.concat(out)
end

local function urlencode(s)
	return (tostring(s):gsub("([^%w%-%.%_%~])", function(c)
		return string.format("%%%02X", c:byte())
	end))
end

local function hmac_b64(secret, data)
	local tmp = "/tmp/cq10_fwd_hmac"
	local f = io.open(tmp, "w")
	if not f then return "" end
	f:write(data)
	f:close()
	local out = sh("openssl dgst -sha256 -hmac " .. shq(secret) .. " -binary " .. tmp ..
		" | openssl base64 -A")
	os.remove(tmp)
	return (out:gsub("%s", ""))
end

local function wrap64(s)
	local lines = {}
	for i = 1, #s, 76 do lines[#lines + 1] = s:sub(i, i + 75) end
	return table.concat(lines, "\r\n")
end

local function http_post_json(url, body)
	local f = io.open("/tmp/cq10_fwd_body.json", "w")
	if not f then return false, "无法写入临时文件" end
	f:write(body)
	f:close()
	local out = sh("curl -sS -m 15 -o /tmp/cq10_fwd_resp -w '%{http_code}' " ..
		"-H 'Content-Type: application/json' --data-binary @/tmp/cq10_fwd_body.json " .. shq(url))
	local code = tonumber((out:match("(%d%d%d)") or "")) or 0
	local resp = rf("/tmp/cq10_fwd_resp")
	os.remove("/tmp/cq10_fwd_body.json")
	os.remove("/tmp/cq10_fwd_resp")
	if code ~= 200 then
		local err = out:gsub("%d%d%d", ""):gsub("%s+", " ")
		return false, "HTTP " .. tostring(code) .. (err ~= "" and (" " .. err) or "") ..
			(resp ~= "" and (" " .. resp:sub(1, 120)) or "")
	end
	return true, resp
end

local function send_dingtalk(c, text)
	local url = c.url or ""
	if url == "" then return false, "未配置 Webhook" end
	if (c.secret or "") ~= "" then
		local ts = tostring(os.time() * 1000)
		local sign = hmac_b64(c.secret, ts .. "\n" .. c.secret)
		url = url .. (url:find("?", 1, true) and "&" or "?") ..
			"timestamp=" .. ts .. "&sign=" .. urlencode(sign)
	end
	local body = jsonc.stringify({ msgtype = "text", text = { content = text } })
	local ok, resp = http_post_json(url, body)
	if not ok then return false, resp end
	if not resp:match('"errcode"%s*:%s*0') then
		return false, "钉钉返回：" .. resp:sub(1, 160)
	end
	return true, "ok"
end

local function send_feishu(c, text)
	local url = c.url or ""
	if url == "" then return false, "未配置 Webhook" end
	local body
	if (c.secret or "") ~= "" then
		local ts = tostring(os.time())
		local sign = hmac_b64(c.secret, ts .. "\n" .. c.secret)
		body = jsonc.stringify({
			timestamp = ts, sign = sign,
			msg_type = "text", content = { text = text }
		})
	else
		body = jsonc.stringify({ msg_type = "text", content = { text = text } })
	end
	local ok, resp = http_post_json(url, body)
	if not ok then return false, resp end
	if not (resp:match('"code"%s*:%s*0') or resp:match('"StatusCode"%s*:%s*0')) then
		return false, "飞书返回：" .. resp:sub(1, 160)
	end
	return true, "ok"
end

local function send_email(c, subject, text)
	local host = c.host or ""
	local port = tonumber(c.port) or 465
	local from = c.from or ""
	if host == "" or from == "" or (c.to or "") == "" then
		return false, "SMTP 配置不完整"
	end
	local tos = {}
	for a in (c.to or ""):gmatch("[^,;%s]+") do tos[#tos + 1] = a end
	if #tos == 0 then return false, "收件人为空" end

	local msg = "From: <" .. from .. ">\r\nTo: " .. table.concat(tos, ", ") ..
		"\r\nSubject: =?UTF-8?B?" .. b64(subject) .. "?=\r\n" ..
		"MIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n" ..
		"Content-Transfer-Encoding: base64\r\n\r\n" .. wrap64(b64(text)) .. "\r\n"

	local dialog = "EHLO catq10\r\n"
	if (c.user or "") ~= "" then
		dialog = dialog .. "AUTH LOGIN\r\n" .. b64(c.user) .. "\r\n" .. b64(c.pass or "") .. "\r\n"
	end
	dialog = dialog .. "MAIL FROM:<" .. from .. ">\r\n"
	for _, a in ipairs(tos) do dialog = dialog .. "RCPT TO:<" .. a .. ">\r\n" end
	dialog = dialog .. "DATA\r\n" .. msg .. ".\r\nQUIT\r\n"

	local tls = c.tls or "ssl"
	local cmd
	if tls == "none" then
		cmd = "printf '%s' " .. shq(dialog) .. " | nc " .. shq(host) .. " " .. port
	elseif tls == "starttls" then
		cmd = "printf '%s' " .. shq(dialog) .. " | openssl s_client -quiet -starttls smtp -connect " ..
			shq(host) .. ":" .. port .. " -servername " .. shq(host)
	else
		cmd = "printf '%s' " .. shq(dialog) .. " | openssl s_client -quiet -connect " ..
			shq(host) .. ":" .. port .. " -servername " .. shq(host)
	end
	local out = sh_timeout(cmd, 25)
	if out:match("535") or out:match("5%.7%.8") or out:match("AUTH failed") then
		return false, "SMTP 认证失败：" .. out:sub(-160)
	end
	if not out:match("250") then
		return false, "SMTP 无响应：" .. out:sub(-160)
	end
	return true, "ok"
end

local function load_cfg()
	local cfg = jsonc.parse(rf(CFG_FILE))
	if type(cfg) ~= "table" then return nil end
	return cfg
end

local function load_state()
	local st = jsonc.parse(rf(STATE_FILE))
	if type(st) ~= "table" then st = {} end
	return st
end

-- 状态未变化就不写 /data：本脚本每 30 秒一轮，无条件写会持续磨损 flash
local function state_key(st)
	local parts = { tostring(st.last_id), tostring(st.last_ts) }
	local list = type(st.pending) == "table" and st.pending or {}
	for _, it in ipairs(list) do
		local sent = {}
		for k, v in pairs(type(it.sent) == "table" and it.sent or {}) do
			if v then sent[#sent + 1] = k end
		end
		table.sort(sent)
		parts[#parts + 1] = tostring(it.id) .. ":" .. tostring(it.tries) ..
			":" .. table.concat(sent, ",")
	end
	return table.concat(parts, "|")
end

local function save_state(st)
	local okp, old = pcall(jsonc.parse, rf(STATE_FILE) or "")
	if okp and type(old) == "table" and state_key(old) == state_key(st) then
		return false
	end
	local f = io.open(STATE_FILE, "w")
	if f then f:write(jsonc.stringify(st)); f:close() end
	return true
end

local FWD_TYPE_NAME = { dingtalk = "钉钉", feishu = "飞书", email = "邮件" }

-- 兼容旧版固定 dingtalk/feishu/email 配置
local function channels(cfg)
	if type(cfg.channels) == "table" then return cfg.channels end
	local list = {}
	for _, name in ipairs({ "dingtalk", "feishu", "email" }) do
		local ch = cfg[name]
		if type(ch) == "table" then
			ch.id = ch.id or ("legacy-" .. name)
			ch.type = name
			ch.name = ch.name or FWD_TYPE_NAME[name]
			list[#list + 1] = ch
		end
	end
	return list
end

local function send_all(cfg, text, subject)
	local results = {}
	for i, ch in ipairs(channels(cfg)) do
		if type(ch) == "table" and ch.enabled then
			local key = tostring(ch.id or i)
			local ok, msg
			if ch.type == "dingtalk" then
				ok, msg = send_dingtalk(ch, text)
			elseif ch.type == "feishu" then
				ok, msg = send_feishu(ch, text)
			elseif ch.type == "email" then
				ok, msg = send_email(ch, subject, text)
			else
				ok, msg = false, "未知渠道类型"
			end
			results[key] = {
				ok = ok and true or false, message = msg or "",
				name = ch.name or "", type = ch.type or ""
			}
			log((ok and "OK " or "FAIL ") .. (ch.name or ch.type or key) .. " " .. (msg or ""))
		end
	end
	return results
end

local function build_text(row)
	return "Cat Q10 短信\n号码: " .. row.phone .. "\n时间: " .. row.time ..
		"\n内容: " .. row.content
end

local function poll()
	local cfg = load_cfg()
	if not cfg or not cfg.enabled then return end

	local rows = {}
	local raw = sh("sqlite3 -separator '|~|' " .. shq(SMS_DB) ..
		" " .. shq("select ID,PHONE,DATETIME,replace(replace(CONTENT,char(10),' '),char(13),' ') " ..
		"from sms order by ID asc limit 500;"))
	for line in raw:gmatch("[^\r\n]+") do
		local id, phone, time, content = line:match("^(%d+)|~|(.-)|~|(.-)|~|(.*)$")
		if id then
			rows[#rows + 1] = { id = tonumber(id), phone = phone, time = time, content = content }
		end
	end
	if #rows == 0 then return end

	local st = load_state()
	if not st.last_id or rows[#rows].id < st.last_id then
		st.last_id = rows[#rows].id
		st.last_ts = os.time()
		save_state(st)
		log("baseline last_id=" .. tostring(st.last_id))
		return
	end

	-- 长短信分片合并：同号码、同时间且 ID 相邻（按 ID 升序）
	local groups = {}
	for _, row in ipairs(rows) do
		local g = groups[#groups]
		local prev = g and g[#g].id
		if g and prev and row.id - prev == 1
			and g[1].phone == row.phone and g[1].time == row.time then
			g[#g + 1] = row
		else
			groups[#groups + 1] = { row }
		end
	end

	-- 新短信先入待发队列，按渠道独立记录成功状态：某渠道失败时下次只补发它
	st.pending = type(st.pending) == "table" and st.pending or {}
	local max_id = st.last_id
	for _, g in ipairs(groups) do
		local top = g[#g].id
		if top > st.last_id then
			local phone, time = g[1].phone, g[1].time
			local content
			if #g == 1 then
				content = g[1].content
			else
				-- 分片到达顺序不固定：长分片在前、短尾片在后，同长按 ID 倒序
				table.sort(g, function(a, b)
					local la, lb = #(a.content or ""), #(b.content or "")
					if la ~= lb then return la > lb end
					return a.id > b.id
				end)
				local parts = {}
				for _, seg in ipairs(g) do parts[#parts + 1] = seg.content or "" end
				content = table.concat(parts)
			end
			st.pending[#st.pending + 1] = {
				id = top, phone = phone, time = time, content = content, sent = {}
			}
			max_id = top
		end
	end
	if max_id ~= st.last_id then
		st.last_id = max_id
		st.last_ts = os.time()
	end

	local chs = {}
	for i, ch in ipairs(channels(cfg)) do
		if type(ch) == "table" and ch.enabled then
			chs[#chs + 1] = {
				key = tostring(ch.id or ((ch.type or "ch") .. ":" .. (ch.name or i))),
				ch = ch
			}
		end
	end

	local remain = {}
	for _, item in ipairs(st.pending) do
		local text = build_text(item)
		local subject = "Cat Q10 短信：" .. item.phone
		item.sent = type(item.sent) == "table" and item.sent or {}
		for _, c in ipairs(chs) do
			if not item.sent[c.key] then
				local t = c.ch.type
				local ok, msg
				if t == "dingtalk" then
					ok, msg = send_dingtalk(c.ch, text)
				elseif t == "feishu" then
					ok, msg = send_feishu(c.ch, text)
				elseif t == "email" then
					ok, msg = send_email(c.ch, subject, text)
				else
					ok, msg = false, "未知渠道类型"
				end
				if ok then
					item.sent[c.key] = true
					log("OK " .. (c.ch.name or t) .. " id=" .. item.id)
				else
					log("FAIL " .. (c.ch.name or t) .. " id=" .. item.id .. " " .. (msg or ""))
				end
			end
		end
		item.tries = (item.tries or 0) + 1
		local done = #chs > 0
		for _, c in ipairs(chs) do
			if not item.sent[c.key] then done = false end
		end
		if done then
			log("DONE id=" .. item.id)
		elseif item.tries < 20 then
			remain[#remain + 1] = item
		end
	end
	while #remain > 50 do table.remove(remain, 1) end
	st.pending = remain
	save_state(st)
end

local function test_mode()
	local cfg = load_cfg()
	if not cfg then
		print(jsonc.stringify({ ok = false, error = "尚未保存转发配置" }))
		return
	end
	local list = channels(cfg)
	local enabled = 0
	for _, ch in ipairs(list) do
		if type(ch) == "table" and ch.enabled then enabled = enabled + 1 end
	end
	if enabled == 0 then
		print(jsonc.stringify({ ok = false, error = "没有启用任何转发渠道" }))
		return
	end
	local results = send_all(cfg,
		"Cat Q10 短信转发测试\n时间: " .. os.date("%Y-%m-%d %H:%M:%S"),
		"Cat Q10 转发测试")
	print(jsonc.stringify({ ok = true, results = results }))
end

if arg and arg[1] == "--test" then
	test_mode()
	return
end

if os.execute("mkdir " .. LOCK_DIR .. " 2>/dev/null") ~= 0 then
	return
end
local ok, err = pcall(poll)
if not ok then log("ERROR " .. tostring(err)) end
os.execute("rmdir " .. LOCK_DIR .. " 2>/dev/null")
