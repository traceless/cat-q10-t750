#!/usr/bin/lua
-- Cat Q10: 把 SIM 中的短信同步到 smsDB.db
-- 注意：厂商 sms_handler 使用的 cricli light_msg_list 会让 modem WMS 失效（error 2），
-- 这里改用 cricli get_msg_list（实测稳定），入库后再从 SIM 删除。

local CRICLI = "/usr/bin/cricli"
local DB = "/data/misc/smsDB.db"

local function shq(s)
	return "'" .. (s or ""):gsub("'", "'\\''") .. "'"
end

local function sh(cmd)
	local f = io.popen(cmd .. " 2>/dev/null")
	if not f then return "" end
	local out = f:read("*a") or ""
	f:close()
	return out
end

local function sql_str(s)
	return "'" .. (s or ""):gsub("'", "''") .. "'"
end

local function sql(query)
	return sh("sqlite3 " .. shq(DB) .. " " .. shq(query)):gsub("%s+", "")
end

-- 异常重启后 /data 上的库可能丢失，先确保表存在
sql("CREATE TABLE IF NOT EXISTS sms(" ..
	"ID INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL," ..
	"PHONE TEXT NOT NULL, DATETIME TEXT NOT NULL, READ INT2 NOT NULL, CONTENT TEXT);")

local raw = sh(CRICLI .. " get_msg_list")
for line in raw:gmatch("[^\r\n]+") do
	local idx, dt, from, content = line:match(
		"^%s*(%d+)%s+(%d%d%d%d/%d%d/%d%d %d%d:%d%d)%s+(%S+)%s+(.*)$")
	if idx then
		content = content:gsub("%s+", " ")
		local dup = sql("select count(*) from sms where PHONE=" .. sql_str(from) ..
			" and DATETIME=" .. sql_str(dt) .. " and CONTENT=" .. sql_str(content) .. ";")
		local inserted = true
		if dup == "0" then
			sql("insert into sms (PHONE, DATETIME, READ, CONTENT) values (" ..
				sql_str(from) .. ", " .. sql_str(dt) .. ", 0, " .. sql_str(content) .. ");")
			inserted = (sql("select changes();") == "1")
		end
		if inserted then
			-- del_sms 的索引就是 get_msg_list 里的 ID（从 1 开始）
			sh(CRICLI .. " del_sms " .. tonumber(idx))
		end
	end
end
