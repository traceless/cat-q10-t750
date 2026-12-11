-- Cat Q10 控制台：AT 串口通道（加锁、收发、编码）
local M = {}

local AT_LOCK = "/var/lock/dlink-cellular.t750"
local ok_nixio, nixio = pcall(require, "nixio")

function M.now()
	if nixio and nixio.gettimeofday then
		local t = nixio.gettimeofday()
		if type(t) == "table" then return t.sec + t.usec / 1000000 end
		return t
	end
	return os.time()
end

function M.sleep(sec)
	if nixio and nixio.nanosleep then
		local s = math.floor(sec)
		local ns = math.floor((sec - s) * 1000000000)
		nixio.nanosleep(s, ns)
	else
		os.execute("sleep " .. tostring(sec))
	end
end

function M.lock(timeout_ms)
	local deadline = M.now() + (timeout_ms or 5000) / 1000
	local tries = 0
	repeat
		local r = os.execute("mkdir " .. AT_LOCK .. " 2>/dev/null")
		if r == 0 or r == true then return true end
		tries = tries + 1
		if tries % 40 == 0 then
			local p = io.popen("stat -c %Y " .. AT_LOCK .. " 2>/dev/null")
			local mt = p and tonumber(p:read("*l") or "") or nil
			if p then p:close() end
			if mt and os.time() - mt > 45 then
				os.execute("rmdir " .. AT_LOCK .. " 2>/dev/null")
			end
		end
		M.sleep(0.05)
	until M.now() >= deadline
	return false
end

function M.unlock()
	os.execute("rmdir " .. AT_LOCK .. " 2>/dev/null")
end

function M.open()
	if not ok_nixio then return nil end
	local s = nixio.socket("inet", "stream")
	if not s then return nil end
	s:setblocking(true)
	local okc = s:connect("127.0.0.1", 17171)
	s:setblocking(false)
	if not okc then s:close() return nil end
	return s
end

function M.pump(s, timeout_ms)
	local buf, start, last = "", M.now(), M.now()
	while M.now() - start < (timeout_ms or 2000) / 1000 do
		local d = s:recv(8192)
		if d and #d > 0 then
			buf = buf .. d
			last = M.now()
			local tail = buf:sub(-24)
			if tail:find("OK\r\n", 1, true) or tail:find("ERROR", 1, true)
				or tail:find(">", 1, true) then break end
		else
			if buf ~= "" and (M.now() - last) > 0.25 then break end
			M.sleep(0.01)
		end
	end
	return buf
end

function M.cmd(s, cmd, timeout_ms)
	s:send(cmd .. "\r")
	return M.pump(s, timeout_ms or 2000)
end

function M.to_ucs2_hex(str)
	local out, i, len = {}, 1, #str
	while i <= len do
		local c = str:byte(i)
		local cp, n
		if c < 0x80 then cp, n = c, 1
		elseif c < 0xE0 then cp, n = (c % 0x20) * 0x40 + ((str:byte(i + 1) or 0) % 0x40), 2
		elseif c < 0xF0 then
			cp, n = (c % 0x10) * 0x1000 + ((str:byte(i + 1) or 0) % 0x40) * 0x40
				+ ((str:byte(i + 2) or 0) % 0x40), 3
		else cp, n = 0xFFFD, 4 end
		if cp > 0xFFFF then cp = 0xFFFD end
		out[#out + 1] = string.format("%04X", cp)
		i = i + n
	end
	return table.concat(out)
end

function M.is_ascii(str)
	return not str:find("[\128-\255]")
end

function M.ucs2_hex_utf8(hex)
	local out = {}
	for i = 1, #hex - 3, 4 do
		local cp = tonumber(hex:sub(i, i + 3), 16)
		if cp then
			if cp < 0x80 then
				out[#out + 1] = string.char(cp)
			elseif cp < 0x800 then
				out[#out + 1] = string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
			else
				out[#out + 1] = string.char(0xE0 + math.floor(cp / 0x1000),
					0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
			end
		end
	end
	return table.concat(out)
end

function M.gsm7_pack(text)
	local octets, acc, bits = {}, 0, 0
	for i = 1, #text do
		acc = acc + (text:byte(i) % 128) * 2 ^ bits
		bits = bits + 7
		if bits >= 8 then
			octets[#octets + 1] = string.format("%02X", acc % 256)
			acc = math.floor(acc / 256)
			bits = bits - 8
		end
	end
	if bits > 0 then octets[#octets + 1] = string.format("%02X", acc % 256) end
	return table.concat(octets)
end

function M.gsm7_unpack(hex)
	if not hex:match("^[0-9A-Fa-f]+$") or #hex % 2 ~= 0 then return hex end
	local out, acc, bits = {}, 0, 0
	for i = 1, #hex, 2 do
		acc = acc + tonumber(hex:sub(i, i + 1), 16) * 2 ^ bits
		bits = bits + 8
		while bits >= 7 do
			out[#out + 1] = string.char(acc % 128)
			acc = math.floor(acc / 128)
			bits = bits - 7
		end
	end
	return table.concat(out)
end

-- 通过 AT 通道发送短信；返回 ok, 错误文本
function M.send_sms(number, text)
	if not M.lock(10000) then return false, "AT 通道忙" end
	local s = M.open()
	if not s then M.unlock() return false, "AT 通道不可用" end
	M.pump(s, 150)
	local stale = M.pump(s, 300)
	if stale:find(">", 1, true) then
		s:send(string.char(27))
		M.pump(s, 800)
	end
	local body, num_field
	if M.is_ascii(text) then
		M.cmd(s, 'AT+CSCS="GSM"', 1500)
		body, num_field = text, number
	else
		M.cmd(s, 'AT+CSCS="UCS2"', 1500)
		body, num_field = M.to_ucs2_hex(text), number
	end
	M.cmd(s, "AT+CMGF=1", 3000)
	M.cmd(s, "AT+CSMP=17,167,0," .. (M.is_ascii(text) and "0" or "8"), 3000)
	local prompt = M.cmd(s, 'AT+CMGS="' .. num_field .. '"', 6000)
	local resp = prompt
	if prompt:find(">", 1, true) then
		s:send(body .. string.char(26) .. "\r")
		resp = M.pump(s, 30000)
		if not resp:find("OK", 1, true) and not resp:find("ERROR", 1, true) then
			resp = resp .. M.pump(s, 15000)
		end
		if not resp:find("OK", 1, true) and resp:find(">", 1, true) then
			s:send(string.char(27))
			M.pump(s, 800)
		end
	end
	s:close()
	M.unlock()
	if resp:find("ERROR", 1, true) then return false, "modem 返回 ERROR" end
	if resp:find("OK", 1, true) or resp:find("+CMGS", 1, true) then return true end
	return false, "未收到发送回执"
end

return M
